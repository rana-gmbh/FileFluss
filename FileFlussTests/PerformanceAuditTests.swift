import Testing
import Foundation
import FileFlussCore
@testable import FileFluss

// MARK: - Archive tools (M21, M24)

@Suite("Archive tool plumbing")
struct ArchiveToolPlumbingTests {

    @Test("Only the last 2 KB of a tool's output is kept")
    func outputTailIsBounded() {
        var tail = ToolOutputTail()
        let line = Data(String(repeating: "x", count: 1023).utf8) + Data("\n".utf8)
        for _ in 0..<1_000 { tail.append(line) }
        tail.append(Data("the end\n".utf8))

        #expect(tail.heldBytes <= ToolOutputTail.shownBytes * 4)
        #expect(tail.shown.count == ToolOutputTail.shownBytes)
        #expect(String(decoding: tail.shown, as: UTF8.self).hasSuffix("the end\n"))
    }

    @Test("Short output is kept whole")
    func shortOutputIsKept() {
        var tail = ToolOutputTail()
        tail.append(Data("zip error: Nothing to do!\n".utf8))
        #expect(String(decoding: tail.shown, as: UTF8.self) == "zip error: Nothing to do!\n")
    }

    @Test("Lines are split across reads, empty ones dropped")
    func linesAcrossChunks() {
        var lines = ToolOutputLines()
        #expect(lines.feed(Data("  adding: a.txt\n  add".utf8)) == ["  adding: a.txt"])
        #expect(lines.feed(Data("ing: b.txt\n\n".utf8)) == ["  adding: b.txt"])
        #expect(lines.feed(Data("a\nb\nc".utf8)) == ["a", "b"])
        #expect(lines.feed(Data("\n".utf8)) == ["c"])
    }

    @Test("A character split between two reads arrives whole")
    func splitCharacter() {
        var lines = ToolOutputLines()
        let bytes = Array("a Übersicht.txt\n".utf8)
        // Cut inside the two bytes of "Ü".
        #expect(lines.feed(Data(bytes[0..<3])) == [])
        #expect(lines.feed(Data(bytes[3...])) == ["a Übersicht.txt"])
    }

    @Test("Output without newlines is passed on rather than held for ever")
    func noNewlines() {
        var lines = ToolOutputLines()
        let chunk = Data(repeating: UInt8(ascii: "."), count: ToolOutputLines.maxPendingBytes / 2)
        #expect(lines.feed(chunk) == [])
        #expect(lines.feed(chunk) == [])
        let flushed = lines.feed(chunk)
        #expect(flushed.count == 1)
        #expect(flushed.first?.count == chunk.count * 3)
    }

    @Test("A cancel before launch stops the tool from starting, and doesn't crash")
    func cancelBeforeLaunch() {
        let box = ArchiveService.ToolProcess()
        box.interrupt()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["5"]
        #expect(throws: CancellationError.self) { try box.launch(process) }
        #expect(!process.isRunning)
    }

    @Test("A cancel after launch interrupts the tool")
    func cancelAfterLaunch() throws {
        let box = ArchiveService.ToolProcess()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["5"]
        try box.launch(process)
        box.interrupt()
        process.waitUntilExit()
        #expect(process.terminationReason == .uncaughtSignal)
    }

    @Test("A failed tar leaves no truncated archive behind")
    func failedArchiveIsRemoved() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("FileFlussArchiveFail-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        await #expect(throws: (any Error).self) {
            _ = try await ArchiveService.createArchive(
                names: ["no-such-item"],
                in: folder,
                archiveName: "Broken.tar.gz",
                format: .tarGzip
            )
        }
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("Broken.tar.gz").path))
    }
}

// MARK: - Conflict counts (M5)

@Suite("Conflict counting")
struct ConflictCountTests {

    @Test("Names are matched the way the default volume compares them")
    func foldedNames() {
        let taken: Set<String> = ["Report.PDF", "Cafe\u{301}.txt"].reduce(into: []) {
            $0.insert(FileManagerViewModel.conflictKey($1))
        }
        #expect(FileManagerViewModel.conflictCount(of: ["report.pdf", "Café.txt", "other.txt"], in: taken) == 2)
        #expect(FileManagerViewModel.conflictCount(of: [String](), in: taken) == 0)
    }

    @Test("One listing gives what's in a folder")
    func takenNames() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("FileFlussConflicts-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data().write(to: folder.appendingPathComponent("A.txt"))
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("Sub"), withIntermediateDirectories: true)

