import Foundation
import Testing
import VettIDCrypto
import VettIDData
import VettIDDataTesting
@testable import VettIDOnboarding

/// ANDROID-PLAN 0.1.141 "Back while the transfer waits" and 0.1.142 "A different code while the transfer waits": before minute 10
/// of a transfer to this phone, Back and the comparison's Cancel ask "Cancel the move?" first, a different code asks it too, and
/// nothing is abandoned until the member confirms. Mirrors vettid-android `TransferInWhileWaitingTest`, on a virtual clock.
@MainActor
@Suite struct TransferBackConfirmTests {
    let vault = FakeVaultRepository(.setup(.transferWaiting))
    let clock = VirtualTime()

    /// A transfer that waits since [ago] seconds before the test's start, whose abandon drops it.
    func startWaiting(ago: TimeInterval = 30) -> Date {
        let started = clock.now().addingTimeInterval(-ago)
        vault.waitingTransfer = .waiting(sas: "553190", startedAt: started)
        vault.transferStartedAt = started
        let v = vault
        vault.abandonEffect = {
            v.waitingTransfer = nil
            v.transferStartedAt = nil
        }
        return started
    }

    func model() -> TransferInViewModel {
        TransferInViewModel(move: vault, vault: vault, now: clock.now, sleep: clock.sleep)
    }

    /// The screen on the waiting transfer's code (taken up as it opens).
    func waitingScreen(ago: TimeInterval = 30) async -> TransferInViewModel {
        _ = startWaiting(ago: ago)
        let vm = model()
        await clock.runCurrent()
        #expect(await eventually { vm.state.step == .compare })
        return vm
    }

    /// A screen at the scan step (the member went on before the read-back) while a transfer waits.
    func scanScreen(ago: TimeInterval = 30) async -> (TransferInViewModel, Date) {
        let vm = model()
        await vm.settle()
        let started = startWaiting(ago: ago)
        vm.scan()
        return (vm, started)
    }

    func qr(seconds: Int64 = 600) throws -> String {
        let q = InviteQr(
            kind: .app, relay: "https://relay.vettid.test", claimID: "abcdefghijklmnopqrstuvwxyz",
            hash: [UInt8](repeating: 1, count: 32), key: [UInt8](repeating: 2, count: 32),
            exp: UInt64(clock.now().timeIntervalSince1970) + UInt64(seconds)
        )
        return try #require(String(bytes: try q.marshal(), encoding: .utf8))
    }

    var refusedAtMinuteTen: VaultFailure { VaultFailure(.enrollmentStarted, code: VaultManager.codeTransferWaiting) }

    // MARK: Back and Cancel on the comparison

    /// The comparison's Cancel opens the confirmation; nothing is abandoned.
    @Test func theCancelButtonAsksFirst() async {
        let vm = await waitingScreen()
        vm.cancel()
        #expect(vm.state.confirmCancel && vm.state.step == .compare)
        await vm.settle()
        #expect(!vault.calls.contains("abandonTransferIn"))
    }

    /// Back, before minute 10, asks and stays.
    @Test func backAsksFirst() async {
        let vm = await waitingScreen()
        #expect(vm.back())
        #expect(vm.state.confirmCancel && vm.state.step == .compare)
        await vm.settle()
        #expect(!vault.calls.contains("abandonTransferIn"))
    }

    /// Keep waiting abandons nothing, and the wait for the approval goes on.
    @Test func keepWaitingAbandonsNothing() async {
        let vm = await waitingScreen()
        vm.cancel()
        vm.dismissCancel()
        await vm.settle()
        #expect(!vm.state.confirmCancel && vm.state.step == .compare && !vault.calls.contains("abandonTransferIn"))
        vault.transferApproval.complete()
        await clock.advance(seconds: 2)
        #expect(await eventually { vm.state.step == .done })
    }

    /// A confirmed cancel leaves only once its abandon is done; Back and Cancel do nothing meanwhile.
    @Test func aConfirmedCancelLeavesOnlyOnceTheAbandonIsDone() async {
        let gate = TestDeferred<Void>()
        vault.abandonGate = gate
        let vm = await waitingScreen()
        vm.cancel()
        vm.confirmCancel()
        #expect(await eventually { vault.calls.contains("abandonTransferIn") })
        #expect(vm.state.abandoning && vm.state.step == .compare, "still on the screen while the abandon runs")
        #expect(vm.back(), "Back is held")
        vm.cancel()
        #expect(!vm.state.confirmCancel)
        gate.complete(())
        #expect(await eventually { vm.state.step == .intro && !vm.state.abandoning && !vm.state.busy })
    }

