import Foundation
import Testing
import VettIDData
import VettIDDataTesting
@testable import VettIDOnboarding

/// The unlock screen's way back to release N (IOS-PLAN §4.3 point 3), the "being deleted" screen's Check again and the
/// one-time notice on the welcome screen (IOS-PLAN §4.2).
@MainActor
@Suite struct DeletingAndReturnTests {
    let vault = FakeVaultRepository(.locked)

    static func move(failed: Bool) -> UnconfirmedMove {
        UnconfirmedMove(
            from: ReleaseView(number: 3, pcr0: String(repeating: "aa", count: 48), status: "", endsAt: nil, notes: ""),
            to: ReleaseView(number: 4, pcr0: String(repeating: "a4", count: 48), status: "", endsAt: nil, notes: ""),
            failed: failed
        )
    }

    func unlockModel() async -> UnlockViewModel {
        let vm = UnlockViewModel(vault: vault, account: vault)
        await vm.settle()
        return vm
    }

    /// Offered only with the marker and its `failed`; without either, the question does not even open.
    @Test func returnIsOfferedOnlyAfterAFailedUnlockOnTheNewRelease() async {
        let vm = await unlockModel()
        #expect(!vm.state.returnOffered)
        vm.askReturn()
        #expect(!vm.state.returnConfirm)
        vault.unconfirmedMove = Self.move(failed: false)
        await vm.settle()
        #expect(!vm.state.returnOffered)
        vault.unconfirmedMove = Self.move(failed: true)
        await vm.settle()
        #expect(vm.state.returnOffered)
        vault.unconfirmedMove = nil
        await vm.settle()
        #expect(!vm.state.returnOffered, "cleared with the marker")
    }

    /// The PIN goes to release N only on the confirmed tap: the unlock screen's PIN when typed, else the keypad asks first.
    @Test func thePinGoesToReleaseNOnlyOnTheTap() async {
        vault.unconfirmedMove = Self.move(failed: true)
        let vm = await unlockModel()
        vm.askReturn()
        #expect(vm.state.returnConfirm && vault.returnPins.isEmpty)
        vm.dismissReturn()
        #expect(!vm.state.returnConfirm && vault.returnPins.isEmpty)
        // A plain unlock never goes back.
        vm.setPin("402817")
        vm.submit()
        await vm.settle()
        #expect(vault.returnPins.isEmpty && vault.calls.contains("unlock"))
        // Confirmed with the PIN typed: it goes to the way back.
        vm.askReturn()
        vm.setPin("402817")
        vm.confirmReturn()
        #expect(vault.returnPins == ["402817"] && vm.state.pin.isEmpty)
        // Confirmed without a PIN: the keypad asks for it, and the primary action sends it to the way back.
        vm.askReturn()
        vm.confirmReturn()
        #expect(vm.state.returnAsksPin && vault.returnPins.count == 1)
        vm.setPin("402817")
        vm.submit()
        await vm.settle()
        #expect(vault.returnPins.count == 2 && !vm.state.returnAsksPin)
    }

    /// The way back waits while the owner check gates it (due, held, or locked after ten checks), as the vault's release
    /// update refuses it then: no confirmation, nothing sent, the PIN and password dropped. Only the idle lock (release L)
    /// does not gate it: the return then starts with the PIN alone.
    @Test func theWayBackWaitsForTheCheck() async {
        vault.unconfirmedMove = Self.move(failed: true)
        let vm = await unlockModel()
        vm.ownerCheck(due: true, lockedByChecks: false)
        #expect(vm.state.returnGated && vm.state.checkDue)
        vm.askReturn()
        #expect(!vm.state.returnConfirm)
        vm.setPin("402817")
        vm.setPassword("pw")
        vm.confirmReturn()
        #expect(vault.returnPins.isEmpty && vm.state.pin.isEmpty && vm.state.password.isEmpty && !vm.state.returnAsksPin)
        vm.ownerCheck(due: false, lockedByChecks: true)
        #expect(vm.state.returnGated)

        vm.ownerCheck(due: false, lockedByChecks: false, idleLocked: IdleLocked(afterSeconds: 3600))
        #expect(!vm.state.returnGated && vm.state.checkDue)
        vm.askReturn()
        #expect(vm.state.returnConfirm)
        vm.setPin("402817")
        vm.setPassword("pw")
        vm.confirmReturn()
        #expect(vault.returnPins == ["402817"] && vm.state.password.isEmpty, "the PIN only; the password does not stay")

        // The check comes due while the return's keypad is asking: the keypad closes, and its PIN is never sent.
        vm.askReturn()
        vm.confirmReturn()
        #expect(vm.state.returnAsksPin)
        vm.ownerCheck(due: true, lockedByChecks: false)
        #expect(!vm.state.returnAsksPin && !vm.state.returnConfirm)
        vm.setPin("402817")
        vm.confirmReturn()
        #expect(vault.returnPins.count == 1 && !vault.calls.contains("unlock"), "gated: nothing sent, neither the way back nor an unlock")
        // The primary action with the keypad's PIN and no password: neither the way back nor a PIN-only unlock.
        vm.setPin("402817")
        vm.submit()
        await vm.settle()
        #expect(vault.returnPins.count == 1, "no way back while gated")
        #expect(!vault.calls.contains("unlock"), "no unlock without the password while the check is due")
        #expect(vm.state.pin.isEmpty, "the refused submit keeps no PIN")
    }

