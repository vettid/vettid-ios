#if os(iOS)
import Foundation
import Testing
import VettIDData
import VettIDDataTesting
@testable import VettIDOnboarding
@testable import VettIDOnboardingUI

/// Leaving the transfer screen through the route clears the notice of a cancel that did not take effect.
@MainActor
@Suite struct CancelNoticeLeaveTests {
    @Test func leavingTheComparisonClearsTheNotice() async {
        let vault = FakeVaultRepository(.setup(.transferWaiting))
        let clock = VirtualTime()
        let started = clock.now().addingTimeInterval(-30)
        vault.waitingTransfer = .waiting(sas: "553190", startedAt: started)
        vault.transferStartedAt = started
        vault.fail["abandonTransferIn"] = VaultFailure(.network)
        let model = TransferInViewModel(move: vault, vault: vault, now: clock.now, sleep: clock.sleep)
        await clock.runCurrent()
        #expect(await eventually { model.state.step == .compare })
        model.cancel()
        model.confirmCancel()
        #expect(await eventually { model.state.cancelNotice == .notReached && !model.state.abandoning })
        TransferInRoute.leave(model, move: vault, movedIn: false, phase: vault.phase)
        #expect(model.state.cancelNotice == nil)
        #expect(vault.calls.contains("waitForTransferInBackground"))
    }
}

/// The notice's text for each kind, and none without one.
@Suite struct CancelNoticeTextTests {
    @Test func theTextsFollowTheKind() {
        #expect(TransferInContent.cancelNoticeText(.refused) == "The move can't be stopped now; it ends in a few minutes.")
        #expect(TransferInContent.cancelNoticeText(.notReached) == "Couldn't cancel the move. Check your connection and try again.")
        #expect(TransferInContent.cancelNoticeText(nil) == nil)
    }
}
#endif
