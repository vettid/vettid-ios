import Foundation
import Testing
@testable import VettIDRelay

/// The keepalive on its seams: a fake clock that each sleep moves on, and pings that are answered or not.
@Suite struct KeepaliveTests {
    /// How a fake ping fails: not at all, at once, after [failLateBy] seconds (the app was suspended in between), or held
    /// until the test calls it.
    enum Failing { case no, atOnce, late, held }

    final class Fake: @unchecked Sendable {
        private let lock = NSLock()
        private var t: Duration = .zero
        /// How far each sleep moves the clock, in turn; the interval itself once these are used up.
        private var steps: [TimeInterval]
        /// Whether each ping is answered, in turn; unanswered once these are used up.
        private var answers: [Bool]
        private(set) var ends: [Duration] = []
        private(set) var pings = 0
        private(set) var slept: [TimeInterval] = []
        private var held: [@Sendable (Error?) -> Void] = []
        static let failLateBy: TimeInterval = 60

        init(steps: [TimeInterval], answers: [Bool]) {
            self.steps = steps
            self.answers = answers
        }

        var elapsed: Duration { lock.withLock { t } }

        func sleep(_ requested: TimeInterval) {
            lock.withLock {
                slept.append(requested)
                t += .seconds(steps.isEmpty ? requested : steps.removeFirst())
            }
        }

        /// A ping: answered at once, failed as [failing] says, or left unanswered.
        func ping(failing: Failing, _ answer: @escaping @Sendable (Error?) -> Void) {
            let answered = lock.withLock {
                pings += 1
                return answers.isEmpty ? false : answers.removeFirst()
            }
            switch failing {
            case .no: if answered { answer(nil) }
            case .atOnce: answer(URLError(.networkConnectionLost))
            case .late:
                lock.withLock { t += .seconds(Self.failLateBy) }
                answer(URLError(.networkConnectionLost))
            case .held: lock.withLock { held.append(answer) }
            }
        }

        /// Fails every ping held so far.
        func failHeld() {
            let all = lock.withLock { held }
            for answer in all { answer(URLError(.networkConnectionLost)) }
        }

        func end() { lock.withLock { ends.append(t) } }
    }

    func run(_ fake: Fake, failing: Failing = .no) async -> PingState {
        let pings = PingState()
        await RelayStream.keepalive(
            pings, elapsed: { fake.elapsed }, sleep: { fake.sleep($0) },
            ping: { fake.ping(failing: failing, $0) }, end: { fake.end() }
        )
        #expect(fake.slept.allSatisfy { $0 == RelayStream.pingInterval }, "every sleep asks for the interval: \(fake.slept)")
        return pings
    }

    /// The keepalive ends a session whose ping went unanswered for a whole interval.
    @Test func aPingStillUnansweredAtTheNextTickEndsTheSession() {
        let state = PingState()
        #expect(state.tick() == .send, "the first ping goes out")
        state.answered()
        #expect(state.tick() == .send, "answered: the next goes out")
        #expect(state.tick() == .end, "not answered by the next tick: the session ends")
    }

    /// A ping left unanswered on time: at the next on-time tick the session ends, and the end is no late one.
    @Test func anUnansweredPingEndsTheSessionAtTheNextTick() async {
        let fake = Fake(steps: [], answers: [true, false])
        let pings = await run(fake)
        #expect(fake.ends.count == 1 && fake.pings == 2)
        #expect(pings.ending == .unanswered)
    }

    /// The common resume: a tick that comes a minute after the one before (the app was suspended) sends a ping that is
    /// never answered, and the next on-time tick ends the session for it: the end is late.
    @Test func theResumesPingEndIsLate() async {
        let fake = Fake(steps: [25, 60, 25], answers: [true, false])
        let pings = await run(fake)
        #expect(fake.ends.count == 1 && fake.pings == 2)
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

    /// A ping whose send fails ends the session at once: at the first tick's time (25 s), not at the next tick's; one sent
    /// at a late tick ends it as late.
    @Test func aFailedPingEndsTheSession() async {
        let onTime = Fake(steps: [], answers: [])
        #expect(await run(onTime, failing: .atOnce).ending == .unanswered)
        #expect(onTime.ends == [.seconds(25)] && onTime.pings == 1, "\(onTime.ends)")
        let late = Fake(steps: [60], answers: [])
        #expect(await run(late, failing: .atOnce).ending == .late)
    }

    /// An on-time ping whose failure is told only after a suspension (the socket died while the app was suspended, and the
    /// failure won the race against the late tick on resume) ends the session as late.
    @Test func aPingFailureToldAfterASuspensionIsLate() async {
        let fake = Fake(steps: [], answers: [])
        #expect(await run(fake, failing: .late).ending == .late)
        #expect(fake.ends.count == 1 && fake.pings == 1)
    }

    /// A ping's failure told after the tick that ended the session (its callback held past that tick) changes neither the
    /// cause nor how often the socket is ended: once.
    @Test func theSocketIsEndedOnceWhoeverEndsFirst() async {
        let fake = Fake(steps: [], answers: [])
        let pings = await run(fake, failing: .held)
        #expect(pings.ending == .unanswered && fake.ends.count == 1 && fake.pings == 1)
        fake.failHeld()
        #expect(pings.ending == .unanswered, "the first cause is kept")
        #expect(fake.ends.count == 1, "ended once: \(fake.ends)")
        #expect(!pings.end(late: true), "a later end is not the one that ended it")
    }

    /// The tick that finds its ping unanswered records the end in the same step: an answer that comes after it changes
    /// neither the end nor its cause.
    @Test func theTickRecordsTheEndInTheSameStep() {
        let pings = PingState()
        #expect(pings.tick(late: true) == .send)
        #expect(pings.tick(late: false) == .end)
        #expect(pings.ending == .late, "recorded by the tick itself")
        pings.answered()
        pings.end()
        #expect(pings.ending == .late, "an answer after the tick changes nothing")

        let onTime = PingState()
        #expect(onTime.tick() == .send)
        #expect(onTime.tick() == .end)
        #expect(onTime.ending == .unanswered)
        onTime.end(late: true)
        #expect(onTime.ending == .unanswered, "the first end is kept")
    }
}
