import Foundation
import Testing
import VettIDData
import VettIDDataTesting
@testable import VettIDOnboarding

/// What a confirmed cancel that did not take effect says on the comparison, and when the notice goes.
extension TransferBackConfirmTests {
    /// The comparison with the cancel confirmed and its abandon answered (any failure set by [prepare] first).
    func confirmed(_ prepare: (TransferInViewModel) -> Void = { _ in }) async -> TransferInViewModel {
        let vm = await waitingScreen()
        prepare(vm)
        vm.cancel()
        vm.confirmCancel()
        #expect(await eventually { vault.calls.contains("abandonTransferIn") && !vm.state.abandoning })
        await clock.runCurrent()
        return vm
    }

    /// A refusal (minute 10 or later) says so, and the transfer still waits.
    @Test func aRefusedCancelShowsTheRefusedNotice() async {
        let vm = await confirmed { _ in vault.fail["abandonTransferIn"] = refusedAtMinuteTen }
        #expect(vm.state.cancelNotice == .refused && vm.state.step == .compare && vm.state.sas == "553190")
    }

    /// Minute 10 passing as the button is pressed is a refusal too, with nothing dropped.
    @Test func aCancelPressedAsMinuteTenPassesShowsTheRefusedNotice() async {
        let vm = await waitingScreen()
        vm.cancel()
        vault.abandonClosed = true
        vm.confirmCancel()
        #expect(await eventually { vm.state.cancelNotice == .refused })
        #expect(!vault.calls.contains("abandonTransferIn") && vm.state.step == .compare)
    }

    /// An abandon that fails (no session, a drop not saved) did not reach the vault.
    @Test func anAbandonThatThrowsShowsTheNotReachedNotice() async {
        let notDropped = VaultFailure(.phoneLocked, code: VaultManager.codeTransferNotDropped)
        let vm = await confirmed { _ in vault.fail["abandonTransferIn"] = notDropped }
        #expect(vm.state.cancelNotice == .notReached && vm.state.step == .compare)
    }

    /// An abandon that went through but whose read-back failed is not known to have taken effect.
    @Test func aReadBackThatFailsShowsTheNotReachedNotice() async {
        let v = vault
        let vm = await confirmed { _ in v.abandonEffect = { v.waitingTransferFailure = VaultFailure(.network) } }
        #expect(vm.state.cancelNotice == .notReached && vm.state.step == .compare)
        #expect(vault.calls.contains("waitForTransferInBackground"))
    }

    /// A cancel that takes effect shows neither notice.
    @Test func aSuccessfulCancelShowsNoNotice() async {
        let vm = await confirmed()
        #expect(vm.state.cancelNotice == nil && vm.state.step == .intro)
    }

    /// The next cancel starts without the last one's notice.
    @Test func theNextCancelClearsTheNotice() async {
        let vm = await confirmed { _ in vault.fail["abandonTransferIn"] = VaultFailure(.network) }
        #expect(vm.state.cancelNotice == .notReached)
        let gate = TestDeferred<Void>()
        vault.abandonGate = gate
        vault.fail["abandonTransferIn"] = nil
        vm.cancel()
        vm.confirmCancel()
        #expect(vm.state.cancelNotice == nil)
        gate.complete(())
        #expect(await eventually { !vm.state.abandoning && vm.state.step == .intro })
        #expect(vm.state.cancelNotice == nil)
    }

    /// Every ending of the transfer clears the notice.
    @Test(arguments: ["done", "rejected", "timedOut", "stopped"])
    func anEndingClearsTheNotice(ending: String) async {
        let vm = await confirmed { _ in vault.fail["abandonTransferIn"] = refusedAtMinuteTen }
        #expect(vm.state.cancelNotice == .refused)
        switch ending {
        case "done": vault.transferApproval.complete()
        case "rejected": vault.transferApproval.fail(FakeVaultRepository.failure(.rejected, code: "rejected"))
        case "timedOut": vault.transferApproval.fail(FakeVaultRepository.failure(.noResponse, code: "no_response"))
        default: vault.transferApproval.fail(VaultFailure(.other, code: VaultManager.codeTransferSessionEnded))
        }
        await clock.advance(seconds: 2)
        #expect(await eventually { vm.state.step != .compare })
        #expect(vm.state.cancelNotice == nil)
    }

    /// Starting over clears it (leaving the screen through the route is in ``CancelNoticeLeaveTests``).
    @Test func startingOverClearsTheNotice() async {
        let vm = await confirmed { _ in vault.fail["abandonTransferIn"] = refusedAtMinuteTen }
        #expect(vm.state.cancelNotice == .refused)
        vm.again()
        #expect(vm.state.cancelNotice == nil)
    }