        let taken = await FileManagerViewModel.takenNames(in: folder)
        #expect(FileManagerViewModel.conflictCount(of: ["a.txt", "sub", "b.txt"], in: taken) == 2)
    }
}

// MARK: - Duplicates (M27)

@MainActor
@Suite("Visible duplicate groups")
struct VisibleDuplicateGroupsTests {

    private func group(_ name: String, size: Int64, confidence: DuplicateConfidence = .identical) -> DuplicateGroup {
        let entry = { (path: String) in
            DuplicateEntry(
                location: .local, locationName: "This Mac", path: path,
                name: name, size: size, modificationDate: nil,
                hashes: [], isReadableLocally: true
            )
        }
        return DuplicateGroup(size: size, confidence: confidence, members: [entry("/a/\(name)"), entry("/b/\(name)")])
    }

    @Test("Worked out once per change of what it depends on")
    func memoised() {
        let memo = DuplicateDetector.VisibleGroupsMemo()
        let groups = [group("big", size: 5_000), group("small", size: 10), group("maybe", size: 900, confidence: .likely)]

        let first = memo.groups(groups, version: 1, minimumSize: 0, includeLikely: true, order: .largestFirst)
        _ = memo.groups(groups, version: 1, minimumSize: 0, includeLikely: true, order: .largestFirst)
        #expect(memo.computations == 1)
        #expect(first.map(\.name) == ["big", "maybe", "small"])

        let filtered = memo.groups(groups, version: 1, minimumSize: 100, includeLikely: false, order: .largestFirst)
        #expect(memo.computations == 2)
        #expect(filtered.map(\.name) == ["big"])

        let changed = memo.groups([group("new", size: 1)], version: 2, minimumSize: 0, includeLikely: false, order: .largestFirst)
        #expect(memo.computations == 3)
        #expect(changed.map(\.name) == ["new"])
    }
}

// MARK: - Search popup (H8)

@MainActor
@Suite("Search result grouping")
struct SearchResultGroupingTests {

    private func local(_ name: String) -> SearchResultItem {
        .local(FileItem(
            url: URL(fileURLWithPath: "/tmp/search-test/\(name)"), name: name,
            isDirectory: false, size: 1, modificationDate: .distantPast
        ))
    }

    @Test("Groups and filters follow the results as they stream in")
    func cachesFollowResults() {
        let vm = SearchViewModel()
        let account = UUID()
        vm.results = [local("a.txt")]
        #expect(vm.groupedResults.map(\.items.count) == [1])
        #expect(vm.availableSources.count == 2)

        let cloudItem = CloudFileItem(id: "/b.txt", name: "b.txt", path: "/b.txt", isDirectory: false, size: 1, modificationDate: .distantPast, checksum: nil)
        vm.results.append(contentsOf: [local("c.txt"), .cloud(cloudItem, accountId: account, accountName: "Drive")])
        #expect(vm.groupedResults.map(\.items.count) == [2, 1])
        #expect(vm.availableSources.count == 3)
        #expect(vm.filteredResults.count == 3)

        vm.sourceFilter = .cloud(account)
        #expect(vm.filteredResults.count == 1)
        #expect(vm.groupedResults.map(\.source) == ["Drive"])

        vm.results = []
        #expect(vm.groupedResults.isEmpty)
        #expect(vm.availableSources.count == 1)
    }
}

// MARK: - Storage scan (H7)

@MainActor
@Suite("Storage scan")
struct StorageScanSupersedeTests {

    @Test("A slow rebuild pushes the next one back by four times its duration")
    func slowRebuildBacksOff() {
        let builtAt = Date(timeIntervalSinceReferenceDate: 10)

        // A quick build keeps the fixed interval, counted from when it finished.
        #expect(StorageScanner.nextPartialDue(builtAt: builtAt, buildDuration: 0.1)
            == Date(timeIntervalSinceReferenceDate: 10.75))

        // A 2 s build (a big source) waits 8 s, not 0.75 s: the walk keeps
        // four fifths of the time.
        #expect(StorageScanner.nextPartialDue(builtAt: builtAt, buildDuration: 2)
            == Date(timeIntervalSinceReferenceDate: 18))
    }

    @Test("A scan that has been superseded doesn't overwrite the new one")
    func supersededScan() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("FileFlussScan-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let first = base.appendingPathComponent("First", isDirectory: true)
        let second = base.appendingPathComponent("Second", isDirectory: true)
        for folder in [first, second] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        for index in 0..<2_000 {
            try Data(count: 10).write(to: first.appendingPathComponent("f\(index).bin"))
        }
        try Data(count: 7).write(to: second.appendingPathComponent("only.bin"))

        let scanner = StorageScanner()
        scanner.scan(.local(url: first))
        scanner.scan(.local(url: second))

        for _ in 0..<500 where scanner.isScanning || scanner.report == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        // Give the first walk time to finish too, had it gone on.
        try await Task.sleep(for: .milliseconds(200))

        #expect(!scanner.isScanning)
        #expect(scanner.report?.root.name == "Second")
        #expect(scanner.report?.fileCount == 1)
        #expect(scanner.report?.wasCancelled == false)
    }
}

