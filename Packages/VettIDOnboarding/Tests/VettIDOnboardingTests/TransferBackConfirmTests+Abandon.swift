import Foundation
import Testing
import VettIDCrypto
import VettIDData
import VettIDDataTesting
@testable import VettIDOnboarding

/// What the confirmed cancel's abandon leaves behind, and when the question closes (see ``TransferBackConfirmTests``).
extension TransferBackConfirmTests {
    // MARK: What the abandon leaves, and the question's end

    /// An approval that only a read of the phase shows (the transfer is no longer waiting, and the phase is the move's last
    /// step) goes on to its end, not shown as cancelled.
    @Test func anApprovalOnlyTheRefreshShowsEndsDone() async {
        let vm = await waitingScreen()
        let v = vault
        vault.abandonEffect = { v.waitingTransfer = nil }
        vault.refreshEffect = { v.phase = .setup(.finishing) }
        vm.cancel()
        vm.confirmCancel()
        #expect(await eventually { vm.state.step == .done && !vm.state.busy && !vm.state.abandoning })
        #expect(vault.calls.contains("refresh"))
    }

    /// A connect that fails while the question is open closes the question.
    @Test func aConnectThatFailsClosesTheOpenQuestion() async throws {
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
        hs.fail(VaultFailure(.network))
        #expect(await eventually { !vm.state.confirmCancel && vm.state.step == .scan })
        #expect(vm.state.pendingCode == nil)
    }

    /// The screen goes while a confirmed cancel's abandon runs: what is not known to be gone is waited for in the background,
    /// and nothing is when it is gone.
    @Test(arguments: [true, false])
    func theScreenGoingDuringTheAbandonWaitsOnlyForWhatIsNotGone(gone: Bool) async {
        let gate = TestDeferred<Void>()
        vault.abandonGate = gate
        var vm: TransferInViewModel? = await waitingScreen()
        if !gone { vault.abandonEffect = nil }
        vm?.cancel()
        vm?.confirmCancel()
        #expect(await eventually { vault.calls.contains("abandonTransferIn") })
        vm = nil
        gate.complete(())
        if gone {
            for _ in 0..<50 { await Task.yield() }
            try? await Task.sleep(for: .milliseconds(200))
            #expect(!vault.calls.contains("waitForTransferInBackground"))
        } else {
            #expect(await eventually { vault.calls.contains("waitForTransferInBackground") })
        }
    }

    /// An abandon that fails with nothing left to read back is not done either: no different code starts over it.
    @Test func aFailedAbandonWithNothingLeftStartsNoNewCode() async throws {
        let (vm, _) = await scanScreen()
        vm.scanned(try qr())
        #expect(await eventually { vm.state.confirmCancel })
        vault.fail["abandonTransferIn"] = VaultFailure(.network)
        vault.waitingTransfer = nil
        vault.transferStartedAt = nil
        vm.confirmCancel()
        #expect(await eventually { vault.calls.contains("abandonTransferIn") && !vm.state.abandoning })
        await vm.settle()
        #expect(vm.state.step == .intro && !vault.calls.contains("transferIn"), "\(vm.state.step)")
    }

    /// The screen goes while an abandon that failed runs: nothing read back is no proof, and the background waits.
    @Test func theScreenGoingDuringAFailedAbandonHandsTheWaitToTheBackground() async {
        var vm: TransferInViewModel? = await waitingScreen()
        vault.fail["abandonTransferIn"] = VaultFailure(.network)
        vault.waitingTransfer = nil
        vault.transferStartedAt = nil
        vm?.cancel()
        vm?.confirmCancel()
        vm = nil
        #expect(await eventually { vault.calls.contains("waitForTransferInBackground") })
    }

    /// Cancel does nothing on a step that has no transfer to cancel.
    @Test func cancelOnAStepWithNothingToCancelDoesNothing() async {
        let vm = model()
        await vm.settle()
        vm.paste()
        vm.cancel()
        await vm.settle()
        #expect(vm.state.step == .paste && !vault.calls.contains("abandonTransferIn"))
    }
}
