import Foundation
import Testing
import VettIDData
import VettIDDataTesting
@testable import VettIDOnboarding

/// The edges of the member's Lock vault on the owner check (ANDROID-PLAN 0.1.124): the held failure after a dropped pass,
/// a lock still on its way, and a lock from before the screen started again.
extension OwnerCheckProgressTests {
    /// Continue on the held failure does nothing while Lock vault, pressed again, is on its way: the screen waits for what
    /// that lock does.
    @Test func continueWaitsForALockOnItsWay() async {
        vault.fail["lock"] = FakeVaultRepository.failure(.network)
        let vm = await vm()
        await sendHeld(vm)
        vm.lockVault()
        for _ in 0..<200 where vm.state.locking { await Task.yield() }
        answer.complete(())
        await vm.settle()
        expectHeldFailure(vm)
        let lockGate = TestDeferred<Void>()
        vault.onLock = { try? await lockGate.value() }
        vm.lockVault()
        for _ in 0..<200 where vault.calls.filter({ $0 == "lock" }).count < 2 { await Task.yield() }
        #expect(vm.state.locking && vm.state.passedLockFailed)
        vm.acknowledgePresence()
        #expect(!vm.state.passed, "nothing closes while the lock is on its way")
        lockGate.complete(())
        await vm.settle()
        #expect(!vm.state.passed)
    }

    /// A Lock vault pressed before the screen started again, failing after it: the fresh screen shows nothing of it (no
    /// failure, no lock in progress cleared under a new one).
    @Test func aLockFromBeforeARestartFailsSilentlyHere() async {
        let lockGate = TestDeferred<Void>()
        vault.onLock = { try? await lockGate.value() }
        vault.lockFailsAfterHook = FakeVaultRepository.failure(.network)
        let vm = await vm()
        vm.lockVault()
        for _ in 0..<200 where !vault.calls.contains("lock") { await Task.yield() }
        #expect(vm.state.locking)
        vm.start(.gated)
        #expect(!vm.state.locking)
        lockGate.complete(())
        await vm.settle()
        #expect(vm.state.message == nil, "not this screen's lock")
        #expect(!vm.state.locking && !vm.state.awaitingDropped && !vm.state.passedLockFailed)
        #expect(vm.state.entriesAllowed)
    }

    /// Cancel waits for a Lock vault on its way, as Continue does: the screen stays, and the lock's failure shows (the vault
    /// the member asked to lock is still open).
    @Test func cancelWaitsForALockOnItsWay() async {
        let lockGate = TestDeferred<Void>()
        vault.onLock = { try? await lockGate.value() }
        vault.lockFailsAfterHook = FakeVaultRepository.failure(.network)
        let vm = await vm(.voluntary)
        #expect(vm.state.cancelAllowed)
        vm.lockVault()
        for _ in 0..<200 where !vault.calls.contains("lock") { await Task.yield() }
        #expect(!vm.state.cancelAllowed)
        vm.cancel()
        #expect(vm.state.locking, "not left while the lock is on its way")
        lockGate.complete(())
        await vm.settle()
        #expect(!vm.state.locking && vm.state.cancelAllowed)
        if case .failed(.network, _)? = vm.state.message {} else {
            Issue.record("the lock's failure: \(String(describing: vm.state.message))")
        }
    }

    /// The vault's own lock is confirmed (the tenth failed check, seen by the repository) while the member's Lock vault is
    /// on its way, and that one fails after: the confirmed lock stands, with no failure and no "Checking" under it.
    @Test func aConfirmedLockKeepsNoLaterFailure() async {
        let lockGate = TestDeferred<Void>()
        vault.onLock = { try? await lockGate.value() }
        vault.lockFailsAfterHook = FakeVaultRepository.failure(.network)
        let vm = await vm()
        await sendHeld(vm)
        vm.lockVault()
        for _ in 0..<200 where !vault.calls.contains("lock") { await Task.yield() }
        vault.lockedByOwnerCheck = true
        for _ in 0..<200 where !vm.state.locked { await Task.yield() }
        #expect(vm.state.locked && !vm.state.locking)
        lockGate.complete(())
        for _ in 0..<200 where vault.lockFailsAfterHook != nil { await Task.yield() }
        for _ in 0..<50 { await Task.yield() }
        #expect(vm.state.message == nil && !vm.state.awaitingDropped && !vm.state.locking, "nothing written under the lock")
        answer.complete(())
        await vm.settle()
        #expect(vm.state.locked && vm.state.message == nil && !vm.state.checking)
    }

