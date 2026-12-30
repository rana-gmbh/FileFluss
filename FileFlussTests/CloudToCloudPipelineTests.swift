import Testing
import Foundation
import FileFlussCore
@testable import FileFluss

// MARK: - The prefetcher on its own

@Suite("Downloads run ahead of the uploads, within limits")
struct DownloadPrefetcherTests {

    /// Writes "file <index>" after a short pause, counting calls.
    private static func fetcher(
        delay: Duration = .milliseconds(5),
        failing: Set<Int> = [],
        hangFrom: Int? = nil
    ) -> DownloadPrefetcher.Fetch {
        { index, folder in
            if let hangFrom, index >= hangFrom {
                // Holds until cancelled, like a stalled connection.
                try await Task.sleep(for: .seconds(60))
            }
            try await Task.sleep(for: delay)
            if failing.contains(index) { throw CloudProviderError.serverError(503) }
            let url = folder.appendingPathComponent("file-\(index).txt")
            try Data("file \(index)".utf8).write(to: url)
            return url
        }
    }

    private func leftovers(in folder: URL) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
    }

    @Test("Files come out in order, and no more run or wait than allowed")
    func orderAndLimits() async throws {
        let staging = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: staging) }
        let queue = DownloadPrefetcher(
            sizes: Array(repeating: 10, count: 12),
            stagingDirectory: staging,
            limits: .init(concurrentDownloads: 2, filesAhead: 3, bytesAhead: 1_000),
            fetch: Self.fetcher()
        )
        await queue.start()
        for index in 0..<12 {
            let url = try await queue.take(index)
            #expect(read(url) == "file \(index)")
            await queue.release(index)
            #expect(!FileManager.default.fileExists(atPath: url.path), "a released file is deleted at once")
        }
        #expect(await queue.peakConcurrentDownloads <= 2)
        #expect(await queue.peakHeldFiles <= 3)
        await queue.shutDown()
        #expect(leftovers(in: staging).isEmpty)
    }

    @Test("The byte allowance caps what is staged; a bigger file still goes, alone")
    func byteAllowance() async throws {
        let staging = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: staging) }
        let queue = DownloadPrefetcher(
            sizes: [100, 100, 100, 100, 900, 100],
            stagingDirectory: staging,
            limits: .init(concurrentDownloads: 4, filesAhead: 10, bytesAhead: 250),
            fetch: Self.fetcher()
        )
        await queue.start()
        for index in 0..<6 {
            _ = try await queue.take(index)
            await queue.release(index)
        }
        #expect(await queue.peakHeldFiles <= 2)
        await queue.shutDown()
    }

    @Test("A failed download is reported for that file only")
    func failureIsPerFile() async throws {
        let staging = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: staging) }
        let queue = DownloadPrefetcher(
            sizes: [1, 1, 1, 1],
            stagingDirectory: staging,
            limits: .init(concurrentDownloads: 2, filesAhead: 4, bytesAhead: 100),
            fetch: Self.fetcher(failing: [1])
        )
        await queue.start()
        _ = try await queue.take(0)
        await queue.release(0)
        await #expect(throws: CloudProviderError.self) { try await queue.take(1) }
        let third = try await queue.take(2)
        #expect(read(third) == "file 2")
        await queue.release(2)
        await queue.shutDown()
        #expect(leftovers(in: staging).isEmpty)
    }

    @Test("Asking for a later file gives up the ones skipped")
    func skippedFilesAreDiscarded() async throws {
        let staging = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: staging) }
        let queue = DownloadPrefetcher(
            sizes: Array(repeating: 1, count: 6),
            stagingDirectory: staging,
            limits: .init(concurrentDownloads: 2, filesAhead: 3, bytesAhead: 100),
            fetch: Self.fetcher()
        )
        await queue.start()
        // Files 0–3 belong to an item that failed; 4 is the next one's.
        let url = try await queue.take(4)
        #expect(read(url) == "file 4")
        await queue.release(4)
        // Only file 5 can be left now, and it is the next to be asked for.
        let last = try await queue.take(5)
        await queue.release(5)
        #expect(read(last) == nil)
        await queue.shutDown()
        #expect(leftovers(in: staging).isEmpty)
    }

    @Test("Shutting down part way stops the downloads and leaves nothing staged")
    func shutDownCleansUp() async throws {
        let staging = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: staging) }
        let queue = DownloadPrefetcher(
            sizes: Array(repeating: 1, count: 6),
            stagingDirectory: staging,
            limits: .init(concurrentDownloads: 3, filesAhead: 6, bytesAhead: 100),
            fetch: Self.fetcher(hangFrom: 2)
        )
        await queue.start()
        _ = try await queue.take(0)
        // File 1 is staged and never taken; 2 and 3 hang mid-download.
        try await Task.sleep(for: .milliseconds(50))
        let waiting = Task { try await queue.take(2) }
        try await Task.sleep(for: .milliseconds(20))
        await queue.shutDown()
        await #expect(throws: CancellationError.self) { try await waiting.value }
        await #expect(throws: CancellationError.self) { try await queue.take(3) }
        #expect(leftovers(in: staging).isEmpty)
    }

    @Test("A cancelled consumer stops waiting")
    func cancelledTake() async throws {
        let staging = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: staging) }
        let queue = DownloadPrefetcher(
            sizes: [1],
            stagingDirectory: staging,
            fetch: Self.fetcher(hangFrom: 0)
        )
        await queue.start()
        let waiting = Task { try await queue.take(0) }
        try await Task.sleep(for: .milliseconds(20))
        waiting.cancel()
        await #expect(throws: CancellationError.self) { try await waiting.value }
        await queue.shutDown()
        #expect(leftovers(in: staging).isEmpty)
    }
}

