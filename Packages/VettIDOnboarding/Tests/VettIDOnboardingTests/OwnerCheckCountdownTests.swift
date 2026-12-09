import Foundation
import Testing
import VettIDData
import VettIDDataTesting
@testable import VettIDOnboarding

/// A backoff's countdown on the owner check (VAULT-MESSAGING §3.6.4, §3.6.5): it ends with a lock, and never starts
/// beside one.
extension OwnerCheckViewModelTests {
    /// The vault locks (the tenth failed check, seen by the repository) while a backoff carried from the asked check counts
    /// down: the countdown ends, and only the lock text shows.
    @Test func aLockDuringACarriedWaitEndsTheCountdown() async {
        let vm = OwnerCheckViewModel(repo: vault, vault: vault, tick: ticker.tick)
        vm.start(.gated, wait: WaitDeadline(seconds: 20))
        await vm.settle()
        #expect(vm.state.waitSeconds == 20)
        await ticker.advance(1, vm)
        #expect(vm.state.waitSeconds == 19)
        vault.lockedByOwnerCheck = true
        for _ in 0..<200 where !vm.state.locked { await Task.yield() }
        #expect(vm.state.locked && vm.state.waitSeconds == 0, "no \"Try again in …\" beside the lock")
        await ticker.advance(2, vm)
        #expect(vm.state.waitSeconds == 0)
    }

    /// Opened on a vault the unlock's check locked, with that check's backoff saved, or with an asked check's wait
    /// carried: the lock text, no countdown.
    @Test func openingLockedStartsNoCountdown() async {
        vault.lockedByOwnerCheck = true
        vault.unlockCheckOutcome = .backoff(retryAfterSeconds: 30)
        let vm = OwnerCheckViewModel(repo: vault, vault: vault, tick: ticker.tick)
        vm.start(.gated)
        await vm.settle()
        #expect(vm.state.locked && vm.state.waitSeconds == 0, "the saved backoff")
        vm.start(.gated, wait: WaitDeadline(seconds: 20))
        await vm.settle()
        #expect(vm.state.locked && vm.state.waitSeconds == 0, "the carried wait")
    }

    /// The carried deadline itself, not the seconds left when the shell was asked: a gated check that appears 10 s after the
    /// asked check's 30 s backoff began shows 20 s, and Check comes back at the vault's moment, not a second later.
    @Test func aCarriedDeadlineCountsToTheSameMoment() async {
        let clock = FakeWaitClock()
        let deadline = WaitDeadline(seconds: 30, now: clock.now())
        clock.advance(seconds: 10)
        let step = ticker.tick
        let vm = OwnerCheckViewModel(
            repo: vault, vault: vault, tick: { try await step(); clock.advance(seconds: 1) }, waitNow: { clock.now() }
        )
        vm.start(.gated, wait: deadline)
        await vm.settle()
        #expect(vm.state.waitSeconds == 20)
        await ticker.advance(19, vm)
        #expect(vm.state.waitSeconds == 1)
        await ticker.advance(1, vm)
        #expect(vm.state.waitSeconds == 0, "over at the deadline")
    }

    /// (chosen; not in the spec) A carried wait is at most a day (``VaultFailures/maxRetryAfterSeconds``), as the vault's own
    /// `retry_after`, and the countdown ends a day from the start.
    @Test func aCarriedWaitIsAtMostADay() async {
        let clock = FakeWaitClock()
        let vm = OwnerCheckViewModel(repo: vault, vault: vault, tick: ticker.tick, waitNow: { clock.now() })
        vm.start(.gated, wait: WaitDeadline(seconds: 3 * VaultFailures.maxRetryAfterSeconds, now: clock.now()))
        await vm.settle()
        #expect(vm.state.waitSeconds == VaultFailures.maxRetryAfterSeconds)
        clock.advance(seconds: VaultFailures.maxRetryAfterSeconds)
        await ticker.advance(1, vm)
        #expect(vm.state.waitSeconds == 0, "the capped moment")
    }

    /// A countdown replaced (a new backoff) while a tick of the old one is returning: the old tick writes nothing, so its
    /// deadline, already past, does not zero the new wait.
    @Test func aReplacedCountdownsLastTickWritesNothing() async {
        let clock = FakeWaitClock()
        let steps = StepGate()
        let vm = OwnerCheckViewModel(repo: vault, vault: vault, tick: steps.tick, waitNow: { clock.now() })
        vm.start(.gated, wait: WaitDeadline(seconds: 5, now: clock.now()))
        await vm.settle()
        for _ in 0..<200 where steps.waiting == 0 { await Task.yield() }
        #expect(vm.state.waitSeconds == 5 && steps.waiting == 1)
        clock.advance(seconds: 10)
        // The old tick returns, and in the same turn a new backoff replaces its countdown.
        steps.release()
        vm.startBackoff(30)
        for _ in 0..<200 where steps.waiting < 1 { await Task.yield() }
        for _ in 0..<50 { await Task.yield() }
        #expect(vm.state.waitSeconds == 30, "the new wait, not the old deadline's 0")
        steps.endAll()
    }
}

/// A tick the test lets through one at a time (``release()``); ``endAll()`` ends the ticks still waiting.
@MainActor
final class StepGate {
    private var waiters: [CheckedContinuation<Void, any Error>] = []

    var waiting: Int { waiters.count }

    var tick: @Sendable () async throws -> Void {
        { @MainActor in try await withCheckedThrowingContinuation { self.waiters.append($0) } }
    }

    func release() { waiters.removeFirst().resume() }

    func endAll() {
        let w = waiters
        waiters = []
        for c in w { c.resume(throwing: CancellationError()) }
    }
}