    /// The held failure says no checks left: the vault recorded the pass, so a count (from a read made before it that
    /// landed after) is stale.
    @Test func theHeldFailureSaysNoChecksLeft() async {
        vault.fail["lock"] = FakeVaultRepository.failure(.network)
        let vm = await vm()
        await sendHeld(vm)
        vm.lockVault()
        for _ in 0..<200 where vm.state.locking { await Task.yield() }
        answer.complete(())
        await vm.settle()
        expectHeldFailure(vm)
        vault.ownerCheck = OwnerCheckView(state: .held, deadline: Date().addingTimeInterval(-600), failures: 4)
        for _ in 0..<200 where vm.state.view?.failures != 4 { await Task.yield() }
        #expect(vm.state.view?.failures == 4)
        #expect(vm.state.checksLeft == nil, "no count beside the held failure")
    }

    /// The vault locks (the tenth failed check, seen by the repository) while the held failure shows: the lock text in its
    /// place, nothing held to go on from.
    @Test func aLockTakesTheHeldFailureAway() async {
        vault.fail["lock"] = FakeVaultRepository.failure(.network)
        let vm = await vm()
        await sendHeld(vm)
        vm.lockVault()
        for _ in 0..<200 where vm.state.locking { await Task.yield() }
        answer.complete(())
        await vm.settle()
        expectHeldFailure(vm)
        vault.lockedByOwnerCheck = true
        for _ in 0..<200 where !vm.state.locked { await Task.yield() }
        #expect(vm.state.locked && !vm.state.passedLockFailed, "the lock text, not the held failure")
    }

    /// A pass from before the screen was left (a check sent, then Cancel, then a check that left the vault probably locked)
    /// is not tied to the Lock vault pressed after: that lock's failure is shown as any other, and the reads go on.
    @Test func aPassFromBeforeACancelHoldsNothing() async {
        let waits = ReadWaits()
        waits.stopAfter = 1
        let (first, lockGate) = (TestDeferred<Void>(), TestDeferred<Void>())
        var sent = 0
        vault.onCheck = {
            sent += 1
            if sent == 1 { try? await first.value() }
        }
        // The second check answers at once, with the tries estimated at 0: probably locked. The first, held, passes.
        vault.checkResults = [.badPassword(checksLeft: 0, estimated: true)]
        let vm = OwnerCheckViewModel(repo: vault, vault: vault, tick: {}, readWait: { try waits.wait($0) })
        vm.start(.gated)
        await vm.settle()
        vm.setPin("975310")
        vm.setPassword("pw")
        vm.submit()
        for _ in 0..<200 where sent < 1 { await Task.yield() }
        vm.cancel()
        vm.setPin("975310")
        vm.setPassword("pw")
        vm.submit()
        for _ in 0..<1_000 where vm.state.watch != .checking || waits.gaps.isEmpty { await Task.yield() }
        #expect(vm.state.watch == .checking)
        vault.onLock = { try? await lockGate.value() }
        vault.lockFailsAfterHook = FakeVaultRepository.failure(.network)
        vm.lockVault()
        for _ in 0..<200 where !vault.calls.contains("lock") { await Task.yield() }
        first.complete(())
        for _ in 0..<200 where vm.checksOut > 0 { await Task.yield() }
        #expect(!vm.state.passedLockFailed)
        lockGate.complete(())
        await vm.settle()
        #expect(!vm.state.passedLockFailed && !vm.state.passed, "not this lifetime's pass")
        if case .failed(.network, _)? = vm.state.message {} else {
            Issue.record("the lock's failure: \(String(describing: vm.state.message))")
        }
        #expect(vm.state.watch == .checking, "still probably locked: the reads go on")
    }
}
