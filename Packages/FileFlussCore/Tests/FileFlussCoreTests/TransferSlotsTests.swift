import Testing
import Foundation
import os
@testable import FileFlussCore

@Suite("Transfer slots bound the files in flight")
struct TransferSlotsTests {

    private final class InFlight: Sendable {
        private let state = OSAllocatedUnfairLock(initialState: (now: 0, peak: 0))
        var peak: Int { state.withLock { $0.peak } }
        func enter() { state.withLock { $0.now += 1; $0.peak = max($0.peak, $0.now) } }
        func leave() { state.withLock { $0.now -= 1 } }
    }

    @Test("Never more than the limit at once, and all of them run")
    func boundedConcurrency() async throws {
        let slots = TransferSlots(limit: 4)
        let inFlight = InFlight()
        let done = OSAllocatedUnfairLock(initialState: 0)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<40 {
                group.addTask {
                    try await withTransferSlot(slots) {
                        inFlight.enter()
                        try await Task.sleep(for: .milliseconds(5))
                        inFlight.leave()
                        done.withLock { $0 += 1 }
                    }
                }
            }
            try await group.waitForAll()
        }
        #expect(done.withLock { $0 } == 40)
        #expect(inFlight.peak == 4)
        #expect(await slots.peakInUse == 4)
    }

    @Test("A large file runs alone")
    func largeFileTakesEverySlot() async throws {
        let slots = TransferSlots(limit: 4)
        let inFlight = InFlight()
        let big = TransferConcurrency.weight(forSize: TransferConcurrency.largeFileBytes, limit: 4)
        #expect(big == 4)
        #expect(TransferConcurrency.weight(forSize: 1_000, limit: 4) == 1)
        let bigRunning = OSAllocatedUnfairLock(initialState: false)
        let overlapped = OSAllocatedUnfairLock(initialState: false)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<12 {
                let weight = index % 4 == 0 ? big : 1
                group.addTask {
                    try await withTransferSlot(slots, weight: weight) {
                        inFlight.enter()
                        if weight == big { bigRunning.withLock { $0 = true } } else if bigRunning.withLock({ $0 }) { overlapped.withLock { $0 = true } }
                        try await Task.sleep(for: .milliseconds(5))
                        if weight == big { bigRunning.withLock { $0 = false } }
                        inFlight.leave()
                    }
                }
            }
            try await group.waitForAll()
        }
        #expect(!overlapped.withLock { $0 })
    }

    @Test("A cancelled waiter stops waiting and holds nothing")
    func cancelledWaiter() async throws {
        let slots = TransferSlots(limit: 1)
        try await slots.acquire()
        let waiter = Task { try await slots.acquire() }
        try await Task.sleep(for: .milliseconds(20))
        waiter.cancel()
        await #expect(throws: CancellationError.self) { try await waiter.value }
        await slots.release()
        // The slot is free again: the waiter never took it.
        try await slots.acquire()
        await slots.release()
        #expect(await slots.peakInUse == 1)
    }
}
