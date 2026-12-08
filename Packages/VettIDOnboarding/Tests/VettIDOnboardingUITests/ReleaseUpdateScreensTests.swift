#if os(iOS)
import Foundation
import SwiftUI
import Testing
import UIKit
import VettIDData
import VettIDOnboarding
@testable import VettIDOnboardingUI
import VettIDUI

// Fixtures stay on one line each.
// swiftlint:disable line_length

/// The update screen, the update's own screens and What's new: the texts are vettid-android's, every step has its
/// screen, and the PIN is on the keypad. Mirrors the release update's cases of vettid-android `OnboardingScreensTest`.
@MainActor
@Suite struct ReleaseUpdateScreensTests {
    func rel(_ n: UInt64, _ status: String = "active") -> ReleaseView {
        ReleaseView(number: n, pcr0: String(repeating: "ab", count: 48), status: status, endsAt: nil, notes: "https://vettid.org/security/releases/\(n)/")
    }

    let entry = ReleaseLogEntry(
        release: 5, summary: "Faster unlocks.", changes: ["Unlock takes one round trip."], security: .urgent,
        securityText: "Fixes a flaw in the PIN check."
    )

    @Test func theTextsAreAndroids() {
        #expect(OnboardingStrings.releaseNotesTitle(5) == "What's new in release 5")
        #expect(OnboardingStrings.releaseNotesInformation
            == "Release notes are information. What keeps your vault safe is the signed release list and the fingerprint below.")
        #expect(OnboardingStrings.releaseUpdateBody(5) == "Approve release 5 for your vault with your vault PIN.")
        #expect(OnboardingStrings.releaseUpdateApprove == "Approve and update")
        #expect(OnboardingStrings.releaseUpdateDoneBody(5, "abab abab") == "Your vault now runs release 5 (fingerprint abab abab) and is open.")
        #expect(OnboardingStrings.releaseUpdateNewFailedBody(5, 4) == "Your vault was moved to release 5 but did not open there. "
            + "Try again, or return to release 4: that is possible until release 5 has opened your vault once.")
        #expect(OnboardingStrings.releaseUpdateReturnConfirmBody(4, 5)
            == "Your vault goes back to release 4 and opens there. You can approve release 5 again later.")
        #expect(OnboardingStrings.releaseUpdateFailedBodyLockPending(4).hasSuffix("VettID keeps trying to lock the vault."))
        #expect(OnboardingStrings.unlockOfferTitle(5) == "Update available: release 5")
    }

    /// The refusal codes of §11.10.4 step 4 and a step 6 write failure, each in its own words; another code is named.
    @Test func eachRefusalHasItsText() {
        let codes = ["target", "downgrade", "approval", "seal_key", "pending", "write"]
        #expect(Set(codes.map { refusalText($0, 5) }).count == codes.count)
        #expect(refusalText("approval", 5) == "Your vault could not verify this phone's approval.")
        #expect(refusalText("not_moved", 5) == "Your vault did not move (not_moved).")
        // A release status the vault does not have is not shown as it came.
        #expect(OnboardingStrings.releaseStatusTitle(3, "retired") == "Release 3 is retired")
        #expect(OnboardingStrings.releaseStatusTitle(3, "Odd!") == OnboardingStrings.releaseUpdateTitle)
        // A word that is not a code is not shown as it came.
        #expect(refusalText("Not Moved!", 5) == "Your vault did not move (unknown).")
        // The unlock screen: a known code in words with the refused release's own number; an unknown one in Android's one
        // sentence with the filtered code.
        #expect(OnboardingStrings.unlockUpdateRefusedText(code: "downgrade", release: 5)
            == "The update was refused. Release 5 is not newer than your vault's release. Your vault stayed on its current release.")
        #expect(OnboardingStrings.unlockUpdateRefusedText(code: "approval", release: nil)
            == "The update was refused. Your vault could not verify this phone's approval. Your vault stayed on its current release.")
        #expect(OnboardingStrings.unlockUpdateRefusedText(code: "target", release: nil)
            == "The update was refused (target). Your vault stayed on its current release.")
        #expect(OnboardingStrings.unlockUpdateRefusedText(code: "not_moved", release: 5)
            == "The update was refused (not_moved). Your vault stayed on its current release.")
        #expect(OnboardingStrings.unlockUpdateRefusedText(code: "Odd Word!", release: 5)
            == "The update was refused (unknown). Your vault stayed on its current release.")
        #expect(Set([ReturnRefusal.updateRunning, .ownerCheckFirst, .changeHeld, .nothingToReturnTo].map(OnboardingStrings.returnRefused)).count == 4)
        var p = UpdateProgress(step: .failed, from: rel(4), to: rel(5), failure: .vaultUnavailable)
        p.failureCode = ReleaseUpdateManager.codeReleaseStarting
        #expect(updateFailureText(p, timeScale: 1) == "The new release did not start. Try again later.")
        #expect(updateFailureText(UpdateProgress(step: .badPin, from: rel(4), to: rel(5), failure: .backoff), timeScale: 1)
            == "Too many wrong PINs. Wait, then try again.")
    }

    /// The update screen with an offer (What's new loading, unavailable, available), without one, and with the check due;
    /// no keyboard for the PIN.
    @Test func theUpdateScreenRendersWithoutAKeyboard() {
        let offer = ReleaseUpdateOffer(current: rel(4, "retired"), target: rel(5))
        let notes: [ReleaseNotes?] = [nil, .unavailable, .available(host: "vettid.org", entry: entry, earlier: [EarlierRelease(release: 4, summary: "Four")])]
        for n in notes {
            let window = host(ReleaseUpdateContent(state: ReleaseUpdateState(loading: false, offer: offer, notes: n), onApprove: { _ in true }, onBack: {}))
            #expect(textFields(in: window).isEmpty, "no keyboard for the PIN")
            window.isHidden = true
        }
        for s in [ReleaseUpdateState(loading: false), ReleaseUpdateState(loading: true), ReleaseUpdateState(loading: false, offer: offer, checkDue: true)] {
            #expect(height(ReleaseUpdateContent(state: s, onApprove: { _ in true }, onBack: {})) > 0)
        }
    }

    /// (§6.7.1) A step that failed for want of a usable `user_guid` says the unlock screen's recover-or-erase words, never
    /// "does not support this yet", and the vault-open screen renders with the PIN and "Try again" closed. Another
    /// `notSupported`, or the code alone, keeps its usual text (vettid-android #406, #14199).
    @Test func aPhoneWithoutAUserGuidIsToldItCannotOpenTheVault() {
        var p = UpdateProgress(step: .failed, from: rel(4), to: rel(5), failure: .notSupported)
        p.failureCode = UnlockAttempt.codeNoUserGuid
        p.vaultOpen = true
        #expect(updateFailureText(p, timeScale: 1) == OnboardingStrings.unlockStuckBody)
        let state = ReleaseUpdateFlowState(progress: p)
        #expect(!state.pinAllowed && !state.retryAllowed(pinTyped: 6))
        let window = host(ReleaseUpdateFlowContent(state: state))
        #expect(textFields(in: window).isEmpty)
        #expect(height(ReleaseUpdateFlowContent(state: state)) > 0)
        window.isHidden = true

        #expect(UpdateRetryScreen.hidesPin(p, state), "no keypad and no Try again")
        // Known from the repository, after any other failure: the same.
        let known = UpdateProgress(step: .failed, from: rel(4), to: rel(5), failure: .network)
        #expect(!UpdateRetryScreen.hidesPin(known, ReleaseUpdateFlowState(progress: known)))
        #expect(UpdateRetryScreen.hidesPin(known, ReleaseUpdateFlowState(progress: known, noUserGuid: true)))
        // The offer: no PIN and no "Approve and update", the words instead.
        let offer = ReleaseUpdateOffer(current: rel(4), target: rel(5))
        let stuck = ReleaseUpdateState(loading: false, offer: offer, noUserGuid: true)
        #expect(!stuck.pinAllowed && !stuck.submitAllowed(pinTyped: 6))
        #expect(height(ReleaseUpdateContent(state: stuck, onApprove: { _ in true }, onBack: {})) > 0)

        p.failureCode = "other"
        #expect(updateFailureText(p, timeScale: 1) == FailureKind.notSupported.message(timeScale: 1))
        p.failure = .other
        p.failureCode = UnlockAttempt.codeNoUserGuid
        #expect(updateFailureText(p, timeScale: 1) == FailureKind.other.message(timeScale: 1))
    }

    /// Every step of the update has its screen; those that ask for the PIN have no keyboard.
    @Test func everyStepHasItsScreen() {
        let steps: [UpdateStep] = [.locking, .approving, .reopening, .done, .refused, .badPin, .failed, .newReleaseFailed, .abandoning, .abandoned]
        for step in steps {
            var p = UpdateProgress(step: step, from: rel(4), to: rel(5), failure: step == .badPin ? .badPin : .network, canAbandon: true)
            p.refusal = "approval"
            p.starting = step == .approving
            let window = host(ReleaseUpdateFlowContent(state: ReleaseUpdateFlowState(progress: p)))
            #expect(textFields(in: window).isEmpty, "\(step)")
            #expect(height(ReleaseUpdateFlowContent(state: ReleaseUpdateFlowState(progress: p))) > 0, "\(step)")
            window.isHidden = true
        }
    }

    private func height(_ view: some View) -> CGFloat {
        UIHostingController(rootView: view.vettIDTheme()).sizeThatFits(in: CGSize(width: 390, height: 844)).height
    }

    private func host(_ view: some View) -> UIWindow {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = UIHostingController(rootView: view.vettIDTheme())
        window.isHidden = false
        window.layoutIfNeeded()
        return window
    }

    /// Earlier releases' notes are one line each, and whole from the accessibility sizes.
    @Test func earlierNotesAreWholeAtTheAccessibilitySizes() {
        #expect(WhatsNewEntry.earlierLineLimit(accessibility: false) == 1 && WhatsNewEntry.earlierLineLimit(accessibility: true) == nil)
        func height(_ summary: String, _ type: DynamicTypeSize) -> CGFloat {
            let view = WhatsNewEntry(host: "vettid.org", entry: entry, earlier: [EarlierRelease(release: 4, summary: summary)])
            let root = VStack(alignment: .leading) { view }.environment(\.dynamicTypeSize, type).vettIDTheme(.light)
            return UIHostingController(rootView: root).sizeThatFits(in: CGSize(width: 390, height: 4_000)).height
        }
        let long = String(repeating: "A long summary of what changed in this release. ", count: 4)
        #expect(height(long, .accessibility3) > height("Four", .accessibility3) + 80)
        #expect(height(long, .large) < height("Four", .large) + 40)
    }

    /// The checking screen's notice after a failed read (owner decision 2026-11-17, fail closed): a list that did not verify
    /// says so; any other failure is the list not loaded.
    @Test func theCheckingScreenSaysWhatFailed() {
        #expect(ReleaseCheckingScreen.message(.manifest) == FailureKind.manifest.message)
        for f in [FailureKind.network, .manifestUnavailable, .other] {
            #expect(ReleaseCheckingScreen.message(f) == FailureKind.manifestUnavailable.message)
        }
    }

    /// A failed update step's way out: "Continue" back to the update while it is required (no "Not now"), as vettid-android.
    @Test func aFailedStepWhileRequiredContinuesToTheUpdate() {
        #expect(UpdateRetryScreen.secondaryLabel(vaultOpen: true, required: true) == OnboardingStrings.releaseUpdateContinue)
        #expect(UpdateRetryScreen.secondaryLabel(vaultOpen: true, required: false) == OnboardingStrings.releaseUpdateNotNow)
        #expect(UpdateRetryScreen.secondaryLabel(vaultOpen: false, required: true) == OnboardingStrings.releaseUpdateUnlockOnly)
        #expect(OnboardingStrings.releaseUpdateContinue == "Continue")
    }

    private func views(in view: UIView) -> [UIView] { [view] + view.subviews.flatMap { views(in: $0) } }

    private func textFields(in view: UIView) -> [UITextField] { views(in: view).compactMap { $0 as? UITextField } }
}

// swiftlint:enable line_length
#endif
