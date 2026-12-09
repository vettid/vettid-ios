#if os(iOS)
import Combine
import SwiftUI
import UIKit
import VettIDData
import VettIDOnboarding
import VettIDUI

// The unlock screen's notices that come and go by themselves, the move's card and the unlock's failure. Mirrors the
// private composables of vettid-android `UnlockScreen.kt`.

/// The lock the member asked for, until the vault has confirmed it. These appear and change by themselves, so each is
/// announced to VoiceOver when it does (as vettid-android: the failures interrupt).
struct LockNoticeView: View {
    let lock: LockNotice
    let actions: any UnlockActions
    @Environment(\.vettIDColors) private var colors

    var body: some View {
        switch lock {
        // Nothing has failed yet: no warning, only that the lock is on its way.
        case .unconfirmed where !lock.inDoubt:
            Text(OnboardingStrings.unlockLockLocking)
                .vettIDFont(.bodyMedium)
                .foregroundStyle(colors.onSurfaceVariant)
                .announced(OnboardingStrings.unlockLockLocking)
                .accessibilityIdentifier("unlock_lock_locking")
        case .unconfirmed:
            NoticeCard(
                .urgent, title: OnboardingStrings.unlockLockUnconfirmedTitle, message: OnboardingStrings.unlockLockUnconfirmedBody,
                announce: .assertive
            ) {
                TextLink(OnboardingStrings.unlockLockTryAgain) { actions.retryLock() }
            }
            .accessibilityIdentifier("unlock_lock_unconfirmed")
        case .confirmedLate:
            NoticeCard(.success, title: OnboardingStrings.unlockLockConfirmed, message: "", announce: .polite) {
                TextLink(OnboardingStrings.unlockLockOk) { actions.dismissLockNotice() }
            }
            .accessibilityIdentifier("unlock_lock_confirmed")
        // (Release L) The vault was opened again after this lock: not locked, and said so. This phone stays locked.
        case .openedAgain:
            NoticeCard(
                .warning, title: OnboardingStrings.unlockLockOpenedAgainTitle, message: OnboardingStrings.unlockLockOpenedAgainBody,
                announce: .assertive
            ) {
                // (Owner decision 2026-10-24) A fresh lock of the vault as it is now.
                TextLink(OnboardingStrings.unlockLockAgain) { actions.lockAgain() }
                    .accessibilityIdentifier("unlock_lock_again")
                TextLink(OnboardingStrings.unlockLockOk) { actions.dismissLockNotice() }
            }
            .accessibilityIdentifier("unlock_lock_opened_again")
        case .none:
            EmptyView()
        }
    }
}

/// A recovery is in progress (§11.11.4): cancel it and unlock; with a phone secret the password goes with it, for the
/// owner check that follows at once (release R).
struct RecoveryPendingNotice: View {
    let state: UnlockState
    let actions: any UnlockActions
    var pinTyped = 0
    var cancel: (@MainActor () -> Void)?
    @Environment(\.vettIDColors) private var colors

    /// Only when the button would be enabled: the return key of the password field too.
    func cancelNow() {
        guard state.cancelAllowed(pinTyped: pinTyped) else { return }
        if let cancel { cancel() } else { actions.cancelRecoveryAndUnlock() }
    }

    var body: some View {
        NoticeCard(.urgent, title: OnboardingStrings.unlockRecoveryTitle, message: OnboardingStrings.unlockRecoveryBody) {
            Button { cancelNow() } label: {
                Text(OnboardingStrings.unlockRecoveryCancel).vettIDFont(.labelLarge).foregroundStyle(colors.error)
                    .textButtonTarget()
            }
            .buttonStyle(.plain)
            .disabled(!state.cancelAllowed(pinTyped: pinTyped))
            .accessibilityIdentifier("recovery_cancel")
        }
        .accessibilityIdentifier("recovery_pending")
        if state.cancelPasswordNeeded {
            SecretField(
                OnboardingStrings.unlockPasswordLabel,
                text: Binding(get: { state.password }, set: { actions.setPassword($0) }),
                onSubmit: { cancelNow() }
            )
            .disabled(state.busy)
            .accessibilityIdentifier("unlock_cancel_password")
        }
    }
}

/// The card of the last "Finish the move" that did not open the vault (release R, §11.14.10), with its Continue; nil when
/// none is shown. It locked the vault and its unlock failed, or, with no usable user_guid on this phone, it locked nothing
/// and sent nothing: then the recover-or-erase notice's words, with no erase of its own, never "does not support this
/// yet". That card is not shown beside the recover-or-erase notice, which says the same (on such a phone, from the
/// screen's opening), nor beside the recover-only notice of an ended release or a rollback, which offers no erase and is
/// the way forward there. Mirrors vettid-android #408.
struct UnlockMoveCard: Equatable {
    let kind: NoticeKind
    let title: String
    let message: String

