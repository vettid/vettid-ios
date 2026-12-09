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

    /// The same for a screen that was left (``OwnerCheckViewModel/cancel()``) while its Lock vault was on its way.
    @Test func aLockFromBeforeACancelFailsSilently() async {
        let lockGate = TestDeferred<Void>()
        vault.onLock = { try? await lockGate.value() }
        vault.lockFailsAfterHook = FakeVaultRepository.failure(.network)
        let vm = await vm()
        vm.lockVault()
        for _ in 0..<200 where !vault.calls.contains("lock") { await Task.yield() }
        vm.cancel()
        lockGate.complete(())
        await vm.settle()
        #expect(vm.state.message == nil && !vm.state.locking, "not this screen's lock")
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

    /// The vault was probably locked when Lock vault was pressed, and the lock failed after a dropped pass: the held failure
    /// shows, and the reads do not start again under it (the vault recorded the pass and is open).
    @Test func theHeldFailureDoesNotReadAgain() async {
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
        let probes = vault.calls.filter { $0 == "probeVault" }.count
        lockGate.complete(())
        await vm.settle()
        expectHeldFailure(vm)
        #expect(vm.state.watch == .none, "no reads under the held failure")
        #expect(vault.calls.filter { $0 == "probeVault" }.count == probes)
    }
}
