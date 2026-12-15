import Testing
import Foundation
import FileFlussCore
@testable import FileFluss

/// A cloud account in memory whose every request takes a while, so files
/// that run side by side can be seen doing so: it counts the requests in
/// flight, logs them in order, and can fail any path.
final class ParallelProbeProvider: CloudProvider, @unchecked Sendable {
    let providerType: CloudProviderType
    private let delay: Duration
    private let lock = NSLock()
    private var files: [String: Data] = [:]
    private var folders: Set<String> = ["/"]
    private var failing: Set<String> = []
    private var failingEndings: [String] = []
    private var events: [String] = []
    private var stamped: [String: Date] = [:]
    private var inFlightNow = 0
    private var peakNow = 0
    private var startedTransfers = 0
    private var cancelledTransfers = 0
    /// Paths starting with this have the transfer to themselves, or not.
    private var bigInFlight = 0
    private var bigOverlapped = false

    init(delay: Duration = .milliseconds(20), providerType: CloudProviderType = .webDAV) {
        self.delay = delay
        self.providerType = providerType
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    func put(_ path: String, _ text: String) { locked { files[path] = Data(text.utf8) } }
    func addFolder(_ path: String) { _ = locked { folders.insert(path) } }
    func fail(_ path: String) { _ = locked { failing.insert(path) } }
    /// Fails uploads to any path ending so, such as one under a temporary name.
    func failEnding(_ ending: String) { locked { failingEndings.append(ending) } }
    func stopFailing() { locked { failingEndings.removeAll() } }
    func text(_ path: String) -> String? { locked { files[path].map { String(decoding: $0, as: UTF8.self) } } }
    func stampedDate(_ path: String) -> Date? { locked { stamped[path] } }
    var log: [String] { locked { events } }
    var peak: Int { locked { peakNow } }
    var inFlight: Int { locked { inFlightNow } }
    var started: Int { locked { startedTransfers } }
    var cancelled: Int { locked { cancelledTransfers } }
    var bigFileShared: Bool { locked { bigOverlapped } }
    var filePaths: [String] { locked { files.keys.sorted() } }

    /// One request: counted while it runs, then the work.
    private func request<T>(_ event: String, big: Bool = false, transfer: Bool = false, _ work: () throws -> T) async throws -> T {
        locked {
            if big, inFlightNow > 0 { bigOverlapped = true }
            if !big, bigInFlight > 0 { bigOverlapped = true }
            if big { bigInFlight += 1 }
            inFlightNow += 1
            peakNow = max(peakNow, inFlightNow)
            if transfer { startedTransfers += 1 }
            events.append(event)
        }
        defer {
            locked {
                inFlightNow -= 1
                if big { bigInFlight -= 1 }
            }
        }
        do {
            try await Task.sleep(for: delay)
        } catch {
            locked { cancelledTransfers += 1 }
            throw error
        }
        return try work()
    }

    var isAuthenticated: Bool { get async { true } }
    func authenticate() async throws {}
    func disconnect() async throws {}

    func listDirectory(at path: String) async throws -> [CloudFileItem] {
        try await request("list:\(path)") {
            locked {
                let prefix = path == "/" ? "/" : path + "/"
                func isChild(_ candidate: String) -> Bool {
                    candidate.hasPrefix(prefix) && candidate != prefix && !candidate.dropFirst(prefix.count).contains("/")
                }
                let fileItems = files.keys.filter(isChild).sorted().map {
                    CloudFileItem(id: $0, name: ($0 as NSString).lastPathComponent, path: $0, isDirectory: false,
                                  size: Int64(files[$0]!.count), modificationDate: Date(timeIntervalSince1970: 1_000), checksum: nil)
                }
                let folderItems = folders.filter(isChild).sorted().map {
                    CloudFileItem(id: $0, name: ($0 as NSString).lastPathComponent, path: $0, isDirectory: true,
                                  size: 0, modificationDate: Date(timeIntervalSince1970: 1_000), checksum: nil)
                }
                return fileItems + folderItems
            }
        }
    }

    func downloadFile(remotePath: String, to localURL: URL) async throws {
        try await downloadFile(remotePath: remotePath, to: localURL, onBytes: nil)
    }

    func downloadFile(remotePath: String, to localURL: URL, onBytes: ByteProgressHandler?) async throws {
        let big = (remotePath as NSString).lastPathComponent.hasPrefix("big")
        let data: Data = try await request("down:\(remotePath)", big: big, transfer: true) {
            guard let data = locked({ failing.contains(remotePath) ? nil : files[remotePath] }) else {
                throw CloudProviderError.serverError(503)
            }
            return data
        }
        try data.write(to: localURL)
        // In two chunks, as a streaming provider reports them.
        let half = Int64(data.count / 2)
        onBytes?(half)
        onBytes?(Int64(data.count) - half)
    }

    func uploadFile(from localURL: URL, to remotePath: String) async throws {
        try await uploadFile(from: localURL, to: remotePath, onBytes: nil)
    }

    func uploadFile(from localURL: URL, to remotePath: String, onBytes: ByteProgressHandler?) async throws {
        let data = try Data(contentsOf: localURL)
        try await request("up:\(remotePath)", transfer: true) {
            if locked({ failing.contains(remotePath) || failingEndings.contains(where: { remotePath.hasSuffix($0) }) }) { throw CloudProviderError.serverError(502) }
            locked { files[remotePath] = data }
        }
        onBytes?(Int64(data.count))
    }

    func createDirectory(at path: String) async throws {
        try await request("mkdir:\(path)") { addFolder(path) }
    }

    func setModificationDate(at remotePath: String, to date: Date) async throws {
        locked { stamped[remotePath] = date }
    }

    func deleteItem(at path: String) async throws {
        locked {
            files = files.filter { $0.key != path && !$0.key.hasPrefix(path + "/") }
            folders = folders.filter { $0 != path && !$0.hasPrefix(path + "/") }
        }
    }

    func renameItem(at path: String, to newName: String) async throws {
        let target = ((path as NSString).deletingLastPathComponent as NSString).appendingPathComponent(newName)
        locked {
            if let data = files.removeValue(forKey: path) { files[target] = data }
        }
    }

    func getFileMetadata(at path: String) async throws -> CloudFileItem {
        guard let size = locked({ files[path]?.count }) else { throw CloudProviderError.notFound(path) }
        return CloudFileItem(id: path, name: (path as NSString).lastPathComponent, path: path, isDirectory: false,
                             size: Int64(size), modificationDate: .distantPast, checksum: nil)
    }

    func folderSize(at path: String) async throws -> Int64 {
        locked { files.filter { $0.key.hasPrefix(path + "/") }.reduce(Int64(0)) { $0 + Int64($1.value.count) } }
    }
}

/// Registers a probe under a fresh account for the length of a test.
@MainActor
private func withProbe(_ provider: ParallelProbeProvider, _ body: (CloudFileManagerViewModel) async throws -> Void) async throws {
    let accountId = UUID()
    await SyncEngine.shared.registerProvider(for: accountId, provider: provider)
    defer { Task { await SyncEngine.shared.removeProvider(for: accountId) } }
    try await body(CloudFileManagerViewModel(accountId: accountId))
}

private func fileItem(_ path: String, size: Int64) -> CloudFileItem {
    CloudFileItem(id: path, name: (path as NSString).lastPathComponent, path: path, isDirectory: false,
                  size: size, modificationDate: Date(timeIntervalSince1970: 1_000), checksum: nil)
}

private func folderItem(_ path: String) -> CloudFileItem {
    CloudFileItem(id: path, name: (path as NSString).lastPathComponent, path: path, isDirectory: true,
                  size: 0, modificationDate: Date(timeIntervalSince1970: 1_000), checksum: nil)
}

@MainActor
@Suite("Transfers between a cloud and this Mac run a few files at once", .serialized)
struct ParallelTransferTests {

