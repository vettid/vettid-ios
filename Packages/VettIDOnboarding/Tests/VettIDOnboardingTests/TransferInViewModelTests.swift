import Foundation
import Testing
import VettIDCrypto
import VettIDData
import VettIDDataTesting
@testable import VettIDOnboarding

/// The new phone's side of a direct transfer (VAULT-MESSAGING §6.7.1). Mirrors vettid-android `TransferInViewModelTest`,
/// test for test, on a virtual clock.
@MainActor
@Suite struct TransferInViewModelTests {
    let vault = FakeVaultRepository(.setup(.vaultElsewhere))
    let clock = VirtualTime()

    func model() -> TransferInViewModel {
        TransferInViewModel(move: vault, vault: vault, now: clock.now, sleep: clock.sleep)
    }

    /// A transfer code (or another kind of code) valid for [seconds] more at the virtual time.
    func qr(_ kind: InviteKind = .app, seconds: Int64 = 600) throws -> String {
        let exp = UInt64(clock.now().timeIntervalSince1970) + UInt64(max(seconds, 0))
        let q = InviteQr(
            kind: kind, relay: "https://relay.vettid.test", claimID: "abcdefghijklmnopqrstuvwxyz",
            hash: [UInt8](repeating: 1, count: 32), key: [UInt8](repeating: 2, count: 32), exp: exp
        )
        return try #require(String(bytes: try q.marshal(), encoding: .utf8))
    }

    @Test func scanCompareApproveDone() async throws {
        let vm = model()
        vm.scan()
        let code = try qr()
        vm.scanned(code)
        await clock.runCurrent()
        #expect(await eventually { vault.lastTransferCode == code && vm.state.step == .compare && vm.state.sas == "042817" })
        #expect((650...660).contains(vm.state.secondsLeft) && !vm.state.busy)
        vault.transferApproval.complete()
        await clock.advance(seconds: 2)
        #expect(vm.state.step == .done && vm.state.sas == nil)
        #expect(vault.phase == .setup(.finishing))
        vm.finish()
        await vm.settle()
        #expect(vault.phase == .unlocked)
    }

    /// The countdown to the end of the approval window runs on the clock.
    @Test func theApprovalCountdownRunsOnTheClock() async throws {
        let vm = model()
        vm.scan()
        vm.scanned(try qr())
        await clock.runCurrent()
        #expect(vm.state.secondsLeft == 660)
        await clock.advance(seconds: 90)
        #expect(vm.state.secondsLeft == 570 && vm.state.step == .compare && !vm.state.checking)
    }

    /// (§11.14.10 rule 5) From the end of the vault's 10 minutes, counted from the stored start of the `hs.init`, the
    /// transfer is not abandoned: no Cancel, and Back only leaves the screen.
    @Test func noAbandonFromTheVaultsTenMinutes() async throws {
        let vm = model()
        vault.transferStartedAt = clock.now().addingTimeInterval(-30)
        vm.scan()
        vm.scanned(try qr())
        await clock.runCurrent()
        #expect(vm.state.secondsLeft == 630 && !vm.state.closing, "counted from the stored start")
        // The repository says it, as the real one does from the stored start + 10 minutes.
        vault.abandonClosed = true
        await clock.advance(seconds: 570)
        // From the end of the vault's 10 minutes the code goes and the screen checks.
        #expect(vm.state.closing && vm.state.checking)
        vm.cancel()
        #expect(vm.back(), "Back stays on the screen")
        await vm.settle()
        #expect(vm.state.step == .compare && !vault.calls.contains("abandonTransferIn"))
    }

    /// A start adopted with its real start unknown (§11.14.10 rule 5): no Cancel from the start, yet the comparison code and
    /// its countdown show until the old phone can no longer approve; then the check.
    @Test func anAdoptedStartShowsTheCodeWithoutCancel() async throws {
        let vm = model()
        vm.scan()
        vm.scanned(try qr())
        await clock.runCurrent()
        vault.abandonClosed = true
        vault.checksTransfer = false
        await clock.advance(seconds: 1)
        #expect(vm.state.closing && !vm.state.checking && vm.state.sas != nil && vm.closesNow)
        vm.cancel()
        await vm.settle()
        #expect(vm.state.step == .compare && vm.state.sas != nil && !vault.calls.contains("abandonTransferIn"))
        vault.checksTransfer = true
        await clock.advance(seconds: 1)
        #expect(vm.state.closing && vm.state.checking)
    }