// MARK: - A transfer between two accounts

@MainActor
@Suite("A transfer between two accounts uploads as files come down", .serialized)
struct CloudToCloudPipelineTests {

    private static func file(_ path: String, size: Int64) -> CloudFileItem {
        CloudFileItem(id: path, name: (path as NSString).lastPathComponent, path: path, isDirectory: false, size: size, modificationDate: Date(timeIntervalSince1970: 1_000), checksum: nil)
    }

    private static func folder(_ path: String) -> CloudFileItem {
        CloudFileItem(id: path, name: (path as NSString).lastPathComponent, path: path, isDirectory: true, size: 0, modificationDate: Date(timeIntervalSince1970: 1_000), checksum: nil)
    }

    /// Runs a transfer the way the panels do, with small limits and its own
    /// staging prefix. Returns whether anything with that prefix was left.
    private func transfer(
        _ items: [CloudFileItem],
        from source: FakeProvider,
        to target: FakeProvider,
        into path: String = "/",
        move: Bool = false,
        limits: DownloadPrefetcher.Limits = .init(concurrentDownloads: 1, filesAhead: 2, bytesAhead: 1_000_000),
        progress: TransferProgress
    ) async throws -> Bool {
        let prefix = "c2c-test-\(UUID().uuidString)"
        let savedLimits = CloudToCloudTransfer.limits
        let savedPrefix = CloudToCloudTransfer.stagingPrefix
        CloudToCloudTransfer.limits = limits
        CloudToCloudTransfer.stagingPrefix = prefix
        defer {
            CloudToCloudTransfer.limits = savedLimits
            CloudToCloudTransfer.stagingPrefix = savedPrefix
        }
        try await withAccount(source) { sourceId in
            try await withAccount(target) { targetId in
                let sourceVM = CloudFileManagerViewModel(accountId: sourceId)
                let targetVM = CloudFileManagerViewModel(accountId: targetId)
                progress.task = Task {
                    await CloudToCloudTransfer.run(items: items, from: sourceVM, to: targetVM, targetSubfolderPath: path, progress: progress, deleteFromSource: move)
                }
                await progress.task?.value
            }
        }
        let base = StagingLocation.base()
        let names = (try? FileManager.default.contentsOfDirectory(atPath: base.path)) ?? []
        return names.contains { $0.hasPrefix(prefix) }
    }

