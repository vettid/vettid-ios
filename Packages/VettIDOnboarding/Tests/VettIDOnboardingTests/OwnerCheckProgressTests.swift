import Foundation
import Testing
import VettIDData
import VettIDDataTesting
@testable import VettIDOnboarding

/// (ANDROID-PLAN 0.1.124 §4 "The owner check's progress"; IOS-PLAN §4.17) "Checking with your vault…" while the vault
/// verifies, Lock vault during it, and the "Check passed" tick. Mirrors vettid-android `OwnerCheckProgressTest`.
@MainActor
@Suite struct OwnerCheckProgressTests {
    let vault = FakeVaultRepository(.unlocked)
    let answer = TestDeferred<Void>()

    init() {
        vault.ownerCheck = OwnerCheckView(state: .held, deadline: Date().addingTimeInterval(-600), failures: 1)
    }

    func vm(_ mode: OwnerCheckMode = .gated) async -> OwnerCheckViewModel {
        let vm = OwnerCheckViewModel(repo: vault, vault: vault, tick: {})
        vm.start(mode)
        await vm.settle()
        return vm
    }

    /// Sends a check that the vault holds until ``answer`` completes, and waits until it is out.
    func sendHeld(_ vm: OwnerCheckViewModel) async {
        let answer = answer
        vault.onCheck = { try? await answer.value() }
        vm.setPin("975310")
        vm.setPassword("pw")
        vm.submit()
        for _ in 0..<200 where !vault.calls.contains("check") { await Task.yield() }
        #expect(vault.calls.contains("check"))
    }

    @Test func checkingWhileTheVaultVerifies() async {
        let vm = await vm()
        await sendHeld(vm)
        let s = vm.state
        #expect(s.checking && !s.entriesAllowed && !s.submitAllowed)
        #expect(s.pin.isEmpty && s.password.isEmpty, "the entries go at the send")
        #expect(vault.lastPin == nil, "still with the vault")
        answer.complete(())
        await vm.settle()
        #expect(vault.lastPin == "975310" && vault.lastPassword == "pw")
        #expect(!vm.state.checking && vm.state.passedTick && !vm.state.passed)
        #expect(!vm.state.entriesAllowed, "no second check while the tick shows")
        vm.tickShown()
        #expect(vm.state.passed)
    }

    @Test func lockVaultDuringTheCheckDropsItsAnswer() async {
        vault.checkResults = [.badPin(checksLeft: 8)]
        let vm = await vm()
        await sendHeld(vm)
        #expect(vm.state.lockOffered, "a gated check offers Lock vault")
        vm.lockVault()
        #expect(!vm.state.checking && vm.state.locking)
        answer.complete(())
        await vm.settle()
        #expect(vault.calls.contains("lock"))
        #expect(vm.state.message == nil && !vm.state.passedTick, "the answer after the lock is dropped")
    }

    @Test func aPassAfterTheLockShowsNoTick() async {
        let vm = await vm()
        await sendHeld(vm)
        vm.lockVault()
        answer.complete(())
        await vm.settle()
        #expect(!vm.state.passedTick && !vm.state.passed)
    }

    /// A lock that fails while the dropped check is still out holds back a second check until that one returns.
    @Test func aFailedLockWaitsForTheDroppedCheck() async {
        vault.checkResults = [.badPin(checksLeft: 8)]
        vault.fail["lock"] = FakeVaultRepository.failure(.network)
        let vm = await vm()
        await sendHeld(vm)
        vm.lockVault()
        await Task.yield()
        for _ in 0..<200 where vm.state.locking { await Task.yield() }
        #expect(!vm.state.locking && vm.state.awaitingDropped)
        vm.setPin("975310")
        vm.setPassword("pw")
        #expect(!vm.state.submitAllowed, "the first check is still out")
        answer.complete(())
        await vm.settle()
        #expect(!vm.state.awaitingDropped && !vm.state.passedTick)
        vm.setPin("975310")
        vm.setPassword("pw")
        #expect(vm.state.submitAllowed)
    }

