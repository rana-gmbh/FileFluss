import Testing
import Foundation
@testable import FileFluss

@Suite("Spring-loaded folder timing")
@MainActor
struct SpringLoadTimerTests {

    /// Time that only passes when a test says so. Whatever falls due opens
    /// before `pass` returns, so neither an opening nor its absence depends on
    /// how busy the machine is.
    @MainActor
    private final class ManualTime {
        private var now = Duration.zero
        private var pending: [(due: Duration, fire: @MainActor () -> Void)] = []

        func schedule(_ delay: Duration, fire: @escaping @MainActor () -> Void) {
            pending.append((now + delay, fire))
        }

        func pass(_ duration: Duration) {
            now += duration
            let due = pending.filter { $0.due <= now }
            pending.removeAll { $0.due <= now }
            for entry in due { entry.fire() }
        }
    }

    /// Well past the spring delay, so a fire that is going to happen has
    /// happened by the time we look.
    private static let settle = Duration.seconds(10)

    /// The one test on the real clock: it waits for the opening itself,
    /// however late a busy main actor delivers it. The limit is only there so
    /// that an opening that never comes fails instead of hanging.
    @Test("Resting on a target opens it", .timeLimit(.minutes(1)))
    func firesForHoveredTarget() async {
        let timer = SpringLoadTimer()
        let (openings, opened) = AsyncStream.makeStream(of: Void.self)
        let armed = ContinuousClock.now
        timer.arm(1) { opened.yield() }
        var didOpen = false
        for await _ in openings {
            didOpen = true
            break
        }
        #expect(didOpen)
        #expect(ContinuousClock.now - armed >= .milliseconds(650))
        withExtendedLifetime(timer) {}
    }

    @Test("Leaving before the delay opens nothing")
    func cancelledByLeaving() {
        let time = ManualTime()
        let timer = SpringLoadTimer(schedule: time.schedule)
        var opened = 0
        timer.arm(1) { opened += 1 }
        time.pass(.milliseconds(649))
        timer.disarm()
        time.pass(Self.settle)
        #expect(opened == 0)
    }

    @Test("Crossing rows only opens the one rested on")
    func onlyTheLastTargetFires() {
        let time = ManualTime()
        let timer = SpringLoadTimer(schedule: time.schedule)
        var opened: [Int] = []
        for row in 1...3 {
            time.pass(.milliseconds(80))
            timer.arm(row) { opened.append(row) }
        }
        time.pass(.milliseconds(649))
        #expect(opened == [])
        time.pass(.milliseconds(1))
        #expect(opened == [3])
        time.pass(Self.settle)
        #expect(opened == [3])
    }

    /// The rule that keeps a motionless cursor from diving through one
    /// folder after another: opening replaces the listing, so the same row
    /// must not spring again until the cursor has been somewhere else.
    @Test("A target that fired doesn't fire again on its own")
    func doesNotRepeatForSameTarget() {
        let time = ManualTime()
        let timer = SpringLoadTimer(schedule: time.schedule)
        var opened = 0
        timer.arm(1) { opened += 1 }
        time.pass(Self.settle)
        #expect(opened == 1)
        timer.arm(1) { opened += 1 }
        time.pass(Self.settle)
        #expect(opened == 1)
    }

    @Test("Coming back to a row after leaving re-arms it")
    func reArmsAfterLeaving() {
        let time = ManualTime()
        let timer = SpringLoadTimer(schedule: time.schedule)
        var opened = 0
        timer.arm(1) { opened += 1 }
        time.pass(Self.settle)
        #expect(opened == 1)
        timer.arm(2) { opened += 1 }
        timer.arm(1) { opened += 1 }
        time.pass(Self.settle)
        #expect(opened == 2)
    }
}
