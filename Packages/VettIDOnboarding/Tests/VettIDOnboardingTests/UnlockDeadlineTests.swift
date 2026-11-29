import Foundation
import Testing
import VettIDData
import VettIDDataTesting
@testable import VettIDOnboarding

/// (vettid-android #460) The unlock screen judges the owner check's deadline and the idle lock's time again as time passes
/// while it is shown, at each return to it, and at the tap: a check that comes due asks for the password too, and the tap
/// that finds it newly due sends nothing. On a virtual clock long past. Mirrors vettid-android `UnlockDeadlineTest`.
@MainActor
@Suite struct UnlockDeadlineTests {
    let vault = FakeVaultRepository(.locked)
    let ticker = ManualTicker()
    let time = UnlockWallClock()
    let pin = "40281795"

    func unlock() -> UnlockViewModel {
        vault.clock = time.now
        return UnlockViewModel(
            vault: vault, account: vault, ownerCheck: vault, now: time.now, tick: ticker.tick, recheck: time.sleep
        )
    }

    func okUntil(_ seconds: Double, idleLockAt: Double? = nil) -> OwnerCheckView {
        OwnerCheckView(
            state: .ok, deadline: UnlockWallClock.start.addingTimeInterval(seconds), intervalSeconds: 86_400, failures: 0,
            hold: true, idleLockAt: idleLockAt.map { UnlockWallClock.start.addingTimeInterval($0) }
        )
    }

    var sentAnUnlock: Bool { vault.calls.contains { $0.hasPrefix("unlock") } }

    @Test func theStepIsFifteenSeconds() async {
        #expect(UnlockViewModel.judgeStepSeconds == 15)
        vault.ownerCheck = okUntil(3_600)
        let vm = unlock()
        vm.setVisible(true)
        await vm.settle()
        #expect(time.delays == [.seconds(15)], "a far deadline is waited for in steps")
        vm.setVisible(false)
    }

    @Test func aNearDeadlineBoundsTheWait() async {
        vault.ownerCheck = okUntil(5)
        let vm = unlock()
        vm.setVisible(true)
        await vm.settle()
        #expect(time.delays == [.seconds(5)])
        vm.setVisible(false)
    }

    @Test func aDeadlinePassingWhileTheScreenIsShownAsksForThePassword() async {
        vault.ownerCheck = okUntil(600)
        let vm = unlock()
        vm.setVisible(true)
        await vm.settle()
        #expect(!vm.state.checkDue)
        await time.advance(599, vm)
        #expect(!vm.state.checkDue, "not yet")
        await time.advance(1, vm)
        #expect(vm.state.checkDue, "the password with the PIN")
        vm.setPin(pin)
        #expect(!vm.state.submitAllowed, "the PIN alone no longer unlocks")
        vm.setVisible(false)
    }

    /// A deadline passed in deep sleep (the clock moved, no wait ended): judged within one step once the phone wakes.
    @Test func aDeadlinePassedInDeepSleepIsJudgedWithinAStep() async {
        vault.ownerCheck = okUntil(3_600)
        let vm = unlock()
        vm.setVisible(true)
        await vm.settle()
        #expect(!vm.state.checkDue)
        time.sleepThrough(3_600)
        await time.advance(UnlockViewModel.judgeStepSeconds, vm)
        #expect(vm.state.checkDue)
        vm.setVisible(false)
    }

    /// Away from the screen nothing runs; coming back judges again at once.
    @Test func aReturnToTheScreenJudgesAgain() async {
        vault.ownerCheck = okUntil(600)
        let vm = unlock()
        vm.setVisible(true)
        await vm.settle()
        vm.setVisible(false)
        await time.advance(3_600, vm)
        #expect(!vm.state.checkDue, "not judged while away")
        vm.setVisible(true)
        await vm.settle()
        #expect(vm.state.checkDue)
        vm.setVisible(false)
    }

    /// Shown again, the times are judged at once, before any task runs.
    @Test func aReturnToTheScreenJudgesBeforeTheNextFrame() async {
        vault.ownerCheck = okUntil(600)
        let vm = unlock()
        vm.setVisible(true)
        await vm.settle()
        vm.setVisible(false)
        await time.advance(3_600, vm)
        vm.setVisible(true)
        #expect(vm.state.checkDue, "no settle: judged in setVisible itself")
        vm.setVisible(false)
    }