    /// Lock vault during the re-read after an unanswered check: that answer is dropped too.
    @Test func lockVaultDuringTheRereadDropsTheAnswer() async {
        vault.checkResults = [.failed(.network, code: nil, estimatedLeft: 5)]
        vault.probeResults = [.open]
        let read = TestDeferred<Void>()
        vault.onProbe = { try? await read.value() }
        let vm = await vm()
        vm.setPin("975310")
        vm.setPassword("pw")
        vm.submit()
        for _ in 0..<200 where !vault.calls.contains("probeVault") { await Task.yield() }
        #expect(vault.calls.contains("probeVault") && vm.state.checking)
        vm.lockVault()
        read.complete(())
        await vm.settle()
        #expect(vault.calls.contains("lock"))
        #expect(vm.state.message == nil && !vm.state.checking && vm.state.watch == .none, "the answer is dropped")
    }

    /// The shell hears the check is out in the change that sends it (no update in between), stays told through the tick,
    /// and hears it is back together with the answer's message.
    @Test func theCheckBeingOutIsToldAtTheSendAndWithTheAnswer() async {
        vault.checkResults = [.badPin(checksLeft: 8)]
        let vm = await vm(.voluntary)
        var told: [(Bool, OwnerCheckMessage?)] = []
        vm.onOut = { out in told.append((out, vm.state.message)) }
        let answer = answer
        vault.onCheck = { try? await answer.value() }
        vm.setPin("975310")
        vm.setPassword("pw")
        vm.submit()
        #expect(told.map(\.0) == [true], "at once, in the send")
        answer.complete(())
        await vm.settle()
        #expect(told.count == 2 && told[1].0 == false && told[1].1 == .badPin(checksLeft: 8))
        // Typing again clears the line, and the shell hears it (no failure carried to a gated check).
        vm.setPin("1")
        #expect(told.count == 3 && told[2].0 == false && told[2].1 == nil)
    }

    @Test func thePassStaysOutThroughTheTick() async {
        let vm = await vm(.voluntary)
        var told: [Bool] = []
        vm.onOut = { told.append($0) }
        await sendHeld(vm)
        answer.complete(())
        await vm.settle()
        #expect(told == [true] && vm.state.passedTick)
        vm.tickShown()
        vm.cancel()
        #expect(told == [true, false])
    }

    /// A failed lock while the dropped check is out keeps "Checking with your vault…" (no silent, disabled form).
    @Test func waitingForTheDroppedCheckSaysChecking() async {
        vault.fail["lock"] = FakeVaultRepository.failure(.network)
        let vm = await vm()
        await sendHeld(vm)
        vm.lockVault()
        var n = 0
        while vm.state.locking, n < 200 {
            await Task.yield()
            n += 1
        }
        #expect(vm.state.awaitingDropped && vm.state.checking && vm.state.lockOffered)
        // Never silent: the lock's failure is said, with Lock vault offered again.
        if case .failed(.network, _)? = vm.state.message {} else {
            Issue.record("the lock's failure: \(String(describing: vm.state.message))")
        }
        answer.complete(())
        await vm.settle()
        #expect(!vm.state.checking)
    }

    /// A lock that fails after the check came back waits for nothing.
    @Test func aFailedLockAfterTheAnswerWaitsForNothing() async {
        vault.checkResults = [.badPin(checksLeft: 8)]
        vault.fail["lock"] = FakeVaultRepository.failure(.network)
        let vm = await vm()
        await sendHeld(vm)
        answer.complete(())
        await vm.settle()
        vm.lockVault()
        await vm.settle()
        #expect(!vm.state.locking && !vm.state.awaitingDropped && !vm.state.checking)
        vm.setPin("975310")
        vm.setPassword("pw")
        #expect(vm.state.submitAllowed)
    }