    /// Minute 10 reached after a not-reached notice: Cancel is gone, so the notice says it cannot be stopped.
    @Test func aNotReachedNoticeBecomesRefusedAtMinuteTen() async {
        let vm = await confirmed { _ in vault.fail["abandonTransferIn"] = VaultFailure(.network) }
        #expect(vm.state.cancelNotice == .notReached)
        vault.abandonClosed = true
        await clock.advance(seconds: 2)
        #expect(await eventually { vm.state.closing && vm.state.cancelNotice == .refused })
    }

    /// Minute 10 reached while the abandon runs: a clean abandon that still reads as waiting says refused, with no clock
    /// advanced. (The comparison's ticker also takes its first tick as soon as it is taken up, so this cannot tell the
    /// check in `noteUnfinishedCancel` from that tick.)
    @Test func minuteTenReachedDuringTheAbandonShowsTheRefusedNoticeWithoutATick() async {
        let gate = TestDeferred<Void>()
        vault.abandonGate = gate
        let vm = await waitingScreen()
        vault.abandonEffect = nil
        vm.cancel()
        vm.confirmCancel()
        #expect(await eventually { vault.calls.contains("abandonTransferIn") })
        vault.abandonClosed = true
        gate.complete(())
        #expect(await eventually { vm.state.cancelNotice != nil && !vm.state.abandoning })
        #expect(vm.state.cancelNotice == .refused)
    }

    /// The question opens on a connecting code; minute 10 passes before the answer: no notice (the screen has none there).
    @Test func aCancelConfirmedWhileConnectingAsMinuteTenPassesShowsNoNotice() async throws {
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
        vault.abandonClosed = true
        vm.confirmCancel()
        await vm.settle()
        #expect(vm.state.step == .connecting)
        hs.complete("553190")
        #expect(await eventually { vm.state.step == .compare })
        await vm.settle()
        #expect(vm.state.cancelNotice == nil && !vault.calls.contains("abandonTransferIn"))
    }

    /// A clean abandon whose transfer still reads as waiting did not take effect either.
    @Test func aCleanAbandonThatStillReadsAsWaitingShowsTheNotReachedNotice() async {
        let vm = await confirmed { _ in vault.abandonEffect = nil }
        #expect(vm.state.cancelNotice == .notReached && vm.state.step == .compare)
    }

    /// A refusal whose read-back fails is still a refusal.
    @Test func aRefusedAbandonWhoseReadBackFailsShowsTheRefusedNotice() async {
        let vm = await confirmed { _ in
            vault.fail["abandonTransferIn"] = refusedAtMinuteTen
            vault.waitingTransferFailure = VaultFailure(.network)
        }
        #expect(vm.state.cancelNotice == .refused && vm.state.step == .compare)
    }

    /// An approval that paired during a failed abandon ends done, with no notice.
    @Test func aFailedAbandonWhoseReadBackFindsTheMovePairedShowsNoNotice() async {
        let v = vault
        let vm = await waitingScreen()
        vault.fail["abandonTransferIn"] = VaultFailure(.network)
        vault.abandonEffect = nil
        vault.waitingTransfer = nil
        vault.refreshEffect = { v.phase = .setup(.finishing) }
        vm.cancel()
        vm.confirmCancel()
        #expect(await eventually { vm.state.step == .done && !vm.state.abandoning })
        #expect(vm.state.cancelNotice == nil)
    }

    /// A move that stopped on this phone, found by the read-back, ends the transfer: no notice.
    @Test func aStoppedReadBackShowsNoNotice() async {
        let v = vault
        let vm = await confirmed { _ in
            v.fail["abandonTransferIn"] = VaultFailure(.network)
            v.waitingTransfer = .stopped
        }
        #expect(vm.state.step == .stopped && vm.state.cancelNotice == nil)
    }

    /// Minute 10 passing as the button is pressed with a different code waiting: back on the waiting transfer, refused.
    @Test func aCancelPressedAsMinuteTenPassesWithADifferentCodeWaitingShowsTheRefusedNotice() async throws {
        let (vm, _) = await scanScreen()
        vm.scanned(try qr())
        #expect(await eventually { vm.state.confirmCancel })
        vault.abandonClosed = true
        vm.confirmCancel()
        #expect(await eventually { vm.state.step == .compare && vm.state.cancelNotice == .refused })
        #expect(!vault.calls.contains("abandonTransferIn") && vm.state.pendingCode == nil)
    }

    /// The 60-second close of the question with no answer: a failing abandon starts the background's wait.
    @Test func theNoAnswerCloseWithAFailingAbandonStartsTheBackgroundWait() async throws {
        let hs = TestDeferred<String>()
        vault.transferHsResp = hs
        vault.fail["abandonTransferIn"] = VaultFailure(.network)
        let vm = model()
        vm.scan()
        vm.scanned(try qr())
        await clock.advance(seconds: 61)
        #expect(vm.state.step == .notAnswered)
        #expect(vault.calls.contains("abandonTransferIn") && vault.calls.contains("waitForTransferInBackground"))
    }
}