    /// The loop ends once no time is ahead; a passed check's new deadline starts it again while the screen stays shown.
    @Test func aNewDeadlineStartsTheLoopAgain() async {
        vault.ownerCheck = okUntil(600)
        let vm = unlock()
        vm.setVisible(true)
        await vm.settle()
        await time.advance(600, vm)
        #expect(vm.state.checkDue && time.waiting == 0, "past the deadline: nothing left to wait for")
        vault.ownerCheck = okUntil(600 + 86_400)
        await vm.settle()
        #expect(!vm.state.checkDue)
        #expect(time.waiting == 1 && time.delays.last == .seconds(15), "waiting for the new deadline in steps")
        vm.setVisible(false)
    }

    @Test func nothingTicksWhileTheScreenIsNotShown() async {
        vault.ownerCheck = okUntil(86_400)
        let vm = unlock()
        await time.advance(3_600, vm)
        #expect(time.delays.isEmpty && time.waiting == 0, "never shown: no wait")
        vm.setVisible(true)
        await vm.settle()
        #expect(time.waiting == 1)
        vm.setVisible(false)
        await vm.settle()
        #expect(time.waiting == 0, "the wait ended with the screen")
        let asked = time.delays.count
        await time.advance(3_600, vm)
        #expect(time.delays.count == asked && time.waiting == 0)
    }

    /// The idle lock's time passing says why the vault locked itself, as the deadline does.
    @Test func anIdleLockTimePassingIsJudgedToo() async {
        vault.ownerCheck = okUntil(86_400, idleLockAt: 120)
        let vm = unlock()
        vm.setVisible(true)
        await vm.settle()
        #expect(vm.state.idleLocked == nil && !vm.state.checkDue)
        await time.advance(120 + UnlockViewModel.judgeStepSeconds, vm)
        #expect(vm.state.idleLocked != nil)
        #expect(vm.state.checkDue, "the password with the PIN")
        vm.setVisible(false)
    }

    @Test func aTapBeforeTheDeadlineSendsThePinOnly() async {
        vault.ownerCheck = okUntil(600)
        let vm = unlock()
        await vm.settle()
        vm.setPin(pin)
        await time.advance(599, vm)
        vm.submit()
        await vm.settle()
        #expect(vault.calls.contains("unlock") && !vault.calls.contains("unlockWithCheck"))
    }

    /// A tap just past the deadline, before the screen judged again: the password is asked for, and nothing is sent.
    @Test func aTapPastTheDeadlineAsksForThePasswordFirst() async {
        vault.ownerCheck = okUntil(600)
        let vm = unlock() // not shown: nothing judges again by itself
        await vm.settle()
        vm.setPin(pin)
        #expect(vm.state.submitAllowed)
        await time.advance(601, vm)
        #expect(!vm.state.checkDue)
        vm.submit()
        await vm.settle()
        #expect(vm.state.checkDue)
        #expect(!sentAnUnlock, "nothing sent")
        #expect(vm.state.pin.isEmpty, "the refused PIN does not stay in memory")
        vm.setPin(pin)
        vm.setPassword("correct horse")
        vm.submit()
        await vm.settle()
        #expect(vault.calls.contains("unlockWithCheck"), "now the unlock with the check")
        #expect(vault.ownerCheck?.deadline == time.t.addingTimeInterval(86_400), "the next deadline counts from the clock")
    }

    /// The same at the tap with only the idle lock's time passed (the deadline still ahead): and the screen says why.
    @Test func aTapPastTheIdleLockTimeAsksForThePasswordFirst() async {
        vault.ownerCheck = okUntil(86_400, idleLockAt: 120)
        let vm = unlock()
        await vm.settle()
        vm.setPin(pin)
        await time.advance(120, vm)
        vm.submit()
        await vm.settle()
        #expect(vm.state.checkDue && vm.state.idleLocked != nil, "why it locked")
        #expect(!sentAnUnlock)
    }

    /// A lock by the checks that came after the screen last judged: the tap asks for the password first.
    @Test func aTapAfterALockByTheChecksAsksForThePasswordFirst() async {
        let vm = unlock()
        await vm.settle()
        vm.setPin(pin)
        vault.lockedByOwnerCheck = true // not judged by the screen yet: no settle before the tap
        vm.submit()
        #expect(vm.state.checkDue && vm.state.lockedByOwnerCheck)
        await vm.settle()
        #expect(!sentAnUnlock)
    }

    /// (ANDROID-PLAN 0.1.95) A lock a read found, cause unknown: locked, but not "ten wrong checks", and no password asked.
    @Test func aLockOfUnknownCauseAsksForThePinOnly() async {
        vault.lockedByOwnerCheck = true
        vault.lockCauseUnknown = true
        let vm = unlock()
        await vm.settle()
        #expect(!vm.state.lockedByOwnerCheck && !vm.state.checkDue)
    }