    /// The gated check that took an asked one's place says what the asked one was answered.
    @Test func aCarriedFailureIsSaid() async {
        let vm = OwnerCheckViewModel(repo: vault, vault: vault, tick: {})
        vm.start(.gated, carried: .badPin(checksLeft: 8))
        await vm.settle()
        #expect(vm.state.message == .badPin(checksLeft: 8))
    }

    @Test func leavingTheScreenDropsTheAnswer() async {
        let vm = await vm(.voluntary)
        await sendHeld(vm)
        vm.cancel()
        answer.complete(())
        await vm.settle()
        #expect(!vm.state.passedTick && !vm.state.passed && !vm.state.busy)
    }

    @Test(arguments: [
        OwnerCheckOutcome.badPin(checksLeft: 8), .badPassword(checksLeft: 7), .backoff(retryAfterSeconds: 0),
        .failed(.other, code: nil),
    ])
    func eachFailureGoesBackToTheForm(_ r: OwnerCheckOutcome) async {
        vault.checkResults = [r]
        let vm = await vm()
        await sendHeld(vm)
        answer.complete(())
        await vm.settle()
        #expect(!vm.state.checking && !vm.state.passedTick && vm.state.message != nil)
    }

    /// A pass that still needs presence recorded keeps today's screen, with no tick.
    @Test func aPassNeedingPresenceShowsNoTick() async {
        vault.presenceUnrecorded = true
        let vm = await vm(.voluntary)
        await sendHeld(vm)
        answer.complete(())
        await vm.settle()
        #expect(vm.state.passedUnrecorded && !vm.state.passedTick)
    }

    @Test func noLockOnceTheTickShows() async {
        let vm = await vm()
        await sendHeld(vm)
        answer.complete(())
        await vm.settle()
        vm.lockVault()
        #expect(!vm.state.locking && !vault.calls.contains("lock"))
    }

    /// The vault locks (the tenth failed check, seen by the repository) while the tick shows: the tick goes, so the locked
    /// screen is not under it, and its end closes nothing.
    @Test func aLockDuringTheTickTakesItAway() async {
        let vm = await vm(.voluntary)
        var told: [Bool] = []
        vm.onOut = { told.append($0) }
        await sendHeld(vm)
        answer.complete(())
        await vm.settle()
        #expect(vm.state.passedTick)
        vault.lockedByOwnerCheck = true
        for _ in 0..<200 where !vm.state.locked { await Task.yield() }
        #expect(vm.state.locked && !vm.state.passedTick && !vm.state.out)
        #expect(told == [true, false], "no longer out: a due check is not held back by it")
        vm.tickShown()
        #expect(!vm.state.passed, "the hold's end closes nothing")
    }

    /// A Lock vault that failed, then the dropped check's answer: a pass. The vault recorded it and is open: the screen no
    /// longer asks for the PIN and the password, and keeps the lock's failure in view (never silent), with Lock vault again
    /// and Continue, which closes it; no tick.
    @Test func aDroppedPassAfterAFailedLockHoldsTheFailure() async {
        vault.fail["lock"] = FakeVaultRepository.failure(.network)
        let vm = await vm()
        await sendHeld(vm)
        vm.lockVault()
        for _ in 0..<200 where vm.state.locking { await Task.yield() }
        #expect(vm.state.awaitingDropped && !vm.state.passedLockFailed)
        answer.complete(())
        await vm.settle()
        expectHeldFailure(vm)
        vm.acknowledgePresence()
        #expect(vm.state.passed && !vm.state.passedTick, "Continue closes it, no tick")
    }

    /// The other order: the lock is on its way when the dropped check passes, and fails after. The same held failure.
    @Test func aLockThatFailsAfterTheDroppedPassHoldsTheFailure() async {
        let lockGate = TestDeferred<Void>()
        vault.onLock = { try? await lockGate.value() }
        vault.lockFailsAfterHook = FakeVaultRepository.failure(.network)
        let vm = await vm()
        await sendHeld(vm)
        vm.lockVault()
        for _ in 0..<200 where !vault.calls.contains("lock") { await Task.yield() }
        answer.complete(())
        for _ in 0..<200 where vm.checksOut > 0 { await Task.yield() }
        #expect(vm.checksOut == 0 && vm.state.locking && !vm.state.passedLockFailed, "the lock still on its way")
        lockGate.complete(())
        await vm.settle()
        expectHeldFailure(vm)
    }

