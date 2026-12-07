import Foundation
import FileFlussCore
import os

private let duplicateScanLog = Logger(subsystem: "com.rana.FileFluss", category: "duplicateScan")

/// One place a duplicate scan looks: a cloud account (or a folder in one), or
/// a local folder.
enum DuplicateScanSource: Hashable, Identifiable, Sendable {
    case cloud(accountId: UUID, providerType: CloudProviderType, rootPath: String, displayName: String)
    case local(url: URL)

    var id: String {
        switch self {
        case .cloud(let accountId, _, let rootPath, _): return "cloud:\(accountId.uuidString):\(rootPath)"
        case .local(let url): return "local:\(url.path)"
        }
    }

    var title: String {
        switch self {
        case .cloud(_, _, let rootPath, let displayName):
            return rootPath == "/" ? displayName : "\(displayName) — \(rootPath)"
        case .local(let url):
            return url.path
        }
    }
}

enum DuplicateScanPhase: Sendable, Equatable {
    case listing
    case hashing
    case downloading
}

/// Counters the scan's workers bump from any thread; the window reads a
/// snapshot a few times a second instead of being told about every file.
final class DuplicateScanCounters: Sendable {
    struct Snapshot: Sendable {
        var phase: DuplicateScanPhase = .listing
        var filesSeen = 0
        var current = ""
        var done = 0
        var total = 0
        var bytesDone: Int64 = 0
        var bytesTotal: Int64 = 0
        var stopped = false
    }

    private let state = OSAllocatedUnfairLock(initialState: Snapshot())

    var snapshot: Snapshot { state.withLock { $0 } }
    var isStopped: Bool { state.withLock { $0.stopped } }

    func stop() { state.withLock { $0.stopped = true } }
    func update(_ change: @Sendable (inout Snapshot) -> Void) { state.withLock { change(&$0) } }
}

/// Finds files that are copies of each other across cloud accounts and local
/// folders.
///
/// 1. Every source is walked at once, folder by folder, collecting each
///    file's size and whatever content hash its service reports.
/// 2. Only files that share a size can be copies. Local files among them are
///    read and hashed — with SHA-256, and with whatever algorithm the cloud
///    copies of that size report that FileFluss can compute too (Google
///    Drive's MD5, Box's SHA-1, Dropbox's content hash).
/// 3. Matching hashes make a group identical. Copies nothing can compare —
///    different services, or no hash at all — count as likely duplicates
///    when they share their name too.
/// 4. On request, the cloud copies in likely groups are downloaded and
///    hashed, which turns them into identical groups or splits them.
@Observable @MainActor
final class DuplicateScanner {
    private(set) var isScanning = false
    private(set) var progress = DuplicateScanCounters.Snapshot()
    private(set) var groups: [DuplicateGroup] = [] { didSet { groupsVersion &+= 1 } }
    /// Changes whenever `groups` does, so what is derived from them can be
    /// kept until they change without comparing the whole list.
    private(set) var groupsVersion = 0
    private(set) var hasResult = false
    private(set) var wasCancelled = false
    /// Sources whose top folder couldn't be read at all.
    private(set) var failedSources: [String] = []
    private(set) var errorMessage: String?

    private var task: Task<Void, Never>?
    private var counters: DuplicateScanCounters?
    /// A cancelled scan can still be finishing when the next one starts;
    /// only the latest may touch the results.
    private var generation = 0

    func cancel() {
        counters?.stop()
        task?.cancel()
    }

