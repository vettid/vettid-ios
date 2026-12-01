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
        private var n = 0
        var count: Int { lock.withLock { n } }
        func add() { lock.withLock { n += 1 } }
    }

    struct Rig {
        let watch: CameraFailureWatch
        let clock: Clock
        let told: Told
    }

    private func watch() -> Rig {
        let clock = Clock()
        let told = Told()
        let w = CameraFailureWatch(schedule: { clock.schedule($0, $1) }, failed: { told.add() })
        w.arm()
        return Rig(watch: w, clock: clock, told: told)
    }

    @Test func aRuntimeErrorIsAFailureAtOnceAndOnlyOncePerStart() {
        let rig = watch()
        let (w, told) = (rig.watch, rig.told)
        w.runtimeError()
        #expect(told.count == 1)
        w.runtimeError()
        #expect(told.count == 1, "a second error of the same start says nothing more")
        w.arm()
        w.runtimeError()
        #expect(told.count == 2, "a new start counts again")
    }

    @Test func anInterruptionBecauseAnotherClientHasTheCameraIsAFailureWhenItDoesNotEndWithinTheGrace() {
        for reason in [CameraFailureWatch.Interruption.inUseByAnotherClient, .notAvailableWithMultipleForegroundApps] {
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
}
