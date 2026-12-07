import Foundation

/// Downloads files ahead of the uploads that consume them, for a transfer
/// that passes through this Mac on its way from one cloud account to another.
///
/// The transfer used to download everything first and only then upload, so
/// the second account saw nothing until the last byte had come down, and the
/// staging folder had to hold the whole selection at once. Here the files
/// are fetched in the order the uploads will want them, a few at a time, and
/// each is handed to its upload the moment it has landed — while the next
/// ones are still coming down.
///
/// Two limits keep it from running away:
/// - `concurrentDownloads`: how many downloads are in flight at once.
/// - `filesAhead` / `bytesAhead`: how much may sit in the staging folder,
///   downloaded or downloading, before its upload has finished with it. That
///   is what bounds the disk space a transfer uses. A file bigger than
///   `bytesAhead` is still fetched, alone, once everything before it is done.
///
/// The consumer asks for files in ascending order with `take(_:)` and gives
/// each back with `release(_:)`, which deletes it. Asking for a file gives up
/// every earlier one it never asked for (an item whose folder failed half
/// way): their downloads stop and their copies go. `shutDown()` ends it all,
/// waits for downloads still running to stop, and leaves nothing behind.
public actor DownloadPrefetcher {

    public struct Limits: Sendable, Equatable {
        public var concurrentDownloads: Int
        public var filesAhead: Int
        public var bytesAhead: Int64

        public init(concurrentDownloads: Int, filesAhead: Int, bytesAhead: Int64) {
            self.concurrentDownloads = max(1, concurrentDownloads)
            self.filesAhead = max(1, filesAhead)
            self.bytesAhead = max(0, bytesAhead)
        }

        /// Three downloads at a time and up to eight files or 1 GB staged:
        /// enough to keep both connections busy without filling a disk.
        public static let standard = Limits(concurrentDownloads: 3, filesAhead: 8, bytesAhead: 1 << 30)
    }

    /// Fetches file `index` into `folder`, a fresh folder of its own, and
    /// returns where it landed (a Google document gains an extension).
    public typealias Fetch = @Sendable (_ index: Int, _ folder: URL) async throws -> URL

    private enum Slot {
        case waiting
        case downloading
        case ready(URL)
        case failed(any Error)
        case taken
        case done
    }

    private let sizes: [Int64]
    private let limits: Limits
    private let stagingDirectory: URL
    private let fetch: Fetch
    private let onAllDownloaded: (@Sendable () -> Void)?

    private var slots: [Slot]
    private var folders: [Int: URL] = [:]
    private var tasks: [Int: Task<Void, Never>] = [:]
    private var waiters: [Int: CheckedContinuation<URL, any Error>] = [:]
    /// Lowest index not yet considered for a download.
    private var next = 0
    private var inFlight = 0
    /// Every slot below this has been given up already.
    private var discardedBelow = 0
    /// Files started and not yet released or given up: what is on disk, or
    /// about to be.
    private var held: Set<Int> = []
    private var heldBytes: Int64 = 0
    private var isShutDown = false
    private var reportedAllDownloaded = false

    /// The most files ever held at once, for checking the limits hold.
    public private(set) var peakHeldFiles = 0
    /// The most downloads ever in flight at once.
    public private(set) var peakConcurrentDownloads = 0

    /// `sizes` are the files' expected sizes, in the order they'll be taken.
    public init(
        sizes: [Int64],
        stagingDirectory: URL,
        limits: Limits = .standard,
        onAllDownloaded: (@Sendable () -> Void)? = nil,
        fetch: @escaping Fetch
    ) {
        self.sizes = sizes.map { max(0, $0) }
        self.stagingDirectory = stagingDirectory
        self.limits = limits
        self.fetch = fetch
        self.onAllDownloaded = onAllDownloaded
        self.slots = Array(repeating: .waiting, count: sizes.count)
    }

    public var count: Int { slots.count }

    /// Starts the first downloads. Calling it again does nothing.
    public func start() {
        pump()
    }

    /// The staged copy of file `index`, once it has downloaded. Throws the
    /// download's own error if it failed, and `CancellationError` once the
    /// prefetcher has been shut down or the caller's task is cancelled.
    public func take(_ index: Int) async throws -> URL {
        guard !isShutDown else { throw CancellationError() }
        guard slots.indices.contains(index) else { throw CloudProviderError.notFound("#\(index)") }
        discard(below: index)

        switch slots[index] {
        case .ready(let url):
            slots[index] = .taken
            return url
        case .failed(let error):
            slots[index] = .done
            pump()
            throw error
        case .taken, .done:
            throw CloudProviderError.notFound("#\(index)")
        case .waiting, .downloading:
            pump()
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    if Task.isCancelled || isShutDown {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    waiters[index] = continuation
                }
            } onCancel: {
                Task { await self.cancelWaiter(index) }
            }
        }
    }

    /// The consumer is done with file `index`: its staged copy goes, and
    /// the room it took is free for the next download.
    public func release(_ index: Int) {
        guard slots.indices.contains(index) else { return }
        if case .taken = slots[index] {
            slots[index] = .done
            letGo(index)
        }
        pump()
    }

    /// Gives up every file below `index` that hasn't been taken: downloads
    /// in flight are cancelled, staged copies deleted, and the rest never
    /// started.
    public func discard(below index: Int) {
        let end = min(index, slots.count)
        // From where the last call stopped: starting at 0 every time made a
        // transfer of many files quadratic. No slot below goes back to waiting.
        guard end > 0 else { return }
        let start = min(discardedBelow, end)
        discardedBelow = max(discardedBelow, end)
        for i in start..<end {
            switch slots[i] {
            case .done, .taken:
                continue
            case .waiting:
                slots[i] = .done
            case .downloading:
                slots[i] = .done
                tasks[i]?.cancel()
                // The folder goes when the download reports back.
                unhold(i)
            case .ready, .failed:
                slots[i] = .done
                letGo(i)
            }
        }
        pump()
    }

    /// Stops everything: downloads are cancelled and waited for, anyone
    /// waiting is told, and every staged copy is deleted.
    public func shutDown() async {
        isShutDown = true
        for (_, waiter) in waiters { waiter.resume(throwing: CancellationError()) }
        waiters.removeAll()
        let running = Array(tasks.values)
        for task in running { task.cancel() }
        // Each reports back through `finished` before its value is ready,
        // so once these return no download can still write anything.
        for task in running { await task.value }
        tasks.removeAll()
        for i in slots.indices where !isDone(i) {
            slots[i] = .done
        }
        for (_, folder) in folders { try? FileManager.default.removeItem(at: folder) }
        folders.removeAll()
        held.removeAll()
        heldBytes = 0
    }

    // MARK: - Private

    private func isDone(_ i: Int) -> Bool {
        if case .done = slots[i] { return true }
        return false
    }

    private func pump() {
        guard !isShutDown else { return }
        while next < slots.count, inFlight < limits.concurrentDownloads {
            guard case .waiting = slots[next] else {
                next += 1
                continue
            }
            let size = sizes[next]
            let fits = held.isEmpty
                || (held.count < limits.filesAhead && heldBytes + size <= limits.bytesAhead)
            guard fits else { break }
            begin(next)
            next += 1
        }
        reportIfAllDownloaded()
    }

    private func begin(_ index: Int) {
        let folder = stagingDirectory.appendingPathComponent("\(index)-\(UUID().uuidString)", isDirectory: true)
        folders[index] = folder
        slots[index] = .downloading
        held.insert(index)
        heldBytes += sizes[index]
        inFlight += 1
        peakHeldFiles = max(peakHeldFiles, held.count)
        peakConcurrentDownloads = max(peakConcurrentDownloads, inFlight)
        let fetch = self.fetch
        tasks[index] = Task {
            let result: Result<URL, any Error>
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try Task.checkCancellation()
                result = .success(try await fetch(index, folder))
            } catch {
                result = .failure(error)
            }
            await self.finished(index, result)
        }
    }

    private func finished(_ index: Int, _ result: Result<URL, any Error>) {
        tasks[index] = nil
        inFlight -= 1
        guard case .downloading = slots[index], !isShutDown else {
            // Given up while it ran: nothing wants what it fetched.
            removeFolder(index)
            pump()
            return
        }
        switch result {
        case .success(let url):
            if let waiter = waiters.removeValue(forKey: index) {
                slots[index] = .taken
                waiter.resume(returning: url)
            } else {
                slots[index] = .ready(url)
            }
        case .failure(let error):
            // A failed download holds no room: its folder goes now.
            letGo(index)
            if let waiter = waiters.removeValue(forKey: index) {
                slots[index] = .done
                waiter.resume(throwing: error)
            } else {
                slots[index] = .failed(error)
            }
        }
        pump()
    }

    private func cancelWaiter(_ index: Int) {
        waiters.removeValue(forKey: index)?.resume(throwing: CancellationError())
    }

    /// Frees the room a file took and deletes its folder.
    private func letGo(_ index: Int) {
        unhold(index)
        removeFolder(index)
    }

    private func unhold(_ index: Int) {
        if held.remove(index) != nil {
            heldBytes -= sizes[index]
        }
    }

    private func removeFolder(_ index: Int) {
        if let folder = folders.removeValue(forKey: index) {
            try? FileManager.default.removeItem(at: folder)
        }
    }

    private func reportIfAllDownloaded() {
        guard !reportedAllDownloaded, next >= slots.count, inFlight == 0 else { return }
        reportedAllDownloaded = true
        onAllDownloaded?()
    }
}