    /// An abandon refused at minute 10 (or one that failed) returns to the waiting transfer, nothing dropped.
    @Test(arguments: [true, false])
    func aRefusedOrFailedAbandonReturnsToTheWaitingTransfer(refused: Bool) async {
        let vm = await waitingScreen()
        vault.fail["abandonTransferIn"] = refused ? refusedAtMinuteTen : VaultFailure(.network)
        vm.cancel()
        vm.confirmCancel()
        #expect(await eventually { vault.calls.contains("abandonTransferIn") && !vm.state.abandoning })
        await clock.runCurrent()
        #expect(vm.state.step == .compare && vm.state.sas == "553190" && !vm.state.busy && !vm.state.confirmCancel)
        // Still waiting for the approval.
        vault.transferApproval.complete()
        await clock.advance(seconds: 2)
        #expect(await eventually { vm.state.step == .done })
    }

    /// An approval that landed during the abandon goes on to its end, not shown as cancelled.
    @Test func anApprovalThatLandsDuringTheAbandonEndsDone() async {
        let vm = await waitingScreen()
        let v = vault
        vault.abandonEffect = {
            v.waitingTransfer = nil
            v.movedInFlag = true
        }
        vm.cancel()
        vm.confirmCancel()
        #expect(await eventually { vm.state.step == .done && !vm.state.busy })
    }

    /// An abandon that is done while the transfer still waits (an approval pinned it) shows the waiting transfer.
    @Test func aDoneAbandonWithTheTransferStillWaitingShowsIt() async {
        let vm = await waitingScreen()
        vault.abandonEffect = nil
        vm.cancel()
        vm.confirmCancel()
        #expect(await eventually { vault.calls.contains("abandonTransferIn") && !vm.state.abandoning })
        await clock.runCurrent()
        #expect(vm.state.step == .compare && vm.state.sas == "553190")
    }

    /// A confirmation still open at minute 10 closes, nothing dropped; from then on Back does nothing.
    @Test func aConfirmationOpenAtMinuteTenClosesAndNothingIsDropped() async {
        let vm = await waitingScreen()
        vm.cancel()
        #expect(vm.state.confirmCancel)
        vault.abandonClosed = true
        await clock.advance(seconds: 2)
        #expect(!vm.state.confirmCancel && vm.state.step == .compare && vm.state.closing)
        #expect(!vault.calls.contains("abandonTransferIn"))
        #expect(vm.back(), "Back does nothing")
        vm.cancel()
        await vm.settle()
        #expect(!vm.state.confirmCancel && vm.state.step == .compare && !vault.calls.contains("abandonTransferIn"))
    }

    /// A confirm pressed after minute 10 came (before the countdown showed it) abandons nothing.
    @Test func aConfirmedCancelRefusedAtMinuteTenReturnsToWaiting() async {
        let vm = await waitingScreen()
        vm.cancel()
        vault.abandonClosed = true
        vm.confirmCancel()
        await vm.settle()
        #expect(vm.state.step == .compare && !vm.state.confirmCancel && !vault.calls.contains("abandonTransferIn"))
    }

    // MARK: A different code

    /// A different code while a transfer waits, before minute 10, asks first and uses nothing.
    @Test func aDifferentCodeAsksFirst() async throws {
        let (vm, _) = await scanScreen()
        let code = try qr()
        vm.scanned(code)
        #expect(await eventually { vm.state.confirmCancel })
        #expect(vm.state.pendingCode == code && vm.state.step == .scan && !vm.state.busy)
        #expect(!vault.calls.contains("transferIn") && !vault.calls.contains("abandonTransferIn"))
        // A repeated camera frame while it asks starts nothing.
        vm.scanned(code)
        await vm.settle()
        #expect(!vault.calls.contains("transferIn"))
    }

    /// Keep waiting returns to the waiting transfer; the new code is not used, nothing dropped.
    @Test func keepWaitingKeepsTheTransferAndDropsNothing() async throws {
        let (vm, _) = await scanScreen()
        vm.scanned(try qr())
        #expect(await eventually { vm.state.confirmCancel })
        vm.dismissCancel()
        #expect(await eventually { vm.state.step == .compare && vm.state.sas == "553190" })
        #expect(vm.state.pendingCode == nil && !vm.state.confirmCancel)
        #expect(!vault.calls.contains("transferIn") && !vault.calls.contains("abandonTransferIn"))
        vault.transferApproval.complete()
        await clock.advance(seconds: 2)
        #expect(await eventually { vm.state.step == .done })
    }