    /// A return the manager refuses reads the gate again: when the check came due since the last read, the notice says
    /// the check comes first; otherwise the move's notice says it failed (kept there when the keypad closes), until the
    /// way back is asked again.
    @Test func aRefusedReturnReadsTheGateAgain() async {
        vault.unconfirmedMove = Self.move(failed: true)
        vault.returnStarts = false
        let vm = UnlockViewModel(vault: vault, account: vault, ownerCheck: vault)
        await vm.settle()
        #expect(vm.state.returnOffered && !vm.state.returnGated)
        vm.askReturn()
        vm.setPin("402817")
        vm.confirmReturn()
        #expect(vault.returnPins.count == 1 && vm.state.returnRefused != nil && vm.state.message == nil, "not gated: in the move's notice")
        vm.askReturn()
        #expect(vm.state.returnRefused == nil, "asked again: the refusal goes")
        vm.dismissReturn()

        // The check came due since the last read (every 15 s): the notice, never a failure.
        vault.ownerCheck = OwnerCheckView(state: .ok, deadline: Date().addingTimeInterval(-60))
        vm.askReturn()
        vm.setPin("402817")
        vm.confirmReturn()
        #expect(vault.returnPins.count == 2)
        #expect(vm.state.returnGated && vm.state.checkDue && vm.state.message == nil && !vm.state.returnAsksPin)
        #expect(vm.state.returnRefused == nil, "gated: the check-first text, not a refusal")
        #expect(!vault.calls.contains("unlock"))
    }

    /// The refusal goes when the check gates the way back, and with an unlock: an old refusal never comes back by itself.
    @Test func aRefusalGoesWithTheGateAndTheUnlock() async {
        vault.unconfirmedMove = Self.move(failed: true)
        vault.returnStarts = false
        let vm = UnlockViewModel(vault: vault, account: vault, ownerCheck: vault)
        await vm.settle()
        vm.askReturn()
        vm.setPin("402817")
        vm.confirmReturn()
        #expect(vm.state.returnRefused != nil)
        vm.ownerCheck(due: true, lockedByChecks: false)
        vm.ownerCheck(due: false, lockedByChecks: false)
        #expect(vm.state.returnRefused == nil, "the gate on and off again: no old refusal")

        vm.askReturn()
        vm.setPin("402817")
        vm.confirmReturn()
        #expect(vm.state.returnRefused != nil)
        vm.setPin("402817")
        vm.submit()
        await vm.settle()
        #expect(vault.calls.contains("unlock") && vm.state.returnRefused == nil, "unlocked: the refusal goes")
    }

    /// Check again: "not finished yet" while listed, the unreachable text, nothing once gone; the bound's state followed.
    @Test func checkAgainSaysWhatItFound() async {
        vault.deletion = VaultDeletion(since: Date(), until: Date())
        vault.deletionReads = [.listed, .unreachable, .gone]
        let vm = VaultDeletingViewModel(account: vault)
        #expect(!vm.state.slow)
        vault.deletion?.slow = true
        #expect(await eventually { vm.state.slow }, "the bound is reached")
        #expect(vm.state.slow)
        vm.checkAgain()
        vm.checkAgain()
        await vm.settle()
        #expect(vm.state.note == .still && vault.calls.filter { $0 == "checkDeletionAgain" }.count == 1)
        vm.checkAgain()
        await vm.settle()
        #expect(vm.state.note == .unreachable)
        vm.checkAgain()
        await vm.settle()
        #expect(vm.state.note == nil && !vm.state.checking)
    }