    /// The repository decides, not the ticker's last second: no abandon even before the ticker shows it.
    @Test func noAbandonFromTheVaultsTenMinutesBeforeTheTickerTicks() async throws {
        let vm = model()
        vm.scan()
        vm.scanned(try qr())
        await clock.runCurrent()
        #expect(!vm.state.closing)
        vault.abandonClosed = true
        vm.cancel()
        #expect(vm.back(), "Back stays on the screen")
        await vm.settle()
        #expect(vm.state.step == .compare && !vault.calls.contains("abandonTransferIn"))
    }

    /// The screen checks when the repository says the abandon is closed, to the second (not from its own rounded count):
    /// Checking and Back always agree.
    @Test func theScreenChecksWhenTheRepositorySays() async throws {
        let vm = model()
        vm.scan()
        vm.scanned(try qr())
        await clock.runCurrent()
        vault.abandonClosed = true
        await clock.advance(seconds: 1)
        #expect(vm.state.secondsLeft > 60 && vm.state.closing && vm.state.checking && vm.closesNow)
    }

    /// (§11.14.10 rule 5) A transfer whose session ended in the window has its own step, never "timed out".
    @Test func anEndedSessionHasItsOwnStep() async throws {
        let vm = model()
        vm.scan()
        vm.scanned(try qr())
        await clock.runCurrent()
        vault.transferApproval.fail(VaultFailure(.other, code: VaultManager.codeTransferSessionEnded))
        await vm.settle()
        #expect(vm.state.step == .stopped && vm.state.sas == nil)
    }

    /// (§11.14.10 rule 5) Past the deadline the old phone can no longer approve: while the vault is checked for an approval
    /// that came in time, the screen says so instead of counting "0:00 left" beside the code.
    @Test func pastTheDeadlineTheScreenChecksInsteadOfCounting() async throws {
        let vm = model()
        vm.scan()
        vm.scanned(try qr())
        await clock.runCurrent()
        #expect(!vm.state.checking)
        vault.abandonClosed = true
        await clock.advance(seconds: 660)
        #expect(vm.state.secondsLeft == 0 && vm.state.checking && vm.state.step == .compare)
        // No abandon now: Cancel is gone, and asking for it changes nothing.
        vm.cancel()
        #expect(vm.state.checking && vm.state.step == .compare)
    }

    /// Release R: the phone key made for the transfer is known to the screen ("Finish the move" follows).
    @Test func aPhoneKeyMadeForTheTransferIsReported() async throws {
        vault.phoneSecret = true
        let vm = model()
        vm.scan()
        vm.scanned(try qr())
        await clock.runCurrent()
        vault.transferApproval.complete()
        await clock.advance(seconds: 2)
        #expect(vm.state.step == .done && vm.state.phoneSecret)
    }

    /// (§6.7.1) A paired transfer that cannot complete for want of a `user_guid` (the unlock's `no_user_guid`) stopped on this
    /// phone.
    @Test func aTransferWithoutAUserGuidStopped() async throws {
        vault.fail["awaitTransferIn"] = FakeVaultRepository.failure(.notSupported, code: UnlockAttempt.codeNoUserGuid)
        let vm = model()
        vm.scan()
        vm.scanned(try qr())
        await clock.runCurrent()
        #expect(await eventually { vm.state.step == .stopped }, "\(vm.state.step)")
    }

    @Test func rejectedOnTheOldPhone() async throws {
        let vm = model()
        vm.scan()
        vm.scanned(try qr())
        await clock.runCurrent()
        vault.transferApproval.fail(FakeVaultRepository.failure(.rejected, code: "rejected"))
        await clock.advance(seconds: 2)
        #expect(vm.state.step == .rejected && vm.state.sas == nil)
        vm.again()
        #expect(vm.state.step == .scan)
    }

    @Test func timesOutAfterTheWindow() async throws {
        let vm = model()
        vm.paste()
        vm.setInput(try qr())
        vm.submitInput()
        await clock.runCurrent()
        vault.transferApproval.fail(FakeVaultRepository.failure(.noResponse))
        await clock.advance(seconds: 2)
        #expect(vm.state.step == .timedOut)
    }