    @Test("The first upload starts before the last download has finished")
    func uploadsOverlapDownloads() async throws {
        let log = EventLog()
        let source = FakeProvider()
        let target = FakeProvider()
        source.log = log
        target.log = log
        let names = ["a.txt", "b.txt", "c.txt", "d.txt"]
        for name in names { source.put("/\(name)", "content of \(name)") }
        // The last download waits until something has gone up. Downloading
        // everything first would hold it the full five seconds instead.
        source.beforeDownload = { path in
            guard path == "/d.txt" else { return }
            for _ in 0..<500 where !log.contains(prefix: "up:") {
                try? await Task.sleep(for: .milliseconds(10))
            }
        }

        let progress = TransferProgress(operation: "Copying", totalItems: names.count)
        let leftovers = try await transfer(names.map { Self.file("/\($0)", size: Int64("content of \($0)".utf8.count)) }, from: source, to: target, progress: progress)

        let firstUpload = try #require(log.index(of: "up:/a.txt"))
        let lastDownload = try #require(log.index(of: "downloaded:/d.txt"))
        #expect(firstUpload < lastDownload)
        for name in names { #expect(target.text("/\(name)") == "content of \(name)") }
        #expect(progress.succeededNames == Set(names))
        #expect(progress.isComplete && progress.completedCleanly)
        #expect(progress.downloadStartTime != nil && progress.uploadStartTime != nil)
        #expect(progress.downloadBytes == progress.expectedBytesDownload)
        #expect(progress.uploadBytes == progress.expectedBytesUpload)
        #expect(progress.totalFiles == 4)
        #expect(progress.fraction == 1)
        #expect(!leftovers, "nothing stays in staging")
    }

    /// A name whose encrypted form is as long as Cryptomator makes them.
    private static let longName = String(repeating: "n", count: 130) + ".txt"

    /// Two accounts, the first with a vault in "/Docs" that is known, open
    /// and holds a few files, beside an ordinary one.
    private func withOpenVault(
        _ body: (_ source: (id: UUID, cloud: FakeProvider), _ target: (id: UUID, cloud: FakeProvider), CryptomatorVaultSessions, CryptomatorVaultSessions.KnownVault) async throws -> Void
    ) async throws {
        let source = FakeProvider()
        let target = FakeProvider()
        source.addFolder("/Docs")
        source.put("/Docs/plain.txt", "plain")
        target.addFolder("/Backup")
        try await withAccount(source) { sourceId in
            try await withAccount(target) { targetId in
                let sessions = CryptomatorVaultSessions(defaults: .scratch())
                _ = try await CryptomatorVaultProvider.create(inner: source, vaultPath: "/Docs/Vault", passphrase: "correct horse", scryptCost: 1024)
                let vault = try await sessions.unlock(accountId: sourceId, path: "/Docs/Vault", passphrase: "correct horse", rememberPassword: false)
                let account = try #require(await SyncEngine.shared.provider(for: sourceId))
                try await upload("secret", to: "/Docs/Vault/a.txt", on: account)
                try await upload("long", to: "/Docs/Vault/" + Self.longName, on: account)
                try await account.createDirectory(at: "/Docs/Vault/Sub")
                try await upload("deep", to: "/Docs/Vault/Sub/b.txt", on: account)
                try await body((sourceId, source), (targetId, target), sessions, vault)
                await SearchIndex.shared.dropCloudAccount(accountId: sourceId)
                await SearchIndex.shared.dropCloudAccount(accountId: targetId)
            }
        }
    }

    private func upload(_ text: String, to path: String, on provider: any CloudProvider) async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        try write(text, to: folder.appendingPathComponent("file.txt"))
        try await provider.uploadFile(from: folder.appendingPathComponent("file.txt"), to: path)
    }

