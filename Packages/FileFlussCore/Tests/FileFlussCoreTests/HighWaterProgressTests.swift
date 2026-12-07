import Foundation
import Testing
@testable import FileFlussCore

@Suite("Progress of a resent body")
struct HighWaterProgressTests {

    @Test("A body sent again counts its bytes once")
    func resentBodyCountsOnce() throws {
        let reported = ByteTally()
        let progress = HighWaterProgress { reported.add($0) }

        // The first attempt gets 60 of 100 bytes out before it fails.
        let first = try #require(progress.nextAttempt())
        first(40)
        first(20)
        #expect(reported.total == 60)

        // The second sends all 100 again: only the 40 past the first count.
        let second = try #require(progress.nextAttempt())
        second(50)
        #expect(reported.total == 60)
        second(50)
        #expect(reported.total == 100)

        // A third, after a 401 on a complete body, adds nothing.
        let third = try #require(progress.nextAttempt())
        third(100)
        #expect(reported.total == 100)
    }

    @Test("Without a listener there is no handler to call")
    func noListener() {
        #expect(HighWaterProgress(nil).nextAttempt() == nil)
    }
}

/// A thread-safe sum of the byte deltas a transfer reports.
private final class ByteTally: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int64 = 0

    func add(_ delta: Int64) {
        lock.withLock { value += delta }
    }

    var total: Int64 { lock.withLock { value } }
}