    @Test func otherCodesAreRefusedBeforeAnythingIsSent() async throws {
        let vm = model()
        vm.scan()
        vm.scanned(try qr(.connection))
        #expect(vm.state.inputProblem == .inviteInvalid)
        vm.scanned("hello")
        #expect(vm.state.inputProblem == .inviteInvalid)
        vm.scanned(try qr(seconds: 0))
        #expect(vm.state.inputProblem == .inviteExpired)
        #expect(!vault.calls.contains("transferIn") && vm.state.step == .scan)
        // Typing again takes the problem away.
        vm.setInput("x")
        #expect(vm.state.inputProblem == nil)
    }

    /// (VAULT-MESSAGING 0.88.4 §11.14.10 rule 5) The open transfer's own code, expired by now, is not refused as expired:
    /// it goes to the repository, which gives the move back.
    @Test func theOpenTransfersExpiredCodeGoesBackToTheMove() async throws {
        let vm = model()
        vm.scan()
        let code = try qr(seconds: 0)
        vault.openTransferCodes = [code]
        vm.scanned(code)
        await clock.runCurrent()
        #expect(await eventually { vault.lastTransferCode == code && vm.state.step == .compare && vm.state.sas == "042817" })
        #expect(vm.state.inputProblem == nil)
    }

    /// Its wait for the `hs.resp` ending on the screen's side never abandons the transfer: this scan did not start it.
    @Test func theOpenTransfersCodeNeverAbandonsIt() async throws {
        let hs = TestDeferred<String>()
        vault.transferHsResp = hs
        let vm = model()
        vm.scan()
        let code = try qr()
        vault.openTransferCodes = [code]
        vault.transferStartedAt = clock.now().addingTimeInterval(-30)
        vm.scanned(code)
        await clock.advance(seconds: 61)
        #expect(vm.state.step == .notAnswered && !vault.calls.contains("abandonTransferIn"))
    }

    /// Decided by what the repository did, not by what the screen thought before: a scan it handled as a new one (it
    /// wrote a new start) is abandoned as any other when its `hs.resp` never comes.
    @Test func aScanTheRepositoryStartedAfreshIsAbandonedAsAnyOther() async throws {
        let hs = TestDeferred<String>()
        vault.transferHsResp = hs
        let vm = model()
        vm.scan()
        let code = try qr()
        vault.openTransferCodes = [code]
        vault.transferStartedAt = clock.now().addingTimeInterval(-30)
        vault.transferInStartsAt = clock.now()
        vm.scanned(code)
        await clock.advance(seconds: 61)
        #expect(vm.state.step == .notAnswered && vault.calls.contains("abandonTransferIn"))
    }

    /// Decided by the stored start alone: a scan the repository gave the open transfer back to (the start unchanged) is
    /// never abandoned, whatever the screen thought of the code before.
    @Test func aScanGivenTheOpenTransferBackIsNeverAbandoned() async throws {
        let hs = TestDeferred<String>()
        vault.transferHsResp = hs
        let vm = model()
        vm.scan()
        vault.openTransferCodes = []
        vault.transferStartedAt = clock.now().addingTimeInterval(-30)
        vault.transferInStartsAt = nil
        vm.scanned(try qr())
        await clock.advance(seconds: 61)
        #expect(vm.state.step == .notAnswered && !vault.calls.contains("abandonTransferIn"))
    }

    @Test func aPastedCodeIsCheckedTheSameWay() async throws {
        let vm = model()
        vm.paste()
        vm.setInput(try qr(.desktop))
        vm.submitInput()
        #expect(vm.state.inputProblem == .inviteInvalid && vm.state.step == .paste && !vault.calls.contains("transferIn"))
        vm.setInput("  \(try qr())\n")
        vm.submitInput()
        await clock.runCurrent()
        #expect(await eventually { vm.state.step == .compare })
    }

    @Test func cancellingDropsTheHandshake() async throws {
        let vm = model()
        vm.scan()
        vm.scanned(try qr())
        await clock.runCurrent()
        #expect(vm.back())
        #expect(vm.state.confirmCancel && vm.state.step == .compare && !vault.calls.contains("abandonTransferIn"), "asks first")
        vm.confirmCancel()
        await vm.settle()
        #expect(vault.calls.contains("abandonTransferIn") && vm.state.step == .intro)
        #expect(!vm.back())
    }