    /// Lock vault again from the held failure: a second failure is shown in its place; a lock that goes through needs nothing
    /// more of the screen.
    @Test func lockVaultAgainFromTheHeldFailure() async {
        vault.fail["lock"] = FakeVaultRepository.failure(.network)
        let vm = await vm()
        await sendHeld(vm)
        vm.lockVault()
        for _ in 0..<200 where vm.state.locking { await Task.yield() }
        answer.complete(())
        await vm.settle()
        vault.fail["lock"] = FakeVaultRepository.failure(.vaultUnavailable)
        vm.lockVault()
        await vm.settle()
        expectHeldFailure(vm, .vaultUnavailable)
    }

    /// The held failure: the lock's notice, Lock vault and Continue, no entries, nothing closed by itself.
    func expectHeldFailure(_ vm: OwnerCheckViewModel, _ kind: FailureKind = .network) {
        let s = vm.state
        #expect(s.passedLockFailed && !s.passed && !s.passedTick, "held, not closed")
        if case .failed(kind, _)? = s.message {} else { Issue.record("the lock's failure: \(String(describing: s.message))") }
        #expect(!s.entriesAllowed && !s.checking && !s.awaitingDropped)
    }

    /// A pass dropped by an earlier Lock vault does not hold a later lock's failure: the pass is tied to its own lock.
    @Test func aPassDroppedByAnotherLockHoldsNothing() async {
        let lockGate = TestDeferred<Void>()
        vault.onLock = { try? await lockGate.value() }
        let vm = await vm()
        await sendHeld(vm)
        vm.lockVault()
        for _ in 0..<200 where !vault.calls.contains("lock") { await Task.yield() }
        // The first lock goes through late; the screen started again meanwhile, and the member locks again.
        vm.start(.gated)
        answer.complete(())
        for _ in 0..<200 where vm.checksOut > 0 { await Task.yield() }
        vault.onLock = nil
        vault.fail["lock"] = FakeVaultRepository.failure(.network)
        vm.lockVault()
        for _ in 0..<200 where vm.state.locking { await Task.yield() }
        #expect(!vm.state.locking)
        #expect(!vm.state.passedLockFailed, "a pass dropped when the screen left is not this lock's")
        lockGate.complete(())
        await vm.settle()
    }

    /// Any other dropped answer after a failed lock leaves the screen asking, as before.
    @Test func aDroppedFailureAfterAFailedLockKeepsTheScreen() async {
        vault.checkResults = [.badPassword(checksLeft: 7)]
        vault.fail["lock"] = FakeVaultRepository.failure(.network)
        let vm = await vm()
        await sendHeld(vm)
        vm.lockVault()
        for _ in 0..<200 where vm.state.locking { await Task.yield() }
        answer.complete(())
        await vm.settle()
        #expect(!vm.state.passed && !vm.state.awaitingDropped)
    }

    /// A pass dropped for a lock that then went through closes nothing: the vault is locked.
    @Test func aDroppedPassBeforeALockThatWorkedClosesNothing() async {
        let vm = await vm()
        await sendHeld(vm)
        vm.lockVault()
        answer.complete(())
        await vm.settle()
        #expect(!vm.state.passed && !vm.state.passedTick && !vm.state.passedLockFailed)
    }

    /// A check sent before the screen started again (the same model shown for another check) is not this one's: its
    /// answer is dropped.
    @Test func aCheckFromBeforeARestartIsDropped() async {
        vault.checkResults = [.badPin(checksLeft: 8)]
        let vm = await vm(.voluntary)
        await sendHeld(vm)
        vm.start(.gated)
        answer.complete(())
        await vm.settle()
        #expect(vm.state.message == nil && !vm.state.passedTick && !vm.state.busy)
    }

