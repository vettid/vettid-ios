import Foundation
import Testing
import VettIDDataTesting
@testable import VettIDApprovals

/// A wait that ends when the test says so (virtual time): nothing sleeps.
final class ManualWait: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var asked: [Duration] = []

    func sleep(_ d: Duration) async {
        await withCheckedContinuation { c in
            lock.lock()
            asked.append(d)
            waiting.append(c)
            lock.unlock()
        }
    }

    /// Ends every wait begun so far.
    func advance() {
        lock.lock()
        let all = waiting
        waiting = []
        lock.unlock()
        all.forEach { $0.resume() }
    }

    /// Ends the oldest wait only.
    func advanceOldest() {
        lock.lock()
        let first = waiting.isEmpty ? nil : waiting.removeFirst()
        lock.unlock()
        first?.resume()
    }

    var started: Int { lock.withLock { asked.count } }
    var durations: [Duration] { lock.withLock { asked } }
}

/// The second a swapped-in request screen takes no decision (``DecisionSettle``), counted while the screen is in front.
@MainActor
@Suite struct DecisionSettleTests {
    let wait = ManualWait()

    func settle(swapped: Bool) -> DecisionSettle {
        let wait = wait
        return DecisionSettle(swapped: swapped) { await wait.sleep($0) }
    }

    @Test func aScreenThatWasNotSwappedInIsLiveAtOnce() {
        let s = settle(swapped: false)
        #expect(!s.settling)
        s.front(true)
        #expect(!s.settling && wait.started == 0)
        s.front(false)
        #expect(!s.settling)
    }

    @Test func aSwappedScreenWaitsOneSecondInFrontThenDecides() async {
        let s = settle(swapped: true)
        #expect(s.settling, "before it is in front")
        var ran = 0
        s.guarded { ran += 1 }
        #expect(ran == 0)
        s.front(true)
        #expect(await eventually { wait.started == 1 })
        #expect(wait.durations == [.seconds(1)] && s.settling)
        s.guarded { ran += 1 }
        #expect(ran == 0, "a tap within the second")
        wait.advance()
        #expect(await eventually { !s.settling })
        s.guarded { ran += 1 }
        #expect(ran == 1)
    }

    /// A screen that came to the front by a push counts its second from the end of the slide-in; the next one is plain.
    @Test func aPushedScreensFirstSecondAddsTheSlideIn() async {
        let s = settle(swapped: true)
        s.front(true, pushed: true)
        #expect(await eventually { wait.started == 1 })
        #expect(wait.durations == [.milliseconds(1350)] && s.settling)
        wait.advance()
        #expect(await eventually { !s.settling })
        s.front(false)
        s.front(true)
        #expect(await eventually { wait.started == 2 })
        #expect(wait.durations.last == .seconds(1))
    }

    /// A sleep given with ``DecisionSettle/front(_:pushed:sleep:)`` waits the second instead of the one given at init.
    @Test func aSleepGivenAtTheFrontIsTheOneWaited() async {
        let s = settle(swapped: true)
        let other = ManualWait()
        s.front(true, sleep: { await other.sleep($0) })
        #expect(await eventually { other.started == 1 })
        #expect(wait.started == 0)
        other.advance()
        #expect(await eventually { !s.settling })
    }

    @Test func leavingTheFrontTakesTheDecisionsAwayAtOnceAndArmsTheSecondAgain() async {
        let s = settle(swapped: true)
        s.front(true)
        #expect(await eventually { wait.started == 1 })
        wait.advance()
        #expect(await eventually { !s.settling })
        s.front(false)
        #expect(s.settling, "at once")
        s.front(true)
        #expect(s.settling, "a new second, not the old one")
        #expect(await eventually { wait.started == 2 })
        #expect(s.settling)
        wait.advance()
        #expect(await eventually { !s.settling })
    }

    @Test func aSecondBrokenOffDoesNotCountWhenItsWaitEndsLater() async {
        let s = settle(swapped: true)
        s.front(true)
        #expect(await eventually { wait.started == 1 })
        s.front(false)
        wait.advanceOldest()
        for _ in 0..<20 { await Task.yield() }
        #expect(s.settling, "the broken-off wait's end does not open a screen that is not in front")
        s.front(true)
        #expect(await eventually { wait.started == 2 })
        // The first wait of a second front, ended before the second's own, is not the second's end.
        s.front(false)
        s.front(true)
        #expect(await eventually { wait.started == 3 })
        wait.advanceOldest()
        for _ in 0..<20 { await Task.yield() }
        #expect(s.settling, "an earlier wait's end is not this front's second")
        wait.advanceOldest()
        #expect(await eventually { !s.settling })
    }

    @Test func theSameFrontStateTwiceStartsNoSecondWait() async {
        let s = settle(swapped: true)
        s.front(true)
        s.front(true)
        #expect(await eventually { wait.started == 1 })
        for _ in 0..<20 { await Task.yield() }
        #expect(wait.started == 1)
    }
}