    func scan(_ sources: [DuplicateScanSource], verifyByDownloading: Bool) {
        cancel()
        generation += 1
        let myGeneration = generation
        let counters = DuplicateScanCounters()
        self.counters = counters
        isScanning = true
        hasResult = false
        wasCancelled = false
        failedSources = []
        errorMessage = nil
        groups = []
        progress = counters.snapshot

        // Providers are looked up here, on the main actor, so the workers
        // only get what they need.
        task = Task {
            var jobs: [DuplicateScanJob] = []
            var failed: [String] = []
            for source in sources {
                switch source {
                case .local(let url):
                    jobs.append(.local(url: url, name: L10n.text("This Mac")))
                case .cloud(let accountId, let providerType, let rootPath, let displayName):
                    if let provider = await SyncEngine.shared.provider(for: accountId) {
                        jobs.append(.cloud(
                            provider: provider,
                            accountId: accountId,
                            providerType: providerType,
                            rootPath: rootPath,
                            name: displayName
                        ))
                    } else {
                        failed.append(displayName)
                    }
                }
            }

            let ticker = Task {
                while !Task.isCancelled, self.generation == myGeneration {
                    self.progress = counters.snapshot
                    try? await Task.sleep(for: .milliseconds(250))
                }
            }

            let outcome = await DuplicateScanWork.run(jobs: jobs, verifyByDownloading: verifyByDownloading, counters: counters)

            ticker.cancel()
            guard self.generation == myGeneration else { return }
            self.progress = counters.snapshot
            self.groups = outcome.groups
            self.failedSources = failed + outcome.failedSources
            self.wasCancelled = counters.isStopped || Task.isCancelled
            if !sources.isEmpty, self.failedSources.count >= sources.count {
                self.errorMessage = L10n.text("None of the chosen places could be read.")
            }
            self.hasResult = true
            self.isScanning = false
        }
    }

    /// Takes a deleted copy out of the results; a group left with one file
    /// is no longer a group.
    func remove(_ entry: DuplicateEntry) {
        groups = groups.compactMap { group in
            guard group.members.contains(where: { $0.id == entry.id }) else { return group }
            var group = group
            group.members.removeAll { $0.id == entry.id }
            return group.members.count > 1 ? group : nil
        }
    }

    // MARK: - Deleting a copy

    /// Deletes one copy: a local file goes to the Trash, a cloud file is
    /// deleted on its service. Refuses when the file has changed since the
    /// scan — it may no longer be the copy the user looked at.
    static func delete(_ entry: DuplicateEntry) async throws {
        switch entry.location {
        case .local:
            let url = URL(fileURLWithPath: entry.path)
            let values = try? url.resourceValues(forKeys: [.fileSizeKey])
            guard let size = values?.fileSize, Int64(size) == entry.size else {
                throw CloudProviderError.commandFailed(L10n.format("“%@” has changed since the scan, so it wasn't deleted. Scan again to compare it.", entry.name))
            }
            try await FileSystemService.shared.trashItem(at: url)
        case .cloud(let accountId, _):
            guard let provider = await SyncEngine.shared.provider(for: accountId) else {
                throw CloudProviderError.commandFailed(L10n.text("This account isn't connected."))
            }
            let current = try await provider.getFileMetadata(at: entry.path)
            let currentHashes = ContentHash.parse(current.checksum, provider: provider.providerType)
            let hashChanged = currentHashes.contains { now in
                entry.hashes.contains { $0.algorithm == now.algorithm && $0.value != now.value }
            }
            guard !current.isDirectory, current.size == entry.size, !hashChanged else {
                throw CloudProviderError.commandFailed(L10n.format("“%@” has changed since the scan, so it wasn't deleted. Scan again to compare it.", entry.name))
            }
            try await provider.deleteItem(at: entry.path)
            SupportLogger.shared.log("duplicates: deleteItem \(entry.path)", category: "cloud[\(accountId.uuidString.prefix(8))]")
            await TagStore.shared.removeSubtree(account: accountId, path: entry.path)
        }
    }
}

/// What one worker walks.
enum DuplicateScanJob: Sendable {
    case local(url: URL, name: String)
    case cloud(provider: any CloudProvider, accountId: UUID, providerType: CloudProviderType, rootPath: String, name: String)
}

/// The scan itself, off the main actor.
enum DuplicateScanWork {
    struct Outcome: Sendable {
        var groups: [DuplicateGroup]
        var failedSources: [String]
    }

    /// Accounts are listed a folder at a time; more than a few at once only
    /// queues requests behind each other.
    private static let parallelSources = 4