    @Test("The limit is four files, as on Windows")
    func limit() {
        #expect(TransferConcurrency.filesAtOnce == 4)
    }

    /// A user's music library, copied from a network drive to pCloud and
    /// OneDrive: one folder of 31 albums of 15 tracks. In the 1.8.1 Release
    /// build each album finished before all its tracks were up, at least
    /// one per album never arrived, and the app crashed when they came in
    /// late (a Swift optimizer fault, see `TaskResultShapeTests`). Run in a
    /// Debug build this passed all along: it is meant for an optimized one
    /// too (`.github/workflows/mac-optimized-tests.yml`).
    @Test("A library of album folders arrives whole, with one track failing on the way")
    func albumLibrary() async throws {
        let provider = ParallelProbeProvider(delay: .milliseconds(1))
        let source = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: source) }
        let root = source.appendingPathComponent("Klassik", isDirectory: true)
        var expected: [String: String] = [:]
        for album in 1...31 {
            // Written last track first, so the volume doesn't hand them back sorted by chance.
            for track in (1...15).reversed() {
                let relative = String(format: "Album %02d/%02d - Satz %d.mp3", album, track, track)
                try write("\(album)-\(track)", to: root.appendingPathComponent(relative))
                expected["/Klassik/" + relative] = "\(album)-\(track)"
            }
        }
        let failing = "/Klassik/Album 17/09 - Satz 9.mp3"
        provider.fail(failing)

