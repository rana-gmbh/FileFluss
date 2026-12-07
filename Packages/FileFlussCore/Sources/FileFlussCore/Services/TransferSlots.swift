import Foundation

/// How many files a transfer between a cloud account and this Mac moves at
/// once.
///
/// One at a time, a folder of thousands of small files took thousands of
/// round trips end to end, each spent mostly waiting for the server. A few
/// side by side hide most of that wait without hammering the service.
public enum TransferConcurrency {
    /// Files (and the listings and folder creations between them) in flight
    /// at once. The Windows port uses the same number.
    public static let filesAtOnce = 4

    /// From this size on a file has the transfer to itself. A big file keeps
    /// a connection busy on its own, and several at once only multiply the
    /// memory some providers hold per upload.
    public static let largeFileBytes: Int64 = 64 * 1024 * 1024

    /// How many of `limit` slots a file of `size` bytes takes: one, or all of
    /// them for a large file.
    public static func weight(forSize size: Int64, limit: Int = filesAtOnce) -> Int {
        size >= largeFileBytes ? max(1, limit) : 1
    }
}

/// A counting semaphore for the network work of one transfer: at most
/// `limit` slots are held at once, and waiters are served first come, first
/// served, so a large file that needs every slot is not overtaken forever by
/// small ones.
///
/// Waiting is cancellable: a cancelled task stops waiting and throws
/// `CancellationError`, and never holds a slot.
public actor TransferSlots {
    public nonisolated let limit: Int
    private var available: Int
    private var waiters: [Waiter] = []
    private var nextID: UInt64 = 0

    /// The most slots ever held at once, for checking the limit holds.
    public private(set) var peakInUse = 0

    private struct Waiter {
        let id: UInt64
        let weight: Int
        let continuation: CheckedContinuation<Void, any Error>
    }

    public init(limit: Int = TransferConcurrency.filesAtOnce) {
        self.limit = max(1, limit)
        self.available = self.limit
    }

    /// Waits for `weight` slots (at most `limit`) and takes them.
    public func acquire(_ weight: Int = 1) async throws {
        let weight = clamp(weight)
        try Task.checkCancellation()
        if waiters.isEmpty, available >= weight {
            take(weight)
            return
        }
        let id = nextID
        nextID += 1
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                // Runs on this actor, so a cancel that came in before now is
                // seen here, and one that comes later finds the waiter.
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    waiters.append(Waiter(id: id, weight: weight, continuation: continuation))
                }
            }
        } onCancel: {
            Task { await self.stopWaiting(id) }
        }
    }

    /// Gives back slots taken with `acquire`.
    public func release(_ weight: Int = 1) {
        available = min(limit, available + clamp(weight))
        wakeWaiters()
    }

    private func clamp(_ weight: Int) -> Int { min(max(1, weight), limit) }

    private func take(_ weight: Int) {
        available -= weight
        peakInUse = max(peakInUse, limit - available)
    }

    private func wakeWaiters() {
        while let first = waiters.first, available >= first.weight {
            waiters.removeFirst()
            take(first.weight)
            first.continuation.resume()
        }
    }

    private func stopWaiting(_ id: UInt64) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = waiters.remove(at: index)
        waiter.continuation.resume(throwing: CancellationError())
        // A large file that gave up may have been holding back smaller ones.
        wakeWaiters()
    }
}

/// Runs `body` while holding `weight` of `slots`, in the caller's isolation.
///
/// A free function rather than a method of `TransferSlots`: an actor's
/// instance method can't take an `isolated` parameter of another actor, and
/// `body` has to run where the caller is (the main actor, for the panels).
public func withTransferSlot<T>(
    _ slots: TransferSlots,
    weight: Int = 1,
    isolation: isolated (any Actor)? = #isolation,
    _ body: () async throws -> T
) async throws -> T {
    try await slots.acquire(weight)
    do {
        let result = try await body()
        await slots.release(weight)
        return result
    } catch {
        await slots.release(weight)
        throw error
    }
}