// MARK: - Archive listing reused for extraction (H9)

@Suite("Extraction reuses the caller's listing")
struct ArchiveListingReuseTests {

    /// A tar.gz holding `sample/a.txt` and `sample/sub/b.txt`.
    private func makeTarball(in root: URL) throws -> URL {
        let sample = root.appendingPathComponent("sample/sub", isDirectory: true)
        try FileManager.default.createDirectory(at: sample, withIntermediateDirectories: true)
        try Data("aaa".utf8).write(to: root.appendingPathComponent("sample/a.txt"))
        try Data("bbbb".utf8).write(to: root.appendingPathComponent("sample/sub/b.txt"))
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.arguments = ["czf", "sample.tar.gz", "sample"]
        tar.currentDirectoryURL = root
        try tar.run()
        tar.waitUntilExit()
        return root.appendingPathComponent("sample.tar.gz")
    }

    private func entry(_ path: String, encrypted: Bool = false) -> ArchiveEntry {
        ArchiveEntry(path: path, isDirectory: false, isSymlink: false, size: 3,
                     modificationDate: Date(timeIntervalSince1970: 1_700_000_000), isEncrypted: encrypted)
    }

    @Test("extractAll works from the listing it's handed, without reading one of its own")
    func extractAllUsesListing() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let archive = try makeTarball(in: root)
        // Only one of the two files: had extractAll listed the archive again,
        // both would come out.
        let listed = ArchiveTree(rawEntries: [entry("sample/a.txt")])
        let destination = root.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)

        try await ArchiveService.extractAll(from: archive, format: .tarGzip, into: destination, listed: listed)

        #expect(read(destination.appendingPathComponent("sample/a.txt")) == "aaa")
        #expect(!FileManager.default.fileExists(atPath: destination.appendingPathComponent("sample/sub/b.txt").path))
    }

    @Test("Without a listing, extractAll still reads its own and unpacks everything")
    func extractAllListsWhenNeeded() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let archive = try makeTarball(in: root)
        let destination = root.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)

        try await ArchiveService.extractAll(from: archive, format: .tarGzip, into: destination)

        #expect(read(destination.appendingPathComponent("sample/a.txt")) == "aaa")
        #expect(read(destination.appendingPathComponent("sample/sub/b.txt")) == "bbbb")
    }

    @Test("unpack passes the listing on, encryption check included")
    func unpackUsesListing() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let archive = try makeTarball(in: root)
        let target = root.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)

        let full = try await ArchiveService.list(archive, format: .tarGzip)
        let landed = try await FileManagerViewModel.unpack(
            archive: archive, named: "sample.tar.gz", format: .tarGzip, into: target,
            isTaken: { _ in false }, listed: full
        )
        #expect(landed.lastPathComponent == "sample")
        #expect(read(landed.appendingPathComponent("sub/b.txt")) == "bbbb")

        // A listing that says "encrypted" is believed: nothing is unpacked.
        let locked = ArchiveTree(rawEntries: [entry("sample/a.txt", encrypted: true)])
        let other = root.appendingPathComponent("other", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        await #expect(throws: ArchiveError.self) {
            _ = try await FileManagerViewModel.unpack(
                archive: archive, named: "sample.tar.gz", format: .tarGzip, into: other,
                isTaken: { _ in false }, listed: locked
            )
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: other.path).isEmpty)
    }
}

// MARK: - Transfer result counts (M9)

@Suite("Transfer result counts")
@MainActor
struct TransferResultCountTests {

    @Test("Counts follow what is recorded, failAll included")
    func runningCounts() {
        let transfer = TransferProgress(operation: "Copying", totalItems: 10)
        transfer.recordSuccess("a")
        transfer.recordSuccess("b")
        transfer.recordSkip("c")
        transfer.recordFailure("d", error: "x")
        transfer.failAll(["e", "f"], error: "y")
        #expect(transfer.successCount == 2)
        #expect(transfer.failureCount == 3)
        #expect(transfer.skippedCount == 1)
        #expect(transfer.itemResults.count == 6)
        #expect(transfer.succeededNames == ["a", "b"])
        #expect(transfer.hasErrors)
        #expect(!transfer.completedCleanly)
    }
}

