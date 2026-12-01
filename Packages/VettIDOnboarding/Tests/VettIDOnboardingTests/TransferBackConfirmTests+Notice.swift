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
        #expect(await eventually { !vm.state.abandoning })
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

    /// Leaving the screen, or starting over, clears it.
    @Test func leavingTheScreenClearsTheNotice() async {
        let vm = await confirmed { _ in vault.fail["abandonTransferIn"] = refusedAtMinuteTen }
        #expect(vm.state.cancelNotice == .refused)
        vm.handOver()
        #expect(vm.state.cancelNotice == nil)
        let again = await confirmed { _ in vault.fail["abandonTransferIn"] = refusedAtMinuteTen }
        again.again()
        #expect(again.state.cancelNotice == nil)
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