    private func text(at path: String, account: UUID) async throws -> String? {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        try await SyncEngine.shared.provider(for: account)?.downloadFile(remotePath: path, to: folder.appendingPathComponent("file.txt"))
        return read(folder.appendingPathComponent("file.txt"))
    }

    /// Transfers one item to "/Backup" and returns the panel it went to.
    @discardableResult
    private func send(_ item: CloudFileItem, from source: UUID, to target: UUID, isMove: Bool) async -> CloudFileManagerViewModel {
        let targetVM = CloudFileManagerViewModel(accountId: target)
        let progress = TransferProgress(operation: isMove ? "Moving" : "Copying", totalItems: 1)
        await CloudToCloudTransfer.run(
            items: [item], from: CloudFileManagerViewModel(accountId: source), to: targetVM,
            targetSubfolderPath: "/Backup", progress: progress, deleteFromSource: isMove
        )
        #expect(progress.failureCount == 0)
        return targetVM
    }

    @Test("A vault moved to another account stays a vault, whether it is locked or open", arguments: [true, false])
    func movedVaults(isLocked: Bool) async throws {
        try await withOpenVault { source, target, sessions, vault in
            await TagStore.shared.setTags([("/Docs/Vault/a.txt", [FileTag(name: "Tax", color: .red)])], account: source.id)
            let before = try #require(await SyncEngine.shared.provider(for: source.id))
            if isLocked { await sessions.lock(vault) }
            await send(Self.folder("/Docs/Vault"), from: source.id, to: target.id, isMove: true)

            #expect(source.cloud.paths.allSatisfy { !$0.hasPrefix("/Docs/Vault") })
            #expect(target.cloud.paths.contains("/Backup/Vault/vault.cryptomator"))
            #expect(target.cloud.paths.allSatisfy { !$0.hasSuffix(".txt") }, "nothing arrives decrypted")

            // The entry goes with it, and an open vault stays open.
            let known = try #require(sessions.known.first { $0.id == vault.id })
            #expect(known.accountId == target.id && known.path == "/Backup/Vault" && known.deletedOn == nil)
            #expect(known.keychainKey == vault.keychainKey)
            #expect(sessions.known.count == 1)
            #expect(sessions.isUnlocked(known) == !isLocked)
            if isLocked {
                try await sessions.unlock(accountId: target.id, path: "/Backup/Vault", passphrase: "correct horse", rememberPassword: false)
            }
            #expect(try await text(at: "/Backup/Vault/a.txt", account: target.id) == "secret")
            #expect(try await text(at: "/Backup/Vault/" + Self.longName, account: target.id) == "long")
            #expect(try await text(at: "/Backup/Vault/Sub/b.txt", account: target.id) == "deep")
            #expect(await TagStore.shared.tags(account: target.id, path: "/Backup/Vault/a.txt").map(\.name) == ["Tax"])

            // What is written into it is encrypted there; the old place takes nothing.
            let moved = try #require(await SyncEngine.shared.provider(for: target.id))
            try await upload("new", to: "/Backup/Vault/new.txt", on: moved)
            #expect(target.cloud.text("/Backup/Vault/new.txt") == nil)
            if !isLocked {
                await #expect(throws: CryptomatorVaultError.vaultGone) { try await upload("late", to: "/Docs/Vault/late.txt", on: before) }
            }
            #expect(source.cloud.paths.allSatisfy { !$0.hasPrefix("/Docs/Vault") })
        }
    }