    /// §6.7.1 step 2 (0.10.6): a dropped hs.init is never answered; the new phone stops after 60 s.
    @Test func noHsRespWithin60SecondsSaysWhyAndOffersANewCode() async throws {
        let hs = TestDeferred<String>()
        vault.transferHsResp = hs
        let vm = model()
        vm.scan()
        vm.scanned(try qr())
        await clock.advance(seconds: 59)
        #expect(vm.state.step == .connecting && vm.state.busy && !vault.calls.contains("abandonTransferIn"))
        await clock.advance(seconds: 2)
        #expect(vm.state.step == .notAnswered && !vm.state.busy)
        #expect(vault.calls.contains("abandonTransferIn") && !vault.calls.contains("awaitTransferIn"))
        // A late hs.resp changes nothing: the wait was cancelled.
        hs.complete("042817")
        await clock.runCurrent()
        #expect(vm.state.step == .notAnswered)
        vm.again()
        #expect(vm.state.step == .scan)
    }

    @Test func theRepositorysOwnHsRespTimeoutSaysTheSame() async throws {
        vault.fail["transferIn"] = FakeVaultRepository.failure(.noResponse, code: MoveCodes.hsUnanswered)
        let vm = model()
        vm.scan()
        vm.scanned(try qr())
        await clock.runCurrent()
        #expect(await eventually { vm.state.step == .notAnswered && !vm.state.busy })
    }

    @Test func anHsRespWithin60SecondsShowsTheCode() async throws {
        let hs = TestDeferred<String>()
        vault.transferHsResp = hs
        let vm = model()
        vm.scan()
        vm.scanned(try qr())
        await clock.advance(seconds: 45)
        hs.complete("042817")
        await clock.runCurrent()
        #expect(await eventually { vm.state.step == .compare && vm.state.sas == "042817" })
        // The window counts from the hs.init's answer, not from the 60 seconds' end.
        await clock.advance(seconds: 30)
        #expect(vm.state.step == .compare)
    }

    @Test func aFailureToConnectReturnsToTheCode() async throws {
        vault.fail["transferIn"] = FakeVaultRepository.failure(.noResponse)
        let vm = model()
        vm.scan()
        vm.scanned(try qr())
        await clock.runCurrent()
        #expect(await eventually { vm.state.step == .scan && vm.state.error == .noResponse && !vm.state.busy })
    }

    /// The vault's own refusal of the code (`invite_invalid` after it parsed here) goes back to the code with the problem.
    @Test func aCodeTheVaultRefusesReturnsToTheCodeWithTheProblem() async throws {
        vault.fail["transferIn"] = FakeVaultRepository.failure(.inviteExpired, code: "expired")
        let vm = model()
        vm.paste()
        vm.setInput(try qr())
        vm.submitInput()
        await clock.runCurrent()
        #expect(await eventually { vm.state.step == .paste && vm.state.inputProblem == .inviteExpired && vm.state.error == nil })
    }

    /// Any other failure after the SAS goes back to the start with its kind and code.
    @Test func anotherFailureWhileWaitingReturnsToTheStart() async throws {
        let vm = model()
        vm.scan()
        vm.scanned(try qr())
        await clock.runCurrent()
        vault.transferApproval.fail(FakeVaultRepository.failure(.vaultUnavailable, code: "down"))
        await clock.advance(seconds: 2)
        #expect(vm.state.step == .intro && vm.state.error == .vaultUnavailable && vm.state.errorCode == "down" && vm.state.sas == nil)
    }

    /// While the relay holds this phone's pairing message for a quota, the comparison step says so; it clears when the relay
    /// takes the message, and is never set outside the comparison step.
    @Test func theRelayBusyNoticeFollowsTheHeldMessage() async throws {
        let vm = model()
        vm.scan()
        vm.scanned(try qr())
        await clock.runCurrent()
        #expect(await eventually { vm.state.step == .compare && !vm.state.relayBusy })
        vault.relayBusy.send(true)
        #expect(await eventually { vm.state.relayBusy })
        vault.relayBusy.send(false)
        #expect(await eventually { !vm.state.relayBusy })
        vault.relayBusy.send(true)
        #expect(await eventually { vm.state.relayBusy })
        vault.transferApproval.complete()
        await clock.advance(seconds: 2)
        #expect(vm.state.step == .done && !vm.state.relayBusy)
        #expect(await eventually { vault.relayBusy.subscriberCount == 0 }, "the observer ended with the wait")
        vault.relayBusy.send(true)
        await clock.advance(seconds: 1)
        #expect(!vm.state.relayBusy)
    }