    /// Cancel the move abandons the waiting transfer, and the new code starts only after that is done.
    @Test func cancelTheMoveAbandonsThenStartsTheNewCode() async throws {
        let gate = TestDeferred<Void>()
        vault.abandonGate = gate
        let (vm, _) = await scanScreen()
        let code = try qr()
        vm.scanned(code)
        #expect(await eventually { vm.state.confirmCancel })
        vm.confirmCancel()
        #expect(await eventually { vault.calls.contains("abandonTransferIn") })
        #expect(vm.back(), "Back is held while the abandon runs")
        #expect(vm.state.step == .scan, "and the screen stays where it is")
        await vm.settle()
        #expect(!vault.calls.contains("transferIn"), "not before the abandon is done")
        gate.complete(())
        #expect(await eventually { vault.lastTransferCode == code && vm.state.step == .compare && vm.state.sas == "042817" })
        let calls = vault.calls
        #expect(try #require(calls.firstIndex(of: "abandonTransferIn")) < #require(calls.firstIndex(of: "transferIn")))
    }

    /// An abandon that fails, or is refused at minute 10, starts no new code: the waiting transfer is shown.
    @Test(arguments: [true, false])
    func anAbandonThatDoesNotHappenStartsNoNewCode(refused: Bool) async throws {
        let (vm, _) = await scanScreen()
        vm.scanned(try qr())
        #expect(await eventually { vm.state.confirmCancel })
        vault.fail["abandonTransferIn"] = refused ? refusedAtMinuteTen : VaultFailure(.network)
        vm.confirmCancel()
        #expect(await eventually { vm.state.step == .compare && vm.state.sas == "553190" && !vm.state.abandoning })
        #expect(!vault.calls.contains("transferIn") && vm.state.pendingCode == nil)
    }

    /// The same code is recognized as today: no question, it goes to the repository, which gives the move back.
    @Test func theSameCodeAsksNothing() async throws {
        let (vm, _) = await scanScreen()
        let code = try qr()
        vault.openTransferCodes = [code]
        vm.scanned(code)
        #expect(!vm.state.confirmCancel)
        await clock.runCurrent()
        #expect(await eventually { vault.lastTransferCode == code && vm.state.step == .compare })
        #expect(!vault.calls.contains("abandonTransferIn"))
    }

    /// A question still open at minute 10 closes by itself, back to the waiting (checking) transfer, nothing dropped.
    @Test func aQuestionForADifferentCodeOpenAtMinuteTenCloses() async throws {
        let (vm, _) = await scanScreen(ago: 30)
        vm.scanned(try qr())
        #expect(await eventually { vm.state.confirmCancel })
        await clock.advance(seconds: 580)
        #expect(await eventually { !vm.state.confirmCancel && vm.state.pendingCode == nil && vm.state.step == .compare })
        #expect(!vault.calls.contains("transferIn") && !vault.calls.contains("abandonTransferIn"))
    }

    /// From minute 10 a different code goes to the repository, which refuses it with the busy text; nothing is dropped.
    @Test func aDifferentCodeFromMinuteTenIsRefusedAndDropsNothing() async throws {
        let (vm, _) = await scanScreen(ago: 601)
        vault.abandonClosed = true
        vault.fail["transferIn"] = refusedAtMinuteTen
        vm.scanned(try qr())
        #expect(await eventually { vm.state.error == .enrollmentStarted })
        #expect(!vm.state.confirmCancel && vm.state.step == .scan)
        #expect(!vault.calls.contains("abandonTransferIn"))
    }

    /// A code that is not a transfer code is refused as before, with no question.
    @Test func anInvalidCodeWhileATransferWaitsChangesNothing() async {
        let (vm, _) = await scanScreen()
        vm.scanned("hello")
        #expect(vm.state.inputProblem == .inviteInvalid && !vm.state.confirmCancel)
        await vm.settle()
        #expect(!vault.calls.contains("transferIn"))
    }

    /// A pasted code that was confirmed starts from the paste step.
    @Test func aConfirmedPastedCodeStartsFromThePasteStep() async throws {
        let vm = model()
        await vm.settle()
        _ = startWaiting()
        vm.paste()
        vm.setInput(try qr())
        vm.submitInput()
        #expect(await eventually { vm.state.confirmCancel })
        vault.fail["transferIn"] = VaultFailure(.network)
        vm.confirmCancel()
        #expect(await eventually { vm.state.step == .paste && vm.state.error == .network })
    }