    /// A second tap with no password after the ask: still nothing sent.
    @Test func aSecondTapWithoutThePasswordSendsNothing() async {
        vault.ownerCheck = okUntil(600)
        let vm = unlock()
        await vm.settle()
        vm.setPin(pin)
        await time.advance(600, vm)
        vm.submit()
        await vm.settle()
        #expect(vm.state.pin.isEmpty, "the refused PIN does not stay in memory")
        vm.setPin(pin)
        vm.submit()
        await vm.settle()
        #expect(!vm.state.submitAllowed)
        #expect(!sentAnUnlock)
    }

    /// A pending recovery: the PIN kept for its cancel. The check comes due before the cancel's tap: the password is asked
    /// for, nothing is sent, and the kept PIN stays for the next tap.
    @Test func aCancelTapPastTheCheckKeepsTheKeptPin() async {
        vault.unlockResults = [.recoveryPending]
        let vm = unlock()
        await vm.settle()
        vm.setPin(pin)
        vm.submit()
        await vm.settle()
        #expect(vm.state.recoveryPending && !vm.state.cancelPinNeeded && vm.state.cancelAllowed)
        let sent = vault.calls.count
        vault.lockedByOwnerCheck = true // not judged by the screen yet
        vm.cancelRecoveryAndUnlock()
        await vm.settle()
        #expect(vm.state.checkDue && vm.state.lockedByOwnerCheck)
        #expect(vault.calls.count == sent, "nothing sent")
        #expect(vm.state.pin == pin, "the kept PIN stays for the cancel")
    }

    /// The same with a PIN typed for the cancel: it goes, as any refused PIN.
    @Test func aCancelTapPastTheCheckDropsATypedPin() async {
        vault.unlockResults = [.recoveryPending]
        let vm = unlock()
        await vm.settle()
        vm.setPin(pin)
        vm.submit()
        await vm.settle()
        vm.setPin("")
        vm.setPin("11112222")
        #expect(vm.state.cancelPinNeeded && vm.state.cancelAllowed)
        let sent = vault.calls.count
        vault.lockedByOwnerCheck = true
        vm.cancelRecoveryAndUnlock()
        await vm.settle()
        #expect(vm.state.checkDue)
        #expect(vault.calls.count == sent, "nothing sent")
        #expect(vm.state.pin.isEmpty, "the typed PIN does not stay in memory")
    }

    /// The earlier keys' send carries the PIN alone either way: a check due at its tap asks for nothing more.
    @Test func theEarlierKeysTapIsNotJudgedAgain() async {
        vault.ownerCheck = okUntil(600)
        vault.earlierSecretOffered = true
        vault.unlockResults = [.failed(.deviceSecret, code: "device_secret")]
        let vm = unlock()
        await vm.settle()
        vm.setPin(pin)
        vm.submit()
        await vm.settle()
        #expect(vm.state.keysGone && vm.state.earlierSecret)
        await time.advance(601, vm)
        vm.setPin(pin)
        vm.submitEarlierSecret()
        await vm.settle()
        #expect(!vm.state.checkDue, "no password asked for")
        #expect(vault.calls.contains("unlockWithEarlierSecret"), "sent")
    }

    /// A password typed for a check that is no longer due does not stay.
    @Test func aCheckNoLongerDueDropsThePassword() async {
        vault.ownerCheck = okUntil(600)
        let vm = unlock()
        await vm.settle()
        await time.advance(601, vm)
        vm.setPin(pin)
        vm.submit()
        await vm.settle()
        #expect(vm.state.checkDue)
        vm.setPassword("correct horse")
        vault.ownerCheck = okUntil(601 + 86_400)
        await vm.settle()
        #expect(!vm.state.checkDue && vm.state.password.isEmpty)
    }

    @Test func theNextJudgementIsTheEarlierTimeStillAhead() {
        let now = UnlockWallClock.start
        func at(_ s: Double) -> Date { now.addingTimeInterval(s) }
        func view(_ d: Double, _ idle: Double? = nil) -> OwnerCheckView {
            OwnerCheckView(state: .ok, deadline: at(d), idleLockAt: idle.map(at))
        }
        #expect(UnlockViewModel.nextJudgement(nil, after: now) == nil)
        #expect(UnlockViewModel.nextJudgement(view(-1), after: now) == nil)
        #expect(UnlockViewModel.nextJudgement(view(5, 9), after: now) == at(5))
        #expect(UnlockViewModel.nextJudgement(view(-5, 9), after: now) == at(9))
        #expect(UnlockViewModel.nextJudgement(view(0), after: now) == nil, "a deadline now is not ahead")
    }
}