    static func run(jobs: [DuplicateScanJob], verifyByDownloading: Bool, counters: DuplicateScanCounters) async -> Outcome {
        // 1. Walk.
        var entries: [DuplicateEntry] = []
        var failed: [String] = []
        await withTaskGroup(of: (entries: [DuplicateEntry], failed: String?).self) { group in
            var next = 0
            func startNext() {
                guard next < jobs.count else { return }
                let job = jobs[next]
                next += 1
                group.addTask {
                    switch job {
                    case .local(let url, let name):
                        return await Task.detached(priority: .utility) {
                            walkLocal(url, name: name, counters: counters)
                        }.value
                    case .cloud(let provider, let accountId, let providerType, let rootPath, let name):
                        return await walkCloud(provider, accountId: accountId, providerType: providerType, rootPath: rootPath, name: name, counters: counters)
                    }
                }
            }
            for _ in 0..<parallelSources { startNext() }
            for await result in group {
                entries.append(contentsOf: result.entries)
                if let name = result.failed { failed.append(name) }
                startNext()
            }
        }

        // 2. Hash local candidates, 3. group.
        let hashed = await Task.detached(priority: .utility) {
            hashLocalCandidates(entries, counters: counters)
        }.value
        var groups = DuplicateDetector.groups(from: hashed)

        // 4. Download to settle the likely ones.
        if verifyByDownloading, !counters.isStopped {
            let refined = await verifyLikelyGroups(groups, entries: hashed, jobs: jobs, counters: counters)
            groups = DuplicateDetector.groups(from: refined)
        }
        return Outcome(groups: groups, failedSources: failed)
    }

    // MARK: Walking

    static func walkCloud(
        _ provider: any CloudProvider,
        accountId: UUID,
        providerType: CloudProviderType,
        rootPath: String,
        name: String,
        counters: DuplicateScanCounters
    ) async -> (entries: [DuplicateEntry], failed: String?) {
        var entries: [DuplicateEntry] = []
        var pending = [rootPath]
        var nextIndex = 0
        while nextIndex < pending.count {
            if counters.isStopped || Task.isCancelled { break }
            let path = pending[nextIndex]
            nextIndex += 1
            let items: [CloudFileItem]
            do {
                items = try await provider.listDirectory(at: path)
            } catch {
                // An unreadable subfolder must not end the scan; an
                // unreadable account root is worth telling the user about.
                duplicateScanLog.info("[Duplicates] Skipped \(path, privacy: .public): \(error.localizedDescription, privacy: .public)")
                if nextIndex == 1 { return ([], name) }
                continue
            }
            // Feed the offline index on the way, as Storage Analysis does.
            await SearchIndex.shared.upsertItemsLogging(items, accountId: accountId, context: "duplicate scan")

            var files = 0
            for item in items {
                if item.isDirectory {
                    pending.append(item.path)
                    continue
                }
                guard item.role == .normal, item.size > 0 else { continue }
                files += 1
                entries.append(DuplicateEntry(
                    location: .cloud(accountId: accountId, providerType: providerType),
                    locationName: name,
                    path: item.path,
                    name: item.name,
                    size: item.size,
                    modificationDate: item.modificationDate == .distantPast ? nil : item.modificationDate,
                    hashes: ContentHash.parse(item.checksum, provider: providerType),
                    isReadableLocally: false
                ))
            }
            let seen = files
            counters.update {
                $0.filesSeen += seen
                $0.current = "\(name) — \(path)"
            }
        }
        return (entries, nil)
    }

