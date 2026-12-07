import Foundation
import Testing
@testable import FileFlussCore

@Suite("SupportLogger ring buffer")
struct SupportLoggerTests {
    @Test("Keeps entries in order before the ring fills")
    func belowCapacity() {
        let logger = SupportLogger(maxEntries: 5)
        for i in 0..<3 { logger.log("m\(i)") }
        #expect(logger.snapshot(since: .distantPast).map(\.message) == ["m0", "m1", "m2"])
    }

    @Test("Drops the oldest entries once full and keeps the newest in order")
    func wrapsAround() {
        let logger = SupportLogger(maxEntries: 4)
        for i in 0..<11 { logger.log("m\(i)") }
        #expect(logger.snapshot(since: .distantPast).map(\.message) == ["m7", "m8", "m9", "m10"])
    }

    @Test("Snapshot filters by date across the wrap point")
    func filtersByDate() {
        let logger = SupportLogger(maxEntries: 3)
        logger.log("old")
        logger.log("old2")
        // Date() is a Double: two readings a few nanoseconds apart can be equal.
        Thread.sleep(forTimeInterval: 0.01)
        let cutoff = Date()
        Thread.sleep(forTimeInterval: 0.01)
        for i in 0..<2 { logger.log("new\(i)") }
        #expect(logger.snapshot(since: cutoff).map(\.message) == ["new0", "new1"])
    }

    @Test("Concurrent logging keeps exactly the capacity")
    func concurrent() async {
        let logger = SupportLogger(maxEntries: 100)
        await withTaskGroup(of: Void.self) { group in
            for t in 0..<8 {
                group.addTask { for i in 0..<500 { logger.log("t\(t)-\(i)") } }
            }
        }
        #expect(logger.snapshot(since: .distantPast).count == 100)
    }
}