    /// Nothing unconfirmed or unreachable erases; the clock's note adds its hint; the texts are Android's.
    @Test func anUnconfirmedAnswerNeverErases() async {
        vault.deletion = VaultDeletion(since: Date(), until: Date(), slow: true)
        vault.deletionReads = [.unreachable, .unconfirmed, .unconfirmedClock]
        let vm = VaultDeletingViewModel(account: vault)
        #expect(await eventually { vm.state.slow }, "the bound is reached")
        for note in [DeletionCheckNote.unreachable, .cannotConfirm, .cannotConfirmClock] {
            vm.checkAgain()
            await vm.settle()
            #expect(vm.state.note == note)
        }
        #expect(vault.calls.allSatisfy { $0 != "eraseThisPhone" })
    }

    /// "Remove from this phone": not before the bound; asked, dismissed (no erase), then confirmed (one erase).
    @Test func aConfirmedRemovalAfterTheBoundErases() async {
        vault.deletion = VaultDeletion(since: Date(), until: Date())
        let vm = VaultDeletingViewModel(account: vault)
        vm.askRemove()
        vm.confirmRemove()
        await vm.settleRemoval()
        #expect(!vm.state.removeConfirm && vault.calls.allSatisfy { $0 != "eraseThisPhone" }, "not offered before the bound")
        vault.deletion?.slow = true
        #expect(await eventually { vm.state.slow }, "the bound is reached")
        vm.askRemove()
        #expect(vm.state.removeConfirm)
        vm.dismissRemove()
        await vm.settleRemoval()
        #expect(!vm.state.removeConfirm && vault.calls.allSatisfy { $0 != "eraseThisPhone" })
        vm.askRemove()
        vm.confirmRemove()
        await vm.settleRemoval()
        #expect(vault.calls.filter { $0 == "eraseThisPhone" }.count == 1 && !vm.state.removing && !vm.state.removeConfirm)
    }

    /// The notice on the welcome screen, once: kept through the welcome's reset, gone when seen.
    @Test func theDeletedNoticeShowsOnce() async {
        let account = FakeVaultRepository(.signedOut)
        account.vaultDeletedNotice = true
        let vm = OnboardingViewModel(account: account, vault: account, inbox: SetupLinkInbox())
        #expect(await eventually { vm.state.deletedNotice })
        vm.dismissDeletedNotice()
        #expect(!vm.state.deletedNotice && !account.vaultDeletedNotice)
    }

    /// (§11.14.10 rule 5) A move waited for in the background that ended without completing is told on the welcome screen
    /// until it is seen.
    @Test func theTransferEndNoticeShowsUntilSeen() async {
        let account = FakeVaultRepository(.signedOut)
        account.transferEnd = .declined
        let vm = OnboardingViewModel(account: account, vault: account, inbox: SetupLinkInbox())
        #expect(await eventually { vm.state.transferEnd == .declined })
        vm.dismissTransferEnd()
        #expect(vm.state.transferEnd == nil && account.transferEnd == nil)
    }

    /// The keypad's question for the way back has a way out ("Not now"), and a PIN handed over while it may not be sent
    /// (a backoff runs) keeps the question rather than vanishing without a word.
    @Test func theKeypadsQuestionHasAWayOut() async {
        vault.unconfirmedMove = Self.move(failed: true)
        vault.unlockResults = [.backoff(retryAfterSeconds: 30)]
        let vm = UnlockViewModel(vault: vault, account: vault, tick: { try await Task.sleep(for: .seconds(3600)) })
        await vm.settle()
        vm.askReturn()
        vm.confirmReturn()
        #expect(vm.state.returnAsksPin)
        vm.cancelReturn()
        #expect(!vm.state.returnAsksPin && vault.returnPins.isEmpty)
        // A backoff starts; the way back confirmed with a PIN then keeps asking, with the countdown shown.
        vm.setPin("402817")
        vm.submit()
        await vm.settle()
        #expect(vm.state.waitSeconds > 0)
        vm.askReturn()
        vm.setPin("402817")
        vm.confirmReturn()
        #expect(vm.state.returnAsksPin && vault.returnPins.isEmpty && vm.state.pin.isEmpty)
    }

    /// A way back refused before anything was sent says its own local cause, not a service that is busy.
    @Test func aRefusedWayBackSaysWhy() async {
        vault.unconfirmedMove = Self.move(failed: true)
        vault.returnStarts = false
        for why in [ReturnRefusal.updateRunning, .ownerCheckFirst, .changeHeld, .nothingToReturnTo] {
            vault.returnRefusal = why
            let vm = UnlockViewModel(vault: vault, account: vault, tick: { try await Task.sleep(for: .seconds(3600)) })
            await vm.settle()
            vm.askReturn()
            vm.setPin("402817")
            vm.confirmReturn()
            #expect(vm.state.returnRefused == why && vm.state.message == nil, "\(why)")
        }
    }
}