    static func walkLocal(_ root: URL, name: String, counters: DuplicateScanCounters) -> (entries: [DuplicateEntry], failed: String?) {
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory), isDirectory.boolValue,
              let enumerator = FileManager.default.enumerator(
                at: root,
                includingPropertiesForKeys: keys,
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
              ) else {
            return ([], root.path)
        }
        var entries: [DuplicateEntry] = []
        var sinceUpdate = 0
        while let next = enumerator.nextObject() {
            if counters.isStopped { break }
            guard let url = next as? URL,
                  let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true,
                  let size = values.fileSize, size > 0 else { continue }
            entries.append(DuplicateEntry(
                location: .local,
                locationName: name,
                path: url.path,
                name: url.lastPathComponent,
                size: Int64(size),
                modificationDate: values.contentModificationDate,
                hashes: [],
                isReadableLocally: !isDataless(url)
            ))
            sinceUpdate += 1
            if sinceUpdate >= 200 {
                let seen = sinceUpdate
                let path = url.deletingLastPathComponent().path
                counters.update {
                    $0.filesSeen += seen
                    $0.current = path
                }
                sinceUpdate = 0
            }
        }
        let seen = sinceUpdate
        counters.update { $0.filesSeen += seen }
        return (entries, nil)
    }

    /// An iCloud Drive or File Provider placeholder: the name is here, the
    /// bytes aren't, and reading them would download the file.
    static func isDataless(_ url: URL) -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return false }
        let SF_DATALESS: UInt32 = 0x40000000
        return info.st_flags & SF_DATALESS != 0
    }

    // MARK: Hashing

    /// Hashes the local files that share their size with another file.
    static func hashLocalCandidates(_ entries: [DuplicateEntry], counters: DuplicateScanCounters) -> [DuplicateEntry] {
        var result = entries
        let buckets = Dictionary(grouping: result.indices, by: { result[$0].size })
        var work: [(index: Int, algorithms: Set<ContentHash.Algorithm>)] = []
        for (_, indices) in buckets where indices.count > 1 {
            let bucket = indices.map { result[$0] }
            let algorithms = DuplicateDetector.algorithmsToCompute(forBucket: bucket)
            for i in indices where result[i].isLocal && result[i].isReadableLocally {
                work.append((i, algorithms))
            }
        }
        let totalBytes = work.reduce(Int64(0)) { $0 + result[$1.index].size }
        let count = work.count
        counters.update {
            $0.phase = .hashing
            $0.done = 0
            $0.total = count
            $0.bytesDone = 0
            $0.bytesTotal = totalBytes
        }

        for item in work {
            if counters.isStopped { break }
            let entry = result[item.index]
            counters.update { $0.current = entry.path }
            do {
                if let hashes = try MultiHasher.hashes(
                    ofFileAt: URL(fileURLWithPath: entry.path),
                    algorithms: item.algorithms,
                    onBytes: { bytes in counters.update { $0.bytesDone += Int64(bytes) } },
                    shouldStop: { counters.isStopped }
                ) {
                    result[item.index].hashes = hashes
                }
            } catch {
                duplicateScanLog.info("[Duplicates] Couldn't read \(entry.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
            counters.update { $0.done += 1 }
        }
        return result
    }

    /// Downloads the cloud copies in likely groups that nothing else can
    /// compare, hashes them, and deletes the download again.
    static func verifyLikelyGroups(
        _ groups: [DuplicateGroup],
        entries: [DuplicateEntry],
        jobs: [DuplicateScanJob],
        counters: DuplicateScanCounters
    ) async -> [DuplicateEntry] {
        var providers: [UUID: any CloudProvider] = [:]
        for job in jobs {
            if case .cloud(let provider, let accountId, _, _, _) = job { providers[accountId] = provider }
        }

        var work: [(entry: DuplicateEntry, algorithms: Set<ContentHash.Algorithm>)] = []
        for group in groups where group.confidence == .likely {
            let algorithms = DuplicateDetector.algorithmsToCompute(forBucket: group.members)
            for entry in DuplicateDetector.downloadsNeeded(in: group) {
                work.append((entry, algorithms))
            }
        }
        guard !work.isEmpty else { return entries }
        let totalBytes = work.reduce(Int64(0)) { $0 + $1.entry.size }
        let count = work.count
        counters.update {
            $0.phase = .downloading
            $0.done = 0
            $0.total = count
            $0.bytesDone = 0
            $0.bytesTotal = totalBytes
        }

        var updated: [String: [ContentHash]] = [:]
        let folder = StagingLocation.stagingDirectory(prefix: "duplicates")
        defer { try? FileManager.default.removeItem(at: folder) }

        for item in work {
            if counters.isStopped || Task.isCancelled { break }
            guard case .cloud(let accountId, _) = item.entry.location, let provider = providers[accountId] else { continue }
            let entry = item.entry
            counters.update { $0.current = "\(entry.locationName) — \(entry.path)" }
            let local = folder.appendingPathComponent(UUID().uuidString)
            do {
                try await provider.downloadFile(remotePath: entry.path, to: local, onBytes: { delta in
                    counters.update { $0.bytesDone += delta }
                })
                let algorithms = item.algorithms
                let hashes = try await Task.detached(priority: .utility) {
                    try MultiHasher.hashes(ofFileAt: local, algorithms: algorithms, shouldStop: { counters.isStopped })
                }.value
                if let hashes {
                    // Keep the service's own hash beside the computed ones.
                    updated[entry.id] = entry.hashes.filter { own in !hashes.contains { $0.algorithm == own.algorithm } } + hashes
                }
            } catch {
                duplicateScanLog.info("[Duplicates] Couldn't download \(entry.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
            try? FileManager.default.removeItem(at: local)
            counters.update { $0.done += 1 }
        }

        return entries.map { entry in
            guard let hashes = updated[entry.id] else { return entry }
            var entry = entry
            entry.hashes = hashes
            return entry
        }
    }
}