    // MARK: A transfer that cannot be read back is not known to be gone

    /// A different code whose read-back of the waiting transfer fails asks first, and starts nothing unasked.
    @Test func aDifferentCodeWithAFailedReadBackAsksFirst() async throws {
        let (vm, _) = await scanScreen()
        vault.waitingTransferFailure = VaultFailure(.network)
        vm.scanned(try qr())
        #expect(await eventually { vm.state.confirmCancel })
        #expect(!vault.calls.contains("transferIn") && !vault.calls.contains("abandonTransferIn"))
        vm.dismissCancel()
        #expect(await eventually { vm.state.step == .compare })
        #expect(!vault.calls.contains("transferIn") && !vault.calls.contains("abandonTransferIn"))
    }

    /// Cancel while a code connects, its transfer read back as waiting: the waiting transfer is shown with the question.
    @Test func cancelWhileConnectingWithAWaitingTransferAsksFirst() async throws {
        let hs = TestDeferred<String>()
        vault.transferHsResp = hs
        let vm = model()
        await vm.settle()
        vm.scan()
        vm.scanned(try qr())
        #expect(await eventually { vm.state.step == .connecting && vault.calls.contains("transferIn") })
        _ = startWaiting()
        vm.cancel()
        #expect(await eventually { vm.state.step == .compare && vm.state.confirmCancel && vm.state.sas == "553190" })
        #expect(!vault.calls.contains("abandonTransferIn"))
        hs.fail(CancellationError())
    }

    /// Cancel or Back while a code connects, the transfer not readable: asks; Keep waiting abandons nothing, the confirm drops.
    @Test(arguments: [true, false])
    func cancelWhileConnectingUnreadAsksFirst(confirm: Bool) async throws {
        let hs = TestDeferred<String>()
        vault.transferHsResp = hs
        let vm = model()
        await vm.settle()
        vm.scan()
        vm.scanned(try qr())
        #expect(await eventually { vm.state.step == .connecting && vault.calls.contains("transferIn") })
        vault.waitingTransferFailure = VaultFailure(.network)
        #expect(vm.back())
        #expect(await eventually { vm.state.confirmCancel })
        #expect(!vault.calls.contains("abandonTransferIn") && vm.state.step == .connecting)
        if confirm {
            vm.confirmCancel()
            #expect(await eventually { vault.calls.contains("abandonTransferIn") && vm.state.step == .intro })
        } else {
            vm.dismissCancel()
            await vm.settle()
            #expect(!vault.calls.contains("abandonTransferIn") && vm.state.step == .connecting)
        }
        hs.fail(CancellationError())
    }

    /// With no transfer waiting, Cancel while connecting drops the connection as before.
    @Test func cancelWhileConnectingWithNothingWaitingDrops() async throws {
        let hs = TestDeferred<String>()
        vault.transferHsResp = hs
        let vm = model()
        await vm.settle()
        vm.scan()
        vm.scanned(try qr())
        #expect(await eventually { vm.state.step == .connecting && vault.calls.contains("transferIn") })
        vm.cancel()
        #expect(await eventually { vault.calls.contains("abandonTransferIn") && vm.state.step == .intro })
        #expect(!vm.state.confirmCancel)
        hs.fail(CancellationError())
    }

    /// A failed abandon followed by a failed read: not known to be gone. The background waits, and the screen keeps its code.
    @Test(arguments: [true, false])
    func anAbandonFollowedByAFailedReadIsNotKnownToBeGone(abandonFails: Bool) async {
        let vm = await waitingScreen()
        if abandonFails { vault.fail["abandonTransferIn"] = VaultFailure(.network) }
        vm.cancel()
        vault.waitingTransferFailure = VaultFailure(.network)
        vm.confirmCancel()
        #expect(await eventually { vault.calls.contains("abandonTransferIn") && !vm.state.abandoning })
        #expect(vm.state.step == .compare && vm.state.sas == "553190", "\(vm.state.step)")
        #expect(vault.calls.contains("waitForTransferInBackground"))
    }

    // MARK: Endings close the question

