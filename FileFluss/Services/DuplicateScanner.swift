import Foundation
import CryptoKit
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
            await hashLocalCandidates(entries, counters: counters)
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

    /// How much of a file the prefilter reads: its first 64 KB.
    static let prefixBytes = 64 * 1024
    /// Files hashed at once: enough to keep an SSD and the hashing busy, few
    /// enough not to thrash a spinning disk.
    private static let parallelFullHashes = 2
    /// Prefix reads at once; each is a single small read.
    private static let parallelPrefixReads = 8

    /// Hashes the local files that share their size with another file.
    ///
    /// Where every file of a size is a readable local one larger than
    /// `prefixBytes`, their beginnings are compared first: a file whose
    /// beginning matches no other's can't be a copy of any of them, so it
    /// isn't read in full. Hashed, it would have differed from every other
    /// member and joined no group — so it is left out of the result instead,
    /// and the groups come out exactly as they did when every file was
    /// hashed. A size with a cloud copy or a placeholder among it, or a
    /// beginning that can't be read, hashes everything as before; so does a
    /// size where another member's full hash then fails, since that member
    /// could still join the left-out file by name.
    static func hashLocalCandidates(_ entries: [DuplicateEntry], counters: DuplicateScanCounters) async -> [DuplicateEntry] {
        var result = entries
        let buckets = Dictionary(grouping: result.indices, by: { result[$0].size })
        var work: [(index: Int, algorithms: Set<ContentHash.Algorithm>)] = []
        var prefiltered: [(indices: [Int], algorithms: Set<ContentHash.Algorithm>)] = []
        for (size, indices) in buckets where indices.count > 1 {
            let bucket = indices.map { result[$0] }
            let algorithms = DuplicateDetector.algorithmsToCompute(forBucket: bucket)
            let readable = indices.filter { result[$0].isLocal && result[$0].isReadableLocally }
            if size > Int64(prefixBytes), readable.count == indices.count {
                prefiltered.append((indices, algorithms))
            } else {
                work.append(contentsOf: readable.map { ($0, algorithms) })
            }
        }
        let count = work.count + prefiltered.reduce(0) { $0 + $1.indices.count }
        let totalBytes = work.reduce(Int64(0)) { $0 + result[$1.index].size }
            + prefiltered.reduce(Int64(0)) { sum, bucket in bucket.indices.reduce(sum) { $0 + result[$1].size } }
        counters.update {
            $0.phase = .hashing
            $0.done = 0
            $0.total = count
            $0.bytesDone = 0
            $0.bytesTotal = totalBytes
        }

        let paths = result.map(\.path)

        // 1. Beginnings, for the sizes where they can settle it.
        var excluded: [Int: [Int]] = [:]   // prefiltered bucket → left-out members
        if !prefiltered.isEmpty {
            let prefixes = await forEachConcurrently(
                prefiltered.flatMap(\.indices),
                degree: parallelPrefixReads,
                counters: counters
            ) { index in
                prefixDigest(ofFileAt: paths[index])
            }.compactMapValues { $0 }
            if counters.isStopped { return result }

            for (b, bucket) in prefiltered.enumerated() {
                if bucket.indices.contains(where: { prefixes[$0] == nil }) {
                    // One unreadable beginning would compare as "unknown"
                    // with the rest, which only a full hash of the others
                    // can settle: hash them all, as before.
                    work.append(contentsOf: bucket.indices.map { ($0, bucket.algorithms) })
                    continue
                }
                let byPrefix = Dictionary(grouping: bucket.indices, by: { prefixes[$0]! })
                for index in bucket.indices {
                    if byPrefix[prefixes[index]!]!.count > 1 {
                        work.append((index, bucket.algorithms))
                    } else {
                        excluded[b, default: []].append(index)
                        let size = result[index].size
                        counters.update {
                            $0.done += 1
                            $0.bytesDone += size
                        }
                    }
                }
            }
        }

        // 2. Whole files.
        for (index, hashes) in await fullHashes(work, paths: paths, counters: counters) {
            result[index].hashes = hashes
        }

        // 3. A left-out file differs from every member that was hashed, but
        // would be "unknown" next to one whose hash failed — and could join
        // it by name. Hash it after all, so the groups stay the same.
        if !counters.isStopped {
            var again: [(index: Int, algorithms: Set<ContentHash.Algorithm>)] = []
            for (b, left) in excluded {
                let bucket = prefiltered[b]
                let failed = bucket.indices.contains { !left.contains($0) && result[$0].hashes.isEmpty }
                guard failed else { continue }
                again.append(contentsOf: left.map { ($0, bucket.algorithms) })
                excluded[b] = nil
            }
            if !again.isEmpty {
                let extraBytes = again.reduce(Int64(0)) { $0 + result[$1.index].size }
                let extra = again.count
                counters.update {
                    $0.total += extra
                    $0.bytesTotal += extraBytes
                }
                for (index, hashes) in await fullHashes(again, paths: paths, counters: counters) {
                    result[index].hashes = hashes
                }
            }
        }

        let leftOut = Set(excluded.values.joined())
        guard !leftOut.isEmpty else { return result }
        return result.indices.filter { !leftOut.contains($0) }.map { result[$0] }
    }

    /// Hashes `work` in full, `parallelFullHashes` files at a time. Files
    /// that can't be read, or weren't reached before a stop, are left out.
    private static func fullHashes(
        _ work: [(index: Int, algorithms: Set<ContentHash.Algorithm>)],
        paths: [String],
        counters: DuplicateScanCounters
    ) async -> [Int: [ContentHash]] {
        var algorithmsOf: [Int: Set<ContentHash.Algorithm>] = [:]
        for item in work { algorithmsOf[item.index] = item.algorithms }
        let algorithms = algorithmsOf
        let hashed = await forEachConcurrently(
            work.map(\.index),
            degree: parallelFullHashes,
            counters: counters
        ) { index -> [ContentHash]? in
            let path = paths[index]
            counters.update { $0.current = path }
            defer { counters.update { $0.done += 1 } }
            do {
                return try MultiHasher.hashes(
                    ofFileAt: URL(fileURLWithPath: path),
                    algorithms: algorithms[index] ?? [.sha256],
                    onBytes: { bytes in counters.update { $0.bytesDone += Int64(bytes) } },
                    shouldStop: { counters.isStopped }
                )
            } catch {
                duplicateScanLog.info("[Duplicates] Couldn't read \(path, privacy: .public): \(error.localizedDescription, privacy: .public)")
                return nil
            }
        }
        return hashed.compactMapValues { $0 }
    }

    /// SHA-256 of a file's first `prefixBytes`; nil when it can't be read.
    static func prefixDigest(ofFileAt path: String) -> Data? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        var buffer = Data()
        do {
            while buffer.count < prefixBytes {
                guard let chunk = try handle.read(upToCount: prefixBytes - buffer.count), !chunk.isEmpty else { break }
                buffer.append(chunk)
            }
        } catch {
            return nil
        }
        return Data(SHA256.hash(data: buffer))
    }

    /// Runs `body` for each of `indices`, at most `degree` at a time, and
    /// collects what it returns by index. Once the scan is stopped, indices
    /// not yet started are skipped.
    private static func forEachConcurrently<T: Sendable>(
        _ indices: [Int],
        degree: Int,
        counters: DuplicateScanCounters,
        _ body: @escaping @Sendable (Int) -> T
    ) async -> [Int: T] {
        await withTaskGroup(of: (Int, T).self) { group in
            var next = 0
            func startNext() {
                guard next < indices.count, !counters.isStopped else { return }
                let index = indices[next]
                next += 1
                group.addTask { (index, body(index)) }
            }
            for _ in 0..<degree { startNext() }
            var out: [Int: T] = [:]
            for await (index, value) in group {
                out[index] = value
                startNext()
            }
            return out
        }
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