    @Test("A copy of an open vault is a vault of its own, drawn as one, with the same password")
    func copiedVault() async throws {
        try await withOpenVault { source, target, sessions, vault in
            let panel = await send(Self.folder("/Docs/Vault"), from: source.id, to: target.id, isMove: false)
            #expect(target.cloud.paths.allSatisfy { !$0.hasSuffix(".txt") }, "nothing arrives decrypted")
            #expect(sessions.known == [vault])
            #expect(sessions.isUnlocked(vault))
            #expect(try await text(at: "/Docs/Vault/a.txt", account: source.id) == "secret")

            await panel.navigateTo("/Backup")
            for _ in 0..<100 where panel.recognizedVaults.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
            #expect(panel.recognizedVaults == ["/Backup/Vault"])
            try await sessions.unlock(accountId: target.id, path: "/Backup/Vault", passphrase: "correct horse", rememberPassword: false)
            #expect(try await text(at: "/Backup/Vault/Sub/b.txt", account: target.id) == "deep")
        }
    }

    @Test("A folder that holds an open vault takes it along encrypted, and its other files as they are")
    func movedFolderAroundAVault() async throws {
        try await withOpenVault { (source, target, sessions, vault) async throws -> Void in
            await send(Self.folder("/Docs"), from: source.id, to: target.id, isMove: true)
            #expect(target.cloud.text("/Backup/Docs/plain.txt") == "plain")
            #expect(target.cloud.paths.filter { $0.hasSuffix(".txt") } == ["/Backup/Docs/plain.txt"])
            #expect(!source.cloud.paths.contains("/Docs"))
            #expect(sessions.known.first { $0.id == vault.id }?.path == "/Backup/Docs/Vault")
            #expect(try await text(at: "/Backup/Docs/Vault/a.txt", account: target.id) == "secret")
        }
    }

    @Test("What is taken out of an open vault arrives decrypted, as it always has")
    func movedOutOfAVault() async throws {
        try await withOpenVault { (source, target, sessions, vault) async throws -> Void in
            await send(Self.folder("/Docs/Vault/Sub"), from: source.id, to: target.id, isMove: true)
            #expect(target.cloud.text("/Backup/Sub/b.txt") == "deep")
            #expect(sessions.isUnlocked(vault))
            #expect(try await text(at: "/Docs/Vault/a.txt", account: source.id) == "secret")
        }
    }

    @Test("Folders are created before the files that go in them")
    func foldersFirst() async throws {
        let log = EventLog()
        let source = FakeProvider()
        let target = FakeProvider()
        target.log = log
        source.addFolder("/tree")
        source.addFolder("/tree/sub")
        source.addFolder("/tree/empty")
        source.put("/tree/a.txt", "a")
        source.put("/tree/sub/b.txt", "b")

        let progress = TransferProgress(operation: "Copying", totalItems: 1)
        let leftovers = try await transfer([Self.folder("/tree")], from: source, to: target, progress: progress)

        let entries = log.all
        let root = try #require(entries.firstIndex(of: "mkdir:/tree"))
        let sub = try #require(entries.firstIndex(of: "mkdir:/tree/sub"))
        #expect(entries.contains("mkdir:/tree/empty"))
        #expect(root < (entries.firstIndex(of: "up:/tree/a.txt") ?? -1))
        #expect(sub < (entries.firstIndex(of: "up:/tree/sub/b.txt") ?? -1))
        #expect(target.text("/tree/a.txt") == "a")
        #expect(target.text("/tree/sub/b.txt") == "b")
        #expect(progress.succeededNames == ["tree"])
        #expect(progress.transferredFolderNames == ["tree"])
        #expect(!leftovers)
    }