    init?(_ state: UnlockState) {
        guard let f = state.moveFailure, !(state.moveNoUserGuid && (state.stuckNoticeShown || state.recoverOnly)) else {
            return nil
        }
        if f.noUserGuid {
            (kind, title, message) = (.urgent, OnboardingStrings.unlockStuckTitle, OnboardingStrings.unlockStuckBody)
        } else {
            (kind, title, message) = (.warning, OnboardingStrings.finishMoveTitle, f.kind.message(timeScale: state.timeScale))
        }
    }
}

/// The failure of the last unlock under the PIN.
struct UnlockMessageNotice: View {
    let state: UnlockState

    /// A `no_user_guid` refusal's own card (the recover-or-erase words, no actions) is shown only where neither the
    /// recover-or-erase notice nor the not-recognised one (both offer the erase) is, nor the recover-only notice, nor the
    /// move card of the same failure.
    static func noUserGuidShown(_ state: UnlockState) -> Bool {
        !state.eraseOffered && !state.recoverOnly && !state.moveNoUserGuid
    }

    /// The card of a failed unlock; nil where another notice says it.
    static func failedCard(_ state: UnlockState) -> NoticeContent? {
        guard case .failed(let kind, let code) = state.message else { return nil }
        // No usable user_guid (§6.7.1): the recover-or-erase notice says it; where it is not shown, its words alone, with no
        // actions (owner decision a, 2026-11-18). Never "does not support this yet".
        if UnlockAttempt.isNoUserGuid(kind, code) {
            guard noUserGuidShown(state) else { return nil }
            return NoticeContent(
                kind: .urgent, title: OnboardingStrings.unlockStuckTitle, message: OnboardingStrings.unlockStuckBody,
                identifier: "unlock_no_user_guid"
            )
        }
        // An unreadable result is the "not recognised" notice, with its erase action.
        if code == UnlockState.codeUnreadable && state.notRecognised { return nil }
        let text = switch code {
        case UnlockState.codeUnreadable: OnboardingStrings.unlockUnreadable
        // IOS-PLAN §4.3 point 6: still routed to the release the move left, never the rollback's text.
        case VaultManager.codeReleaseNotRouted:
            OnboardingStrings.releaseUpdateRoutePending(Int(state.moveUnconfirmed?.to.number ?? state.preflight?.lastNumber ?? 0))
        default: kind.message(timeScale: state.timeScale)
        }
        // The service paused for maintenance or not there yet: temporary, not alarming.
        let temporary = kind == .servicePaused || kind == .vaultUnavailable
        return NoticeContent(
            kind: temporary ? .warning : .urgent, title: OnboardingStrings.unlockTitle, message: text, identifier: "unlock_failed"
        )
    }

    var body: some View {
        switch state.message {
        case .moveBackFailed:
            NoticeCard(.urgent, title: OnboardingStrings.moveDidntFinish, message: OnboardingStrings.moveBackFailed, announce: .assertive)
                .accessibilityIdentifier("move_back_failed")
        case .updateRefused(let code, let release):
            NoticeCard(
                .warning, title: OnboardingStrings.unlockTitle,
                message: OnboardingStrings.unlockUpdateRefusedText(code: code, release: release), announce: .assertive
            )
        case .failed:
            if let c = Self.failedCard(state) {
                NoticeCard(c.kind, title: c.title, message: c.message, announce: .assertive).accessibilityIdentifier(c.identifier)
            }
        case .badPin where !state.showsPin:
            // A wrong PIN with no PIN block to say it (cancelling a recovery and unlocking): its card, above the way forward.
            NoticeCard(.urgent, title: OnboardingStrings.unlockTitle, message: OnboardingStrings.unlockBadPin, announce: .assertive)
                .accessibilityIdentifier("unlock_bad_pin")
        default:
            EmptyView()
        }
    }
}

/// The PIN block's backoff countdown (a wrong PIN, on the unlock or on the cancel of a recovery); nothing without a wait.
struct UnlockWaitLine: View {
    let state: UnlockState

    var body: some View {
        if state.waitSeconds > 0 {
            Text(OnboardingStrings.unlockWait(formatWait(state.waitSeconds)))
                .vettIDFont(.bodySmall)
                .frame(maxWidth: .infinity)
                // Said once when the wait starts, never at each tick.
                .accessibilityLabel(OnboardingStrings.unlockWait(spokenDuration(state.waitSeconds)))
                .announcedOnce(OnboardingStrings.unlockWait(spokenDuration(state.waitSeconds)))
                .accessibilityIdentifier("unlock_wait")
        }
    }
}
#endif
