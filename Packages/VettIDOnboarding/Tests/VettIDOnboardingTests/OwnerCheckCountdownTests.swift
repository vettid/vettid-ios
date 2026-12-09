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
        vm.start(.gated, wait: 20)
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
        vm.start(.gated, wait: 20)
        await vm.settle()
        #expect(vm.state.locked && vm.state.waitSeconds == 0, "the carried wait")
    }
}