    /// Two checks out at once (one dropped when the screen left, one sent after it came back), and a Lock vault that
    /// failed: a second check waits until both have returned.
    @Test func aFailedLockWaitsForEveryCheckOut() async {
        vault.checkResults = [.badPin(checksLeft: 8), .badPin(checksLeft: 7)]
        vault.fail["lock"] = FakeVaultRepository.failure(.network)
        let (first, second) = (TestDeferred<Void>(), TestDeferred<Void>())
        var sent = 0
        vault.onCheck = {
            sent += 1
            if sent == 1 { try? await first.value() } else { try? await second.value() }
        }
        let vm = await vm()
        vm.setPin("975310")
        vm.setPassword("pw")
        vm.submit()
        for _ in 0..<200 where sent < 1 { await Task.yield() }
        vm.cancel()
        vm.setPin("975310")
        vm.setPassword("pw")
        vm.submit()
        for _ in 0..<200 where sent < 2 { await Task.yield() }
        vm.lockVault()
        for _ in 0..<200 where vm.state.locking { await Task.yield() }
        #expect(vm.state.awaitingDropped)
        first.complete(())
        for _ in 0..<50 { await Task.yield() }
        #expect(vm.state.awaitingDropped, "the second check is still out")
        second.complete(())
        await vm.settle()
        #expect(!vm.state.awaitingDropped)
    }

    /// A backoff's wait is in the change that says the check is back (the shell carries its deadline to a gated check).
    @Test func theBackoffIsToldWithTheAnswer() async {
        vault.checkResults = [.backoff(retryAfterSeconds: 30)]
        let vm = OwnerCheckViewModel(repo: vault, vault: vault, tick: { try await Task.sleep(for: .seconds(100)) })
        vm.start(.voluntary)
        await vm.settle()
        var told: [(Bool, Int64)] = []
        vm.onOut = { told.append(($0, vm.state.waitSeconds)) }
        vm.setPin("975310")
        vm.setPassword("pw")
        vm.submit()
        for _ in 0..<200 where told.count < 2 { await Task.yield() }
        #expect(told.count == 2 && told[1].0 == false && told[1].1 == 30)
        vm.cancel()
    }

    /// A gated check opened with the asked check's backoff still running counts down from what is left, not from zero.
    @Test func aCarriedBackoffCountsDown() async {
        let vm = OwnerCheckViewModel(repo: vault, vault: vault, tick: { try await Task.sleep(for: .seconds(100)) })
        vm.start(.gated, wait: WaitDeadline(seconds: 20))
        await vm.settle()
        #expect(vm.state.waitSeconds == 20 && !vm.state.entriesAllowed)
        vm.setPin("975310")
        vm.setPassword("pw")
        #expect(!vm.state.submitAllowed, "Check stays off until the vault's moment")
        vm.cancel()
    }

    /// The vault locks while the presence notice is shown: the notice goes with the lock, and Continue closes nothing.
    @Test func aLockDuringThePresenceNoticeClosesNothing() async {
        vault.presenceUnrecorded = true
        let vm = await vm(.voluntary)
        await sendHeld(vm)
        answer.complete(())
        await vm.settle()
        #expect(vm.state.passedUnrecorded)
        vault.lockedByOwnerCheck = true
        for _ in 0..<200 where !vm.state.locked { await Task.yield() }
        #expect(vm.state.locked && !vm.state.passedUnrecorded, "the locked view, not the notice")
        vm.acknowledgePresence()
        #expect(!vm.state.passed)
        // Continue pressed in the same moment the lock lands: still nothing.
        vm.state.passedUnrecorded = true
        vm.acknowledgePresence()
        #expect(!vm.state.passed, "never once locked")
    }

    @Test func theTickIsHeldOneSecondOrThreeWithVoiceOver() {
        #expect(passedTickHold(voiceOver: false) == .seconds(1))
        #expect(passedTickHold(voiceOver: true) == .seconds(3))
    }
}