// MARK: - Sync folder creation (M2)

@Suite("Sync creates each destination folder once")
@MainActor
struct SyncFolderCreationTests {

    private func plan(_ operations: [SyncOperation]) -> SyncPlan {
        SyncPlan(mode: .mirror, direction: .leftToRight, operations: operations,
                 filesToAdd: 0, filesToReplace: 0, filesToDelete: 0, foldersToAdd: 0, foldersToDelete: 0,
                 downloadBytes: 0, uploadBytes: 0, totalBytes: 0, netDestinationDelta: 0,
                 sourceEntryCount: 0, destinationEntryCount: 0)
    }

    private func mkdirs(_ log: EventLog) -> [String] {
        log.all.filter { $0.hasPrefix("mkdir:") }
    }

    @Test("A folder the plan creates isn't created again before each of its files")
    func plannedFolder() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        for name in ["a", "b", "c"] { try write(name, to: folder.appendingPathComponent("sub/\(name).txt")) }
        let provider = FakeProvider()
        provider.addFolder("/backup")
        let log = EventLog()
        provider.log = log

        try await withAccount(provider) { accountId in
            let progress = TransferProgress(operation: "Syncing", totalItems: 4)
            await SyncExecutor.execute(
                plan: plan([.add(relativePath: "sub", isDirectory: true, bytes: 0),
                            .add(relativePath: "sub/a.txt", isDirectory: false, bytes: 1),
                            .add(relativePath: "sub/b.txt", isDirectory: false, bytes: 1),
                            .add(relativePath: "sub/c.txt", isDirectory: false, bytes: 1)]),
                source: .local(folder),
                destination: .cloud(accountId: accountId, rootPath: "/backup"),
                progress: progress
            )
            #expect(progress.failureCount == 0)
        }
        #expect(mkdirs(log) == ["mkdir:/backup/sub"])
        #expect(provider.text("/backup/sub/c.txt") == "c")
    }

    @Test("Without a folder op, a file's parent is created once for all its siblings")
    func implicitFolder() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        for name in ["a", "b", "c"] { try write(name, to: folder.appendingPathComponent("sub/\(name).txt")) }
        let provider = FakeProvider()
        provider.addFolder("/backup")
        let log = EventLog()
        provider.log = log

        try await withAccount(provider) { accountId in
            let progress = TransferProgress(operation: "Syncing", totalItems: 3)
            await SyncExecutor.execute(
                plan: plan(["a", "b", "c"].map { .add(relativePath: "sub/\($0).txt", isDirectory: false, bytes: 1) }),
                source: .local(folder),
                destination: .cloud(accountId: accountId, rootPath: "/backup"),
                progress: progress
            )
            #expect(progress.failureCount == 0)
        }
        #expect(mkdirs(log) == ["mkdir:/backup/sub"])
        #expect(provider.allPaths == ["/backup", "/backup/sub", "/backup/sub/a.txt", "/backup/sub/b.txt", "/backup/sub/c.txt"])
    }

    @Test("A deleted folder is forgotten, with everything under it")
    func forgottenAfterDelete() {
        let folders = SyncKnownFolders()
        folders.insert("/backup/sub")
        folders.insert("/backup/sub/deeper")
        folders.insert("/backup/subway")
        folders.forget("/backup/sub")
        #expect(!folders.contains("/backup/sub"))
        #expect(!folders.contains("/backup/sub/deeper"))
        #expect(folders.contains("/backup/subway"))
    }

    @Test("Local destinations get their nested folders too")
    func localDestination() async throws {
        let source = try temporaryFolder()
        let destination = try temporaryFolder()
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: destination)
        }
        for name in ["a", "b"] { try write(name, to: source.appendingPathComponent("x/y/\(name).txt")) }

        let progress = TransferProgress(operation: "Syncing", totalItems: 2)
        await SyncExecutor.execute(
            plan: plan(["a", "b"].map { .add(relativePath: "x/y/\($0).txt", isDirectory: false, bytes: 1) }),
            source: .local(source),
            destination: .local(destination),
            progress: progress
        )
        #expect(progress.failureCount == 0)
        #expect(read(destination.appendingPathComponent("x/y/a.txt")) == "a")
        #expect(read(destination.appendingPathComponent("x/y/b.txt")) == "b")
    }
}