    /// A failure of the wait clears the notice.
    @Test func aFailureClearsTheRelayBusyNotice() async throws {
        let vm = model()
        vm.scan()
        vm.scanned(try qr())
        await clock.runCurrent()
        vault.relayBusy.send(true)
        #expect(await eventually { vm.state.relayBusy })
        vault.transferApproval.fail(FakeVaultRepository.failure(.rejected, code: "rejected"))
        await clock.advance(seconds: 2)
        #expect(vm.state.step == .rejected && !vm.state.relayBusy)
    }

    /// The code is replaced by the check after the deadline, and the notice with it.
    @Test func theCheckAfterTheDeadlineClearsTheRelayBusyNotice() async throws {
        let vm = model()
        vm.scan()
        vm.scanned(try qr())
        await clock.runCurrent()
        vault.relayBusy.send(true)
        #expect(await eventually { vm.state.relayBusy })
        vault.abandonClosed = true
        await clock.advance(seconds: 660)
        #expect(vm.state.checking && !vm.state.relayBusy)
        vault.relayBusy.send(false)
        vault.relayBusy.send(true) // a late hold is not shown over the check
        await clock.advance(seconds: 1)
        #expect(!vm.state.relayBusy)
    }

    struct Odd: Error {}

    /// Swift cannot interrupt an await: a SAS that arrives in the same instant as `cancel()` changes nothing.
    @Test func aSasThatReturnsAfterCancelDoesNotShowTheCompareStep() async throws {
        let hs = TestDeferred<String>()
        vault.transferHsResp = hs
        let vm = model()
        vm.scan()
        vm.scanned(try qr())
        await clock.runCurrent()
        hs.complete("042817")
        vm.cancel() // before the model's task can run again
        await clock.advance(seconds: 2)
        #expect(vm.state.step == .intro && vm.state.sas == nil && vm.state.secondsLeft == 0)
        #expect(!vault.calls.contains("awaitTransferIn"))
    }

    @Test func anApprovalThatReturnsAfterCancelDoesNotMoveToDone() async throws {
        let vm = model()
        vm.scan()
        vm.scanned(try qr())
        await clock.runCurrent()
        vault.transferApproval.complete()
        // The fake's approval pairs at once; the read after the abandon says the phone is not paired.
        let v = vault
        vault.refreshEffect = { v.phase = .setup(.vaultElsewhere) }
        vm.back() // asks
        vm.confirmCancel()
        await clock.advance(seconds: 2)
        #expect(await eventually { vm.state.step == .intro && vm.state.sas == nil })
    }

    @Test func aFailureThatReturnsAfterCancelChangesNothing() async throws {
        let vm = model()
        vm.scan()
        vm.scanned(try qr())
        await clock.runCurrent()
        vault.transferApproval.fail(FakeVaultRepository.failure(.rejected, code: "rejected"))
        vm.cancel()
        vm.confirmCancel()
        await clock.advance(seconds: 2)
        #expect(await eventually { vm.state.step == .intro })
    }

    /// An error that is not a vault failure ends the step with "other": the screen never freezes.
    @Test func anotherErrorWhileConnectingReturnsToTheCode() async throws {
        let hs = TestDeferred<String>()
        vault.transferHsResp = hs
        let vm = model()
        vm.scan()
        vm.scanned(try qr())
        await clock.runCurrent()
        hs.fail(Odd())
        await clock.runCurrent()
        #expect(await eventually { vm.state.step == .scan && vm.state.error == .other && !vm.state.busy })
    }

    @Test func anotherErrorWhileWaitingForTheApprovalReturnsToTheStart() async throws {
        let vm = model()
        vm.scan()
        vm.scanned(try qr())
        await clock.runCurrent()
        vault.transferApproval.fail(Odd())
        await clock.advance(seconds: 2)
        #expect(vm.state.step == .intro && vm.state.error == .other && vm.state.sas == nil)
    }

    /// A dropped model deinits although its tasks wait: they hold it weakly.
    @Test func aDroppedModelDeinitsWhileItsTasksWait() async throws {
        weak var weakModel: TransferInViewModel?
        do {
            let vm = model()
            weakModel = vm
            vm.scan()
            vm.scanned(try qr())
            await clock.runCurrent()
            #expect(await eventually { vm.state.step == .compare })
        }
        await clock.advance(seconds: 3)
        #expect(weakModel == nil)
    }

    @Test func theStateNamesNoCodeOrSas() async throws {
        let vm = model()
        vm.scan()
        vm.scanned(try qr())
        await clock.runCurrent()
        vm.setInput("secret-looking-text")
        #expect(!"\(vm.state)".contains("042817") && !"\(vm.state)".contains("secret-looking-text"))
    }
}