    /// A tree whose folders take a while to list: four folders listed at
    /// once must give exactly what one at a time did — the same folders made
    /// in the same order, the same files sent in the same order.
    @Test("Listing folders in parallel plans exactly what one at a time did")
    func parallelWalkMatchesSequential() async throws {
        let source = FakeProvider()
        source.addFolder("/tree")
        for top in 1...4 {
            source.addFolder("/tree/d\(top)")
            source.put("/tree/d\(top)/f.txt", "f\(top)")
            for inner in 1...3 {
                source.addFolder("/tree/d\(top)/e\(inner)")
                source.put("/tree/d\(top)/e\(inner)/g.txt", "g\(top)\(inner)")
            }
        }
        source.addFolder("/tree/d2/e1/deep")
        source.put("/tree/d2/e1/deep/h.txt", "h")
        source.put("/tree/top.txt", "top")
        source.put("/single.txt", "single")
        source.listingDelay = .milliseconds(20)

        func run(parallel: Int) async throws -> (log: [String], target: FakeProvider, progress: TransferProgress) {
            let saved = CloudToCloudTransfer.parallelWalkListings
            CloudToCloudTransfer.parallelWalkListings = parallel
            defer { CloudToCloudTransfer.parallelWalkListings = saved }
            let log = EventLog()
            let target = FakeProvider()
            target.log = log
            let progress = TransferProgress(operation: "Copying", totalItems: 2)
            let leftovers = try await transfer([Self.folder("/tree"), Self.file("/single.txt", size: 6)], from: source, to: target, progress: progress)
            #expect(!leftovers)
            return (log.all.filter { $0.hasPrefix("mkdir:") || $0.hasPrefix("up:") }, target, progress)
        }

        let sequential = try await run(parallel: 1)
        #expect(source.peakConcurrentListings == 1)
        let parallel = try await run(parallel: 4)
        #expect(source.peakConcurrentListings > 1)
        #expect(source.peakConcurrentListings <= 4)

        #expect(parallel.log == sequential.log)
        #expect(sequential.log.filter { $0.hasPrefix("mkdir:") }.count == 18)
        #expect(parallel.target.text("/tree/d2/e1/deep/h.txt") == "h")
        #expect(parallel.progress.succeededNames == ["tree", "single.txt"])
        #expect(parallel.progress.succeededNames == sequential.progress.succeededNames)
        // Every folder is made before anything inside it.
        let made = parallel.log
        for (index, entry) in made.enumerated() {
            let path = String(entry.split(separator: ":", maxSplits: 1)[1])
            let parent = (path as NSString).deletingLastPathComponent
            guard parent != "/" else { continue }
            let parentMade = made.firstIndex(of: "mkdir:\(parent)")
            #expect(parentMade != nil && parentMade! < index, "\(entry) before its folder")
        }
    }

    @Test("An unreadable folder deep in the tree fails its item, whether listed in parallel or not")
    func parallelWalkKeepsErrors() async throws {
        let source = FakeProvider()
        source.addFolder("/tree")
        for top in 1...5 {
            source.addFolder("/tree/d\(top)")
            source.put("/tree/d\(top)/f.txt", "f\(top)")
        }
        source.failListing(of: "/tree/d4")
        source.put("/after.txt", "after")
        source.listingDelay = .milliseconds(10)

        for parallel in [1, 4] {
            let saved = CloudToCloudTransfer.parallelWalkListings
            CloudToCloudTransfer.parallelWalkListings = parallel
            defer { CloudToCloudTransfer.parallelWalkListings = saved }
            let target = FakeProvider()
            let progress = TransferProgress(operation: "Copying", totalItems: 2)
            let leftovers = try await transfer([Self.folder("/tree"), Self.file("/after.txt", size: 5)], from: source, to: target, progress: progress)
            #expect(progress.itemResults.first { $0.name == "tree" }?.status == .failed, "parallel \(parallel)")
            #expect(progress.succeededNames == ["after.txt"], "parallel \(parallel)")
            #expect(target.text("/tree/d1/f.txt") == nil, "nothing of a tree that couldn't be read is sent")
            #expect(!leftovers)
        }
    }

