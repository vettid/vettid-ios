import Foundation
import Testing
@testable import VettIDCallsWebRTC

/// ``CameraFailureWatch``: when the capture session's trouble is a failure of the camera. The clock is the test's own: what is
/// scheduled is held until the test runs it.
@Suite struct CameraFailureWatchTests {
    final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var jobs: [Int: @Sendable () -> Void] = [:]
        private var next = 0
        private(set) var delays: [Duration] = []

        var scheduled: Int { lock.withLock { jobs.count } }

        func schedule(_ delay: Duration, _ work: @escaping @Sendable () -> Void) -> CameraFailureWatch.Cancel {
            let id = lock.withLock { () -> Int in
                next += 1
                jobs[next] = work
                delays.append(delay)
                return next
            }
            return { [self] in lock.withLock { jobs[id] = nil } }
        }

        /// The grace passes: what is still scheduled runs.
        func passTheGrace() {
            let due = lock.withLock { () -> [@Sendable () -> Void] in
                defer { jobs = [:] }
                return Array(jobs.values)
            }
            for job in due { job() }
        }
    }

    final class Told: @unchecked Sendable {
        private let lock = NSLock()
        private var tokens: [Int] = []
        var count: Int { lock.withLock { tokens.count } }
        var seen: [Int] { lock.withLock { tokens } }
        func add(_ token: Int) { lock.withLock { tokens.append(token) } }
    }

    struct Rig {
        let watch: CameraFailureWatch
        let clock: Clock
        let told: Told
    }

    private func watch() -> Rig {
        let clock = Clock()
        let told = Told()
        let w = CameraFailureWatch(schedule: { clock.schedule($0, $1) }, failed: { told.add($0) })
        w.arm(token: 1)
        return Rig(watch: w, clock: clock, told: told)
    }

    @Test func aRuntimeErrorIsAFailureAtOnceAndOnlyOncePerStart() {
        let rig = watch()
        let (w, told) = (rig.watch, rig.told)
        w.runtimeError()
        #expect(told.seen == [1])
        w.runtimeError()
        #expect(told.seen == [1], "a second error of the same start says nothing more")
        w.disarm()
        w.arm(token: 2)
        w.runtimeError()
        #expect(told.seen == [1, 2], "a new start counts again, with its own token")
    }

    @Test func anInterruptionBecauseAnotherClientHasTheCameraIsAFailureWhenItDoesNotEndWithinTheGrace() {
        for reason in [
            CameraFailureWatch.Interruption.inUseByAnotherClient, .notAvailableWithMultipleForegroundApps, .mediaServicesWereReset,
            .systemPressure,
        ] {
            let rig = watch()
        let (w, clock, told) = (rig.watch, rig.clock, rig.told)
            w.interrupted(reason)
            #expect(told.count == 0 && clock.delays == [CameraFailureWatch.grace])
            clock.passTheGrace()
            #expect(told.count == 1, "\(reason)")
        }
    }

    @Test func anInterruptionThatEndsWithinTheGraceIsNoFailure() {
        let rig = watch()
        let (w, clock, told) = (rig.watch, rig.clock, rig.told)
        w.interrupted(.inUseByAnotherClient)
        w.interruptionEnded()
        clock.passTheGrace()
        #expect(told.count == 0 && clock.scheduled == 0)
    }

    @Test func anInterruptionOfTheBackgroundOrAnotherKindIsNoFailure() {
        let rig = watch()
        let (w, clock, told) = (rig.watch, rig.clock, rig.told)
        w.interrupted(.notAvailableInBackground)
        w.interrupted(.other)
        #expect(clock.delays.isEmpty)
        clock.passTheGrace()
        #expect(told.count == 0)
    }

    @Test func aStopOfTheAppForgetsWhatIsPending() {
        let rig = watch()
        let (w, clock, told) = (rig.watch, rig.clock, rig.told)
        w.interrupted(.inUseByAnotherClient)
        w.disarm()
        clock.passTheGrace()
        #expect(told.count == 0)
        // Nothing counts while it is stopped, either.
        w.runtimeError()
        w.interrupted(.inUseByAnotherClient)
        #expect(told.count == 0 && clock.scheduled == 0)
    }

    @Test func aSessionThatIsInterruptedAsTheCameraStartsStartsItsGraceAtOnce() {
        let rig = watch()
        rig.watch.disarm()
        rig.watch.arm(token: 5, sessionInterrupted: true)
        #expect(rig.clock.delays == [CameraFailureWatch.grace] && rig.told.count == 0)
        rig.clock.passTheGrace()
        #expect(rig.told.seen == [5])
    }

    @Test func aSwitchKeepsTheGraceOfASessionStillInterruptedAndEndsOneThatIsNot() {
        let rig = watch()
        rig.watch.interrupted(.inUseByAnotherClient)
        // Switched while the session is still interrupted: the running grace goes on (no second one, none cancelled).
        rig.watch.arm(token: 2, sessionInterrupted: true)
        #expect(rig.clock.delays.count == 1 && rig.clock.scheduled == 1)
        rig.clock.passTheGrace()
        #expect(rig.told.seen == [2], "reported for the start that is running")
        // Switched when the interruption is over: nothing pending any more.
        let other = watch()
        other.watch.interrupted(.inUseByAnotherClient)
        other.watch.arm(token: 2, sessionInterrupted: false)
        other.clock.passTheGrace()
        #expect(other.told.count == 0)
    }

    @Test func aRuntimeErrorBeforeTheArmIsReportedAtTheArmWithItsToken() {
        let rig = watch()
        rig.watch.disarm()
        rig.watch.runtimeError()
        #expect(rig.told.count == 0, "not armed yet")
        rig.watch.arm(token: 7)
        #expect(rig.told.seen == [7])
        // Reported once: the next start is clean.
        rig.watch.disarm()
        rig.watch.arm(token: 8)
        rig.watch.runtimeError()
        #expect(rig.told.seen == [7, 8])
    }

    @Test func aStopForgetsAnErrorThatCameBeforeTheArm() {
        let rig = watch()
        rig.watch.disarm()
        rig.watch.runtimeError()
        rig.watch.disarm()
        rig.watch.arm(token: 9)
        #expect(rig.told.count == 0)
    }

    /// The start is told after the watch is on its token and before an error held from before is reported: a report names a start
    /// that is known by then.
    @Test func theStartIsToldBeforeAnEarlyErrorIsReported() {
        let rig = watch()
        rig.watch.disarm()
        rig.watch.runtimeError()
        var order: [String] = []
        let told = rig.told
        rig.watch.arm(token: 4, started: { order.append("started(\(told.count))") })
        #expect(order == ["started(0)"] && told.seen == [4])
    }
}