    /// An approval, a rejection or a timeout that lands while the question is open ends the move: its screen, no abandon, and
    /// Back works.
    @Test(arguments: [0, 1, 2])
    func anEndingClosesTheQuestion(ending: Int) async {
        let vm = await waitingScreen()
        vm.cancel()
        #expect(vm.state.confirmCancel)
        switch ending {
        case 0: vault.transferApproval.complete()
        case 1: vault.transferApproval.fail(FakeVaultRepository.failure(.rejected, code: "rejected"))
        default: vault.transferApproval.fail(VaultFailure(.noResponse, code: VaultManager.codeTransferDeadline))
        }
        await clock.advance(seconds: 2)
        let expected: TransferInStep = [.done, .rejected, .timedOut][ending]
        #expect(await eventually { vm.state.step == expected && !vm.state.confirmCancel && vm.state.pendingCode == nil })
        vm.confirmCancel()
        await vm.settle()
        #expect(vm.state.step == expected && !vault.calls.contains("abandonTransferIn"))
        #expect(!vm.back(), "Back leaves the screen")
    }

    /// The app leaving the foreground forgets the code held behind the question: it counts as Keep waiting.
    @Test func leavingTheForegroundIsKeepWaiting() async throws {
        let (vm, _) = await scanScreen()
        vm.paste()
        vm.setInput(try qr())
        vm.submitInput()
        #expect(await eventually { vm.state.confirmCancel })
        vm.forgetCode()
        #expect(await eventually { vm.state.step == .compare })
        #expect(vm.state.pendingCode == nil && vm.state.input.isEmpty && !vm.state.confirmCancel)
        #expect(!vault.calls.contains("transferIn") && !vault.calls.contains("abandonTransferIn"))
    }

    // MARK: A connecting code's cancel goes through the abandon

    /// The confirmed cancel of a connecting code whose transfer is not known to be gone: the abandon fails and the read fails
    /// again. The background waits, and the screen says so at the first step, with the question closed.
    @Test func aConnectingCancelThatCannotBeVerifiedHandsTheWaitToTheBackground() async throws {
        let hs = TestDeferred<String>()
        vault.transferHsResp = hs
        let vm = model()
        await vm.settle()
        vm.scan()
        vm.scanned(try qr())
        #expect(await eventually { vm.state.step == .connecting && vault.calls.contains("transferIn") })
        vault.waitingTransferFailure = VaultFailure(.network)
        vm.cancel()
        #expect(await eventually { vm.state.confirmCancel })
        vault.fail["abandonTransferIn"] = VaultFailure(.network)
        vault.waitingTransferFailure = VaultFailure(.network)
        vm.confirmCancel()
        #expect(await eventually { vault.calls.contains("abandonTransferIn") && !vm.state.abandoning })
        #expect(vault.calls.contains("waitForTransferInBackground") && vm.state.error == .network && !vm.state.confirmCancel)
        hs.fail(CancellationError())
    }

    /// The read that Cancel while connecting started returns after the code reached its comparison and the member confirmed:
    /// it reopens no question over the abandon, and none is left over the first step.
    @Test func aLateConnectReadReopensNoQuestionOverTheAbandon() async throws {
        let hs = TestDeferred<String>()
        vault.transferHsResp = hs
        let read = TestDeferred<Void>()
        let gate = TestDeferred<Void>()
        let vm = model()
        await vm.settle()
        vm.scan()
        vm.scanned(try qr())
        #expect(await eventually { vm.state.step == .connecting && vault.calls.contains("transferIn") })
        vault.waitingTransferHold = read
        vm.cancel() // its read is held
        await vm.settle()
        hs.complete("042817")
        await clock.runCurrent()
        #expect(await eventually { vm.state.step == .compare })
        vault.abandonGate = gate
        vm.cancel()
        #expect(vm.state.confirmCancel)
        vm.confirmCancel()
        #expect(await eventually { vm.state.abandoning })
        read.complete(())
        await vm.settle()
        #expect(!vm.state.confirmCancel, "no question over the abandon")
        gate.complete(())
        #expect(await eventually { vm.state.step == .intro && !vm.state.abandoning })
        #expect(!vm.state.confirmCancel && vm.state.pendingCode == nil)
    }

    /// No answer within 60 s while the connecting question is open: the question closes with the screen's step.
    @Test func noAnswerClosesTheConnectingQuestion() async throws {
        let hs = TestDeferred<String>()
        vault.transferHsResp = hs
        let vm = model()
        await vm.settle()
        vm.scan()
        vm.scanned(try qr())
        #expect(await eventually { vm.state.step == .connecting && vault.calls.contains("transferIn") })
        vault.waitingTransferFailure = VaultFailure(.network)
        vm.cancel()
        #expect(await eventually { vm.state.confirmCancel })
        await clock.advance(seconds: 61)
        #expect(await eventually { vm.state.step == .notAnswered })
        #expect(!vm.state.confirmCancel)
    }
}