    @Test("A download failing part way fails its item only; a move keeps that source")
    func failurePartWay() async throws {
        let source = FakeProvider()
        let target = FakeProvider()
        source.addFolder("/photos")
        for index in 1...5 { source.put("/photos/\(index).jpg", "photo \(index)") }
        source.put("/z.txt", "zed")
        source.failDownload(of: "/photos/3.jpg")

        let progress = TransferProgress(operation: "Moving", totalItems: 2)
        let leftovers = try await transfer(
            [Self.folder("/photos"), Self.file("/z.txt", size: 3)],
            from: source, to: target, move: true, progress: progress
        )

        #expect(progress.succeededNames == ["z.txt"])
        #expect(progress.failureCount == 1)
        #expect(progress.itemResults.first { $0.name == "photos" }?.status == .failed)
        #expect(target.text("/z.txt") == "zed")
        // The failed folder's source is all still there; the file that made
        // it across was moved.
        for index in 1...5 { #expect(source.text("/photos/\(index).jpg") == "photo \(index)") }
        #expect(source.text("/z.txt") == nil)
        #expect(!leftovers, "the files staged for the failed folder were deleted")
    }

    @Test("An upload failing part way fails its item, and the rest go on")
    func uploadFailure() async throws {
        let source = FakeProvider()
        let target = FakeProvider()
        source.put("/a.txt", "a")
        source.put("/bad.txt", "b")
        source.put("/c.txt", "c")
        target.failUploads(named: "bad.txt")

        let progress = TransferProgress(operation: "Copying", totalItems: 3)
        let leftovers = try await transfer(
            ["/a.txt", "/bad.txt", "/c.txt"].map { Self.file($0, size: 1) },
            from: source, to: target, progress: progress
        )
        #expect(progress.succeededNames == ["a.txt", "c.txt"])
        #expect(progress.failureCount == 1)
        #expect(target.text("/c.txt") == "c")
        #expect(!leftovers)
    }

    @Test("A folder the target refuses gets no files, and a move keeps the source")
    func refusedFolder() async throws {
        let source = FakeProvider()
        let target = FakeProvider()
        // As IDrive does.
        target.refusesFolderName = { $0.contains(".") }
        source.addFolder("/tree")
        source.addFolder("/tree/v1.0")
        source.put("/tree/v1.0/b.txt", "b")
        source.addFolder("/v2.0")
        source.put("/v2.0/c.txt", "c")
        source.put("/z.txt", "z")

        let progress = TransferProgress(operation: "Moving", totalItems: 3)
        let leftovers = try await transfer(
            [Self.folder("/tree"), Self.folder("/v2.0"), Self.file("/z.txt", size: 1)],
            from: source, to: target, move: true, progress: progress
        )

        #expect(progress.succeededNames == ["z.txt"])
        for name in ["v1.0", "v2.0"] {
            let expected = L10n.format("The folder “%@” couldn't be created, so nothing in it was copied: %@", name, "INVALID FOLDER NAME")
            #expect(progress.itemResults.contains { $0.status == .failed && $0.errorMessage == expected }, "\(name) is named")
        }
        #expect(source.text("/tree/v1.0/b.txt") == "b")
        #expect(source.text("/v2.0/c.txt") == "c")
        #expect(source.text("/z.txt") == nil)
        #expect(!target.paths.contains { $0.contains("v1.0") || $0.contains("v2.0") })
        #expect(!leftovers)
    }

    @Test("Cancelling part way stops, deletes nothing at the source, and cleans up")
    func cancelPartWay() async throws {
        let source = FakeProvider()
        let target = FakeProvider()
        let names = (1...6).map { "f\($0).txt" }
        for name in names { source.put("/\(name)", name) }
        let progress = TransferProgress(operation: "Moving", totalItems: names.count)
        // The fourth download cancels the transfer and then stalls, as a
        // slow connection would while the user presses Stop.
        source.beforeDownload = { path in
            guard path == "/f4.txt" else { return }
            await MainActor.run { progress.cancel() }
            try? await Task.sleep(for: .seconds(30))
        }

        let leftovers = try await transfer(
            names.map { Self.file("/\($0)", size: Int64($0.count)) },
            from: source, to: target, move: true,
            limits: .init(concurrentDownloads: 2, filesAhead: 3, bytesAhead: 1_000),
            progress: progress
        )

        #expect(progress.isComplete)
        #expect(progress.isCancelled)
        #expect(target.text("/f6.txt") == nil)
        // Only what arrived was moved; everything else is still at the source.
        let moved = progress.succeededNames
        #expect(moved.count < names.count)
        for name in names {
            if moved.contains(name) {
                #expect(target.text("/\(name)") == name)
                #expect(source.text("/\(name)") == nil)
            } else {
                #expect(source.text("/\(name)") == name)
            }
        }
        #expect(!leftovers)
    }

    @Test("Replace swaps in the new copy; Skip leaves the old one alone")
    func conflicts() async throws {
        let source = FakeProvider()
        let target = FakeProvider()
        source.put("/a.txt", "new a")
        source.put("/b.txt", "new b")
        target.put("/a.txt", "old a")
        target.put("/b.txt", "old b")

        let answerer = Task { @MainActor in
            while !Task.isCancelled {
                if let pending = ConflictPrompter.shared.current {
                    let choice: ConflictChoice = pending.conflict.source.name == "a.txt" ? .replace : .skip
                    ConflictPrompter.shared.resolve(ConflictResolution(choice: choice, applyToAll: false))
                }
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
        defer { answerer.cancel() }

        let progress = TransferProgress(operation: "Copying", totalItems: 2)
        let leftovers = try await transfer(
            [Self.file("/a.txt", size: 5), Self.file("/b.txt", size: 5)],
            from: source, to: target, progress: progress
        )
        #expect(target.text("/a.txt") == "new a")
        #expect(target.text("/b.txt") == "old b")
        #expect(target.allPaths == ["/a.txt", "/b.txt"], "no temporary copy left behind")
        #expect(progress.succeededNames == ["a.txt"])
        #expect(!leftovers)
    }

    @Test("⌘X/⌘V of files between accounts goes through the same pipeline, staged where Settings says")
    func pasteUsesPipeline() async throws {
        let prefix = "c2c-paste-\(UUID().uuidString)"
        let savedPrefix = CloudToCloudTransfer.stagingPrefix
        CloudToCloudTransfer.stagingPrefix = prefix
        defer { CloudToCloudTransfer.stagingPrefix = savedPrefix }

        let source = FakeProvider()
        let target = FakeProvider()
        source.put("/a.txt", "aaa")
        source.put("/b.txt", "bbbb")
        let stagedInSettingsFolder = EventLog()
        source.beforeDownload = { _ in
            let names = (try? FileManager.default.contentsOfDirectory(atPath: StagingLocation.base().path)) ?? []
            if names.contains(where: { $0.hasPrefix(prefix) }) { stagedInSettingsFolder.add("yes") }
        }

        try await withAccount(source) { sourceId in
            try await withAccount(target) { targetId in
                let state = AppState()
                await state.runCloudToCloudPaste(
                    sourceAccountId: sourceId, destAccountId: targetId, destPath: "/",
                    sourceItems: [("/a.txt", "a.txt"), ("/b.txt", "b.txt")],
                    isCut: true, destPanel: .right
                )
                let progress = try #require(state.rightTransfers.first)
                await progress.task?.value
                #expect(progress.succeededNames == ["a.txt", "b.txt"])
                #expect(progress.isComplete && progress.completedCleanly)
                #expect(progress.uploadBytes == 7)
            }
        }
        #expect(target.text("/a.txt") == "aaa")
        #expect(target.text("/b.txt") == "bbbb")
        #expect(source.allPaths.isEmpty, "a cut removes the sources that arrived")
        #expect(stagedInSettingsFolder.all.count == 2)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: StagingLocation.base().path)) ?? []
        #expect(!names.contains { $0.hasPrefix(prefix) })
    }
}