        try await withProbe(provider) { vm in
            let progress = TransferProgress(operation: "Copying", totalItems: 1)
            await vm.uploadFiles(from: [root], toPath: "/", progress: progress, skipConflictCheck: true)

            let result = try #require(progress.itemResults.first)
            #expect(progress.itemResults.count == 1)
            #expect(result.name == "Klassik")
            #expect(result.status == .partial)
            #expect(result.failedFiles == 1 && result.fileCount == 465)
            #expect(progress.totalFiles == 464)
            #expect(progress.isComplete)
            #expect(progress.parallelFileCount == 0)
        }
        // Every other track is there, with what it holds.
        let arrived = Set(provider.filePaths)
        let missing = expected.keys.filter { $0 != failing && !arrived.contains($0) }.sorted()
        #expect(missing.isEmpty, "missing: \(missing.prefix(5))")
        #expect(arrived.count == 464)
        for (path, text) in expected where path != failing {
            #expect(provider.text(path) == text)
        }
        #expect(provider.inFlight == 0)
        #expect(provider.peak <= 4)
    }

    @Test("Many files come down with at most four in flight, and every byte counts")
    func downloadBounded() async throws {
        let provider = ParallelProbeProvider()
        var items: [CloudFileItem] = []
        var bytes: Int64 = 0
        for index in 0..<16 {
            let text = String(repeating: "d", count: 100 + index)
            provider.put("/file\(index).txt", text)
            items.append(fileItem("/file\(index).txt", size: Int64(text.count)))
            bytes += Int64(text.count)
        }
        provider.addFolder("/Album")
        provider.addFolder("/Album/Inner")
        for index in 0..<12 {
            provider.put("/Album/p\(index).jpg", "photo\(index)")
            provider.put("/Album/Inner/q\(index).jpg", "inner\(index)")
            bytes += Int64("photo\(index)".count + "inner\(index)".count)
        }
        items.append(folderItem("/Album"))
        let destination = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: destination) }

        try await withProbe(provider) { vm in
            let progress = TransferProgress(operation: "Copying", totalItems: items.count)
            let landed = await vm.downloadItems(items, to: destination, progress: progress)
            progress.flushBytes()

            #expect(landed.count == items.count)
            #expect(progress.successCount == items.count)
            #expect(progress.itemResults.count == items.count)
            #expect(progress.downloadBytes == bytes)
            #expect(progress.expectedBytesSingle == bytes)
            #expect(progress.totalFiles == 16 + 24)
            #expect(progress.parallelFileCount == 0)
            #expect(progress.isComplete)
        }
        #expect(provider.peak <= 4)
        #expect(provider.peak >= 2)
        #expect(read(destination.appendingPathComponent("Album/Inner/q11.jpg")) == "inner11")
        #expect(read(destination.appendingPathComponent("file15.txt"))?.count == 115)
    }

    @Test("Folders go up before anything inside them, at most four requests at once")
    func uploadOrderAndBound() async throws {
        let provider = ParallelProbeProvider()
        let source = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: source) }
        let root = source.appendingPathComponent("Project", isDirectory: true)
        var bytes: Int64 = 0
        for index in 0..<8 {
            try write("top\(index)", to: root.appendingPathComponent("t\(index).txt"))
            try write("mid\(index)", to: root.appendingPathComponent("Docs/m\(index).txt"))
            try write("deep\(index)", to: root.appendingPathComponent("Docs/Old/d\(index).txt"))
            bytes += Int64("top\(index)".count + "mid\(index)".count + "deep\(index)".count)
        }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Empty"), withIntermediateDirectories: true)
        var loose: [URL] = []
        for index in 0..<10 {
            let url = source.appendingPathComponent("loose\(index).txt")
            try write("loose\(index)", to: url)
            loose.append(url)
            bytes += Int64("loose\(index)".count)
        }
        let date = Date(timeIntervalSince1970: 2_000_000)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: root.appendingPathComponent("Docs/Old/d3.txt").path)

        try await withProbe(provider) { vm in
            let progress = TransferProgress(operation: "Copying", totalItems: 11)
            await vm.uploadFiles(from: [root] + loose, toPath: "/", progress: progress, skipConflictCheck: true)
            progress.flushBytes()

            #expect(progress.successCount == 11)
            #expect(progress.itemResults.count == 11)
            #expect(progress.uploadBytes == bytes)
            #expect(progress.totalFiles == 34)
            #expect(progress.parallelFileCount == 0)
        }

        let log = provider.log
        // Every upload's folder was created before it.
        for (index, event) in log.enumerated() where event.hasPrefix("up:/Project/") {
            let path = String(event.dropFirst(3))
            let parent = (path as NSString).deletingLastPathComponent
            let mkdir = try #require(log.firstIndex(of: "mkdir:\(parent)"), "no folder for \(path)")
            #expect(mkdir < index, "\(path) went up before its folder")
        }
        #expect(log.contains("mkdir:/Project/Empty"))
        #expect(provider.text("/Project/Docs/Old/d7.txt") == "deep7")
        #expect(provider.stampedDate("/Project/Docs/Old/d3.txt") == date)
        #expect(provider.peak <= 4)
        #expect(provider.peak >= 2)
    }

    @Test("One failing file doesn't stop the others, and every item has a result")
    func failureIsPerItem() async throws {
        let provider = ParallelProbeProvider()
        var items: [CloudFileItem] = []
        for index in 0..<10 {
            provider.put("/f\(index).txt", "content\(index)")
            items.append(fileItem("/f\(index).txt", size: 8))
        }
        provider.fail("/f3.txt")
        // A folder with one bad file in it fails as a whole.
        provider.addFolder("/Box")
        for index in 0..<6 { provider.put("/Box/b\(index).txt", "box\(index)") }
        provider.fail("/Box/b2.txt")
        items.append(folderItem("/Box"))
        let destination = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: destination) }

        try await withProbe(provider) { vm in
            let progress = TransferProgress(operation: "Copying", totalItems: items.count)
            let landed = await vm.downloadItems(items, to: destination, progress: progress, skipConflictCheck: true)

            #expect(progress.failureCount == 2)
            #expect(progress.successCount == 9)
            #expect(progress.itemResults.count == 11)
            #expect(Set(progress.itemResults.filter { $0.status == .failed }.map(\.name)) == ["f3.txt", "Box"])
            #expect(!landed.contains("f3.txt") && !landed.contains("Box"))
            #expect(landed.count == 9)
        }
        #expect(read(destination.appendingPathComponent("f9.txt")) == "content9")
        #expect(provider.inFlight == 0)
    }

    @Test("A file that fails inside an uploaded folder doesn't stop the rest of it, and is named")
    func uploadFolderGoesOnPastAFailure() async throws {
        let provider = ParallelProbeProvider()
        let source = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: source) }
        let root = source.appendingPathComponent("Desk", isDirectory: true)
        for index in 0..<6 {
            try write("a\(index)", to: root.appendingPathComponent("a\(index).txt"))
            try write("s\(index)", to: root.appendingPathComponent("Sub/s\(index).txt"))
        }
        provider.fail("/Desk/Sub/s2.txt")

        try await withProbe(provider) { vm in
            let progress = TransferProgress(operation: "Copying", totalItems: 1)
            await vm.uploadFiles(from: [root], toPath: "/", progress: progress, skipConflictCheck: true)

            // The folder is there, only incomplete: orange, not red, and
            // not a success, so a move would keep the original.
            #expect(progress.failureCount == 0)
            #expect(progress.partialCount == 1)
            #expect(progress.hasErrors && progress.hasPartialSuccess)
            #expect(!progress.succeededNames.contains("Desk"))
            let result = try #require(progress.itemResults.first)
            #expect(result.name == "Desk")
            #expect(result.status == .partial)
            #expect(result.failedFiles == 1 && result.fileCount == 12)
            let expected = L10n.format("%@ of %@ files failed: %@", "1", "12", L10n.format("“%@”", "Sub/s2.txt"))
                + "\n" + CloudProviderError.serverError(502).localizedDescription
            #expect(result.errorMessage == expected)
            #expect(vm.actionError == expected)
            #expect(progress.completionSummary == L10n.format("%@ %@ — %@ of %@ files failed", L10n.text("Copied"), "Desk", "1", "12"))
        }
        // Everything else arrived, before and after the failure.
        for index in 0..<6 {
            #expect(provider.text("/Desk/a\(index).txt") == "a\(index)")
            if index != 2 { #expect(provider.text("/Desk/Sub/s\(index).txt") == "s\(index)") }
        }
        #expect(provider.inFlight == 0)
    }

    @Test("A folder replacing another fails as a whole when a file fails: the old one stays")
    func replacingFolderRollsBack() async throws {
        let provider = ParallelProbeProvider()
        provider.addFolder("/Desk")
        provider.put("/Desk/old.txt", "old")
        let source = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: source) }
        let root = source.appendingPathComponent("Desk", isDirectory: true)
        try write("a", to: root.appendingPathComponent("a.txt"))
        try write("b", to: root.appendingPathComponent("b.txt"))
        provider.failEnding("/b.txt")
        let existing = CloudFileItem(id: "/Desk", name: "Desk", path: "/Desk", isDirectory: true, size: 0, modificationDate: Date(), checksum: nil)

        try await withProbe(provider) { vm in
            let progress = TransferProgress(operation: "Copying", totalItems: 1)
            await vm.uploadFiles(from: [root], toPath: "/", progress: progress, skipConflictCheck: true, replacing: ["Desk": existing])
            #expect(progress.failureCount == 1)
            #expect(progress.partialCount == 0)
            #expect(progress.itemResults.first?.status == .failed)
        }
        #expect(provider.text("/Desk/old.txt") == "old")
    }

    @Test("A folder none of whose files arrived has failed")
    func uploadFolderAllFailed() async throws {
        let provider = ParallelProbeProvider()
        let source = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: source) }
        let root = source.appendingPathComponent("Two", isDirectory: true)
        try write("x", to: root.appendingPathComponent("x.txt"))
        try write("y", to: root.appendingPathComponent("y.txt"))
        provider.fail("/Two/x.txt")
        provider.fail("/Two/y.txt")

        try await withProbe(provider) { vm in
            let progress = TransferProgress(operation: "Copying", totalItems: 1)
            await vm.uploadFiles(from: [root], toPath: "/", progress: progress, skipConflictCheck: true)
            #expect(progress.failureCount == 1)
            #expect(progress.partialCount == 0)
            #expect(!progress.hasPartialSuccess)
            #expect(progress.itemResults.first?.status == .failed)
        }
    }

    @Test("To NextCloud, a name with a line break goes up with a space instead, and says so")
    func nextCloudRenamesOnCopy() async throws {
        let provider = ParallelProbeProvider(providerType: .nextCloud)
        let source = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: source) }
        let root = source.appendingPathComponent("Desk", isDirectory: true)
        try write("memo", to: root.appendingPathComponent("Memo:\n.docx"))
        try write("plain", to: root.appendingPathComponent("plain.txt"))
        let loose = source.appendingPathComponent("Top\r\nLevel.txt")
        try write("top", to: loose)

        try await withProbe(provider) { vm in
            let progress = TransferProgress(operation: "Copying", totalItems: 2)
            await vm.uploadFiles(from: [root, loose], toPath: "/", progress: progress, skipConflictCheck: true)
            #expect(progress.successCount == 2)
            #expect(!progress.hasErrors)
            #expect(vm.actionError == nil)
            #expect(Set(progress.notes) == [
                L10n.format("“%@” was uploaded as “%@”: NextCloud doesn't accept line breaks or other control characters in names.", "Memo:⏎.docx", "Memo: .docx"),
                L10n.format("“%@” was uploaded as “%@”: NextCloud doesn't accept line breaks or other control characters in names.", "Top⏎⏎Level.txt", "Top Level.txt"),
            ])
        }
        #expect(provider.text("/Desk/Memo: .docx") == "memo")
        #expect(provider.text("/Desk/plain.txt") == "plain")
        #expect(provider.text("/Top Level.txt") == "top")
    }

    @Test("Control characters become one space; names without any stay exactly as they are")
    func acceptableNames() {
        #expect(NextCloudAPIClient.acceptableName("Report\n.docx") == "Report .docx")
        #expect(NextCloudAPIClient.acceptableName("Report \n .docx") == "Report .docx")
        #expect(NextCloudAPIClient.acceptableName("a\r\n\tb") == "a b")
        #expect(NextCloudAPIClient.acceptableName("\nname\n") == "name")
        #expect(NextCloudAPIClient.acceptableName("\n") == "_")
        #expect(NextCloudAPIClient.acceptableName("two  spaces\u{7F}.txt") == "two  spaces .txt")
        #expect(NextCloudAPIClient.acceptableName("  as is  ") == "  as is  ")
        #expect(CloudFileManagerViewModel.visibleName("a\nb\tc\u{7F}") == "a⏎b␉c␡")
        // Only NextCloud renames.
        #expect(CloudFileManagerViewModel.remoteName(for: "a\nb", on: .webDAV) == "a\nb")
        #expect(CloudFileManagerViewModel.remoteName(for: "a\nb", on: .nextCloud) == "a b")
    }

    @Test("NextCloud refuses names with line breaks up front, with a message that says so")
    func nextCloudControlCharacters() throws {
        #expect(throws: CloudProviderError.self) { try NextCloudAPIClient.checkName("/Desk/Report:\n.docx") }
        #expect(throws: CloudProviderError.self) { try NextCloudAPIClient.checkName("/Tab\there") }
        try NextCloudAPIClient.checkName("/Desk/Report: final ✓ für.docx")
        // Only the last component is checked; its folder was checked when it was made.
        try NextCloudAPIClient.checkName("/Desk/plain.txt")
    }

    @Test("Cancel stops the files in flight and starts no more")
    func cancelStopsEverything() async throws {
        let provider = ParallelProbeProvider(delay: .milliseconds(200))
        var items: [CloudFileItem] = []
        for index in 0..<30 {
            provider.put("/c\(index).txt", "c\(index)")
            items.append(fileItem("/c\(index).txt", size: 2))
        }
        let destination = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: destination) }

        try await withProbe(provider) { vm in
            let progress = TransferProgress(operation: "Copying", totalItems: items.count)
            progress.task = Task {
                await vm.downloadItems(items, to: destination, progress: progress, skipConflictCheck: true)
            }
            while provider.started < 4 { try await Task.sleep(for: .milliseconds(5)) }
            progress.cancel()
            await progress.task?.value
            let startedAtEnd = provider.started

            #expect(startedAtEnd < 12)
            #expect(provider.cancelled >= 1)
            #expect(provider.inFlight == 0)
            #expect(progress.failureCount == 0)
            #expect(progress.successCount + progress.skippedCount < 30)
            #expect(progress.isComplete)
            // Nothing starts once it has stopped.
            try await Task.sleep(for: .milliseconds(300))
            #expect(provider.started == startedAtEnd)
        }
    }

    @Test("A large file has the transfer to itself")
    func largeFileRunsAlone() async throws {
        let provider = ParallelProbeProvider()
        var items: [CloudFileItem] = []
        for index in 0..<9 {
            let name = index % 3 == 0 ? "big\(index).bin" : "small\(index).bin"
            provider.put("/\(name)", name)
            // Declared large; the content stays small for the test.
            let size = index % 3 == 0 ? TransferConcurrency.largeFileBytes : 100
            items.append(fileItem("/\(name)", size: size))
        }
        let destination = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: destination) }

        try await withProbe(provider) { vm in
            let progress = TransferProgress(operation: "Copying", totalItems: items.count)
            await vm.downloadItems(items, to: destination, progress: progress, skipConflictCheck: true)
            #expect(progress.successCount == 9)
        }
        #expect(!provider.bigFileShared)
        #expect(provider.peak >= 2)
    }

    /// Answers this test's questions, by name, in the order they come, and
    /// returns that order. The prompter is shared with suites running
    /// alongside, so only these names are answered.
    private func answer(_ answers: [String: ConflictResolution]) async -> [String] {
        var asked: [String] = []
        while asked.count < answers.count {
            if let name = ConflictPrompter.shared.current?.conflict.source.name, let resolution = answers[name], !asked.contains(name) {
                asked.append(name)
                ConflictPrompter.shared.resolve(resolution)
            }
            await Task.yield()
        }
        return asked
    }

    @Test("Conflicts are asked one at a time, in order, and their answers hold")
    func conflictsInOrder() async throws {
        let provider = ParallelProbeProvider()
        let tag = UUID().uuidString.prefix(6)
        let names = (0..<6).map { "par-\(tag)-\($0).txt" }
        for name in names { provider.put("/\(name)", "cloud \(name)") }
        let destination = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: destination) }
        // The first three are here already.
        for name in names.prefix(3) { try write("local", to: destination.appendingPathComponent(name)) }

        try await withProbe(provider) { vm in
            let items = names.map { fileItem("/\($0)", size: Int64("cloud \($0)".count)) }
            let progress = TransferProgress(operation: "Copying", totalItems: items.count)
            async let download = vm.downloadItems(items, to: destination, progress: progress)
            let asked = await answer([
                names[0]: ConflictResolution(choice: .replace, applyToAll: false),
                names[1]: ConflictResolution(choice: .skip, applyToAll: false),
                names[2]: ConflictResolution(choice: .keepBoth, applyToAll: false),
            ])
            let landed = await download

            #expect(asked == Array(names.prefix(3)))
            #expect(landed == Set([names[0], names[2], names[3], names[4], names[5]]))
            #expect(progress.skippedCount == 1)
            #expect(progress.successCount == 5)
        }
        #expect(read(destination.appendingPathComponent(names[0])) == "cloud \(names[0])")
        #expect(read(destination.appendingPathComponent(names[1])) == "local")
        #expect(read(destination.appendingPathComponent(names[2])) == "local")
        let keptBoth = try FileManager.default.contentsOfDirectory(atPath: destination.path).filter { $0.hasPrefix("par-\(tag)-2") }
        #expect(keptBoth.count == 2)
        #expect(read(destination.appendingPathComponent(names[5])) == "cloud \(names[5])")
    }

    @Test("Apply to all answers once for the rest")
    func applyToAll() async throws {
        let provider = ParallelProbeProvider()
        let tag = UUID().uuidString.prefix(6)
        let names = (0..<5).map { "all-\(tag)-\($0).txt" }
        let source = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: source) }
        var urls: [URL] = []
        for name in names {
            provider.put("/\(name)", "old")
            let url = source.appendingPathComponent(name)
            try write("new \(name)", to: url)
            urls.append(url)
        }

        try await withProbe(provider) { vm in
            vm.items = try await provider.listDirectory(at: "/")
            let progress = TransferProgress(operation: "Copying", totalItems: urls.count)
            let sources = urls
            async let upload: Void = vm.uploadFiles(from: sources, progress: progress)
            let asked = await answer([names[0]: ConflictResolution(choice: .replace, applyToAll: true)])
            await upload

            #expect(asked == [names[0]])
            #expect(progress.successCount == 5)
        }
        for name in names { #expect(provider.text("/\(name)") == "new \(name)") }
        // Replaced through temporary copies, none left over.
        #expect(provider.filePaths == names.map { "/\($0)" }.sorted())
    }

    @Test("A Google export that could land on another item's name runs one at a time")
    func exportCollisionIsSerial() {
        let document = CloudFileItem(id: "1", name: "Doc", path: "/Doc", isDirectory: false, size: 0, modificationDate: .distantPast, checksum: nil)
        let pdf = CloudFileItem(id: "2", name: "Doc.pdf", path: "/Doc.pdf", isDirectory: false, size: 3, modificationDate: .distantPast, checksum: "x")
        let other = CloudFileItem(id: "3", name: "Other.pdf", path: "/Other.pdf", isDirectory: false, size: 3, modificationDate: .distantPast, checksum: "y")
        #expect(CloudFileManagerViewModel.exportsCouldCollide([document, pdf], providerType: .googleDrive))
        #expect(!CloudFileManagerViewModel.exportsCouldCollide([document, other], providerType: .googleDrive))
        #expect(!CloudFileManagerViewModel.exportsCouldCollide([document, pdf], providerType: .webDAV))
    }
}

@MainActor
@Suite("Files moving side by side each keep their own bar")
struct ParallelFileProgressTests {

    @Test("The row shows the oldest file in flight, with its own bytes")
    func oldestFileShown() {
        let transfer = TransferProgress(operation: "Downloading", totalItems: 2)
        let first = transfer.beginParallelFile("first.bin", size: 1000)
        let second = transfer.beginParallelFile("second.bin", size: 400)
        first.add(250)
        second.add(400)
        transfer.byteInbox.addDownload(650)
        transfer.flushBytes()

        #expect(transfer.currentFileName == "first.bin")
        #expect(transfer.currentFileBytes == 250)
        #expect(transfer.currentFileFraction == 0.25)
        #expect(transfer.downloadBytes == 650)

        transfer.endParallelFile(first)
        #expect(transfer.currentFileName == "second.bin")
        #expect(transfer.currentFileBytes == 400)
        transfer.endParallelFile(second)
        #expect(transfer.parallelFileCount == 0)
        #expect(transfer.currentFileName == "second.bin")
    }
}
