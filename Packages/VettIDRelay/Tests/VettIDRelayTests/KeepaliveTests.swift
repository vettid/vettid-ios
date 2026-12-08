import Foundation
import Testing
@testable import VettIDRelay

/// The keepalive on its seams: a fake clock that each sleep moves on, and pings that are answered or not.
@Suite struct KeepaliveTests {
    final class Fake: @unchecked Sendable {
        private let lock = NSLock()
        private var t: Duration = .zero
        /// How far each sleep moves the clock, in turn; the interval itself once these are used up.
        private var steps: [TimeInterval]
        /// Whether each ping is answered, in turn; unanswered once these are used up.
        private var answers: [Bool]
        private(set) var ends = 0
        private(set) var pings = 0

        init(steps: [TimeInterval], answers: [Bool]) {
            self.steps = steps
            self.answers = answers
        }

        var elapsed: Duration { lock.withLock { t } }

        func sleep() {
            lock.withLock { t += .seconds(steps.isEmpty ? RelayStream.pingInterval : steps.removeFirst()) }
        }

        /// A ping: answered at once, failed (with [failing]), or left unanswered.
        func ping(failing: Bool, _ answer: @Sendable (Error?) -> Void) {
            let answered = lock.withLock {
                pings += 1
                return answers.isEmpty ? false : answers.removeFirst()
            }
            if failing { answer(URLError(.networkConnectionLost)) } else if answered { answer(nil) }
        }

        func end() { lock.withLock { ends += 1 } }
    }

    func run(_ fake: Fake, failing: Bool = false) async -> PingState {
        let pings = PingState()
        await RelayStream.keepalive(
            pings, elapsed: { fake.elapsed }, sleep: { _ in fake.sleep() },
            ping: { fake.ping(failing: failing, $0) }, end: { fake.end() }
        )
        return pings
    }

    /// The keepalive ends a session whose ping went unanswered for a whole interval.
    @Test func aPingStillUnansweredAtTheNextTickEndsTheSession() {
        let state = PingState()
        #expect(state.tick(), "the first ping goes out")
        state.answered()
        #expect(state.tick(), "answered: the next goes out")
        #expect(!state.tick(), "not answered by the next tick: the session ends")
    }

    /// A ping left unanswered on time: at the next on-time tick the session ends, and the end is no late one.
    @Test func anUnansweredPingEndsTheSessionAtTheNextTick() async {
        let fake = Fake(steps: [], answers: [true, false])
        let pings = await run(fake)
        #expect(fake.ends == 1 && fake.pings == 2)
        #expect(pings.ending == .unanswered)
    }

    /// The common resume: a tick that comes a minute after the one before (the app was suspended) sends a ping that is
    /// never answered, and the next on-time tick ends the session for it: the end is late.
    @Test func theResumesPingEndIsLate() async {
        let fake = Fake(steps: [25, 60, 25], answers: [true, false])
        let pings = await run(fake)
        #expect(fake.ends == 1 && fake.pings == 2)
        #expect(pings.ending == .late)
    }

    /// A tick that comes late and finds its ping unanswered ends the session as late.
    @Test func aLateTickThatFindsItsPingUnansweredEndsItLate() async {
        let fake = Fake(steps: [25, 25 + RelayStream.lateTick + 1], answers: [false])
        let pings = await run(fake)
        #expect(pings.ending == .late)
        let onEdge = Fake(steps: [25, 25 + RelayStream.lateTick], answers: [false])
        #expect(await run(onEdge).ending == .unanswered, "at the edge the tick is on time")
    }

    /// A ping whose send fails ends the session at once; one sent at a late tick ends it as late.
    @Test func aFailedPingEndsTheSession() async {
        let onTime = Fake(steps: [], answers: [])
        #expect(await run(onTime, failing: true).ending == .unanswered)
        #expect(onTime.ends == 1 && onTime.pings == 1)
        let late = Fake(steps: [60], answers: [])
        #expect(await run(late, failing: true).ending == .late)
    }

    /// The tick that finds its ping unanswered records the end in the same step: an answer that comes after it changes
    /// neither the end nor its cause.
    @Test func theTickRecordsTheEndInTheSameStep() {
        let pings = PingState()
        #expect(pings.tick(late: true))
        #expect(!pings.tick(late: false))
        #expect(pings.ending == .late, "recorded by the tick itself")
        pings.answered()
        pings.end()
        #expect(pings.ending == .late, "an answer after the tick changes nothing")

        let onTime = PingState()
        #expect(onTime.tick())
        #expect(!onTime.tick())
        #expect(onTime.ending == .unanswered)
        onTime.end(late: true)
        #expect(onTime.ending == .unanswered, "the first end is kept")
    }
}
