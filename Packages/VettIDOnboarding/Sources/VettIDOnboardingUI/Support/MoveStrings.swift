import Foundation
import VettIDData

/// The move to this phone: the transfer from the old phone and "Finish the move" (vettid-android `feature/onboarding`
/// `strings.xml`, word for word). The key `onboarding_moved_recovered_body` comes with the recovery screens.
enum MoveStrings {
    static var transferInTitle: String {
        String(localized: "transfer_in_title", defaultValue: "Move from your old phone", bundle: .module)
    }

    static var transferInBody: String {
        String(
            localized: "transfer_in_body",
            defaultValue: """
                On your old phone, open VettID, then Settings, then Move to a new phone. It shows a code: scan it \
                with this phone.
                """,
            bundle: .module
        )
    }

    static var transferInNeedBody: String {
        String(
            localized: "transfer_in_need_body",
            defaultValue: """
                You will approve the move on the old phone with your vault PIN and credential password. The old \
                phone then erases VettID.
                """,
            bundle: .module
        )
    }

    static var transferInScan: String {
        String(localized: "transfer_in_scan", defaultValue: "Scan the code", bundle: .module)
    }

    static var transferInPaste: String {
        String(localized: "transfer_in_paste", defaultValue: "Paste the code instead", bundle: .module)
    }

    static var transferInScanTitle: String {
        String(localized: "transfer_in_scan_title", defaultValue: "Scan your old phone's code", bundle: .module)
    }

    static var transferInScanBody: String {
        String(
            localized: "transfer_in_scan_body",
            defaultValue: """
                Point the camera at the code your old phone shows.
                """,
            bundle: .module
        )
    }

    static var transferInPasteTitle: String {
        String(localized: "transfer_in_paste_title", defaultValue: "Paste the code", bundle: .module)
    }

    static var transferInPasteBody: String {
        String(
            localized: "transfer_in_paste_body",
            defaultValue: """
                On the old phone, copy the code under the QR code and paste it here.
                """,
            bundle: .module
        )
    }

    static var transferInPasteLabel: String {
        String(localized: "transfer_in_paste_label", defaultValue: "Transfer code", bundle: .module)
    }

    static var transferInPasteSubmit: String {
        String(localized: "transfer_in_paste_submit", defaultValue: "Continue", bundle: .module)
    }

    static var transferInNotTransfer: String {
        String(
            localized: "transfer_in_not_transfer",
            defaultValue: """
                That is not a transfer code. On your old phone, open Settings, then Move to a new phone.
                """,
            bundle: .module
        )
    }

    static var transferInExpiredCode: String {
        String(
            localized: "transfer_in_expired_code",
            defaultValue: """
                That code has expired. Show a new one on your old phone.
                """,
            bundle: .module
        )
    }

    static var transferInConnecting: String {
        String(localized: "transfer_in_connecting", defaultValue: "Connecting to your vault", bundle: .module)
    }

    static var transferInCompareTitle: String {
        String(localized: "transfer_in_compare_title", defaultValue: "Compare the code", bundle: .module)
    }

    static var transferInCompareBody: String {
        String(
            localized: "transfer_in_compare_body",
            defaultValue: """
                Your old phone shows a code too. If they are the same, approve the move there with your PIN and \
                credential password.
                """,
            bundle: .module
        )
    }

    static func transferInWaiting(_ a: String) -> String {
        String(localized: "transfer_in_waiting", defaultValue: "Waiting for your old phone (\(a) left)", bundle: .module)
    }

    static var transferInCancel: String {
        String(localized: "transfer_in_cancel", defaultValue: "Cancel", bundle: .module)
    }

    /// (ANDROID-PLAN 0.1.141) "Cancel the move?": Back or Cancel while the old phone may already have approved.
    static var cancelMoveTitle: String {
        String(localized: "transfer_in_cancel_title", defaultValue: "Cancel the move?", bundle: .module)
    }

    static var cancelMoveBody: String {
        String(
            localized: "transfer_in_cancel_body",
            defaultValue: """
                If you already approved the move on your old phone, don't cancel: your vault is moving to this phone, and \
                canceling here loses it. Cancel only if you did not approve it.
                """,
            bundle: .module
        )
    }

    static var cancelMoveKeep: String {
        String(localized: "transfer_in_keep_waiting", defaultValue: "Keep waiting", bundle: .module)
    }

    static var cancelMoveConfirm: String {
        String(localized: "transfer_in_cancel_confirm", defaultValue: "Cancel the move", bundle: .module)
    }

    static var transferInRejectedTitle: String {
        String(localized: "transfer_in_rejected_title", defaultValue: "Rejected on your phone", bundle: .module)
    }

    static var transferInRejectedBody: String {
        String(
            localized: "transfer_in_rejected_body",
            defaultValue: """
                The move was rejected on your old phone. Nothing changed: your vault stays with your old phone. To \
                try again, show a new code on the old phone.
                """,
            bundle: .module
        )
    }

    static var transferInTimeoutTitle: String {
        String(localized: "transfer_in_timeout_title", defaultValue: "The transfer timed out", bundle: .module)
    }

    static var transferInTimeoutBody: String {
        String(
            localized: "transfer_in_timeout_body",
            defaultValue: """
                It was not approved within 10 minutes. Nothing changed. Show a new code on your old phone to try \
                again.
                """,
            bundle: .module
        )
    }

    static var transferInNoAnswer: String {
        String(
            localized: "transfer_in_no_answer",
            defaultValue: """
                Your vault did not answer. The code may have been used already, or this phone could not be verified. \
                Show a new code on your old phone.
                """,
            bundle: .module
        )
    }

    static var transferInAgain: String {
        String(localized: "transfer_in_again", defaultValue: "Try again", bundle: .module)
    }

    /// (§11.14.10 rule 5) The welcome screen's notice of a move that was waited for in the background and ended without
    /// completing.
    static func transferEndTitle(_ end: TransferEnd) -> String {
        switch end {
        case .stopped: transferInStoppedTitle
        case .timedOut:
            String(localized: "transfer_in_background_timeout_title", defaultValue: "The move to this phone didn't finish", bundle: .module)
        case .declined:
            String(localized: "transfer_in_background_declined_title", defaultValue: "The move was declined", bundle: .module)
        }
    }

    static func transferEndBody(_ end: TransferEnd) -> String {
        switch end {
        case .stopped: transferInStoppedBody
        case .timedOut:
            String(
                localized: "transfer_in_background_timeout_body",
                defaultValue: """
                    Your old phone didn't approve the move in time, so nothing changed: your vault is still on your old \
                    phone. To try again, show a new code on your old phone.
                    """,
                bundle: .module
            )
        case .declined:
            String(
                localized: "transfer_in_background_declined_body",
                defaultValue: "The move was declined on your old phone. Nothing changed: your vault is still on your old phone.",
                bundle: .module
            )
        }
    }

    /// The title of the screen after the deadline, while the vault is checked.
    static var transferInCheckingTitle: String {
        String(localized: "transfer_in_checking_title", defaultValue: "Checking with your vault", bundle: .module)
    }

    /// (§11.14.10 rule 5) The transfer's session ended during the window: this phone could not tell whether the old phone
    /// approved.
    static var transferInStoppedTitle: String {
        String(localized: "transfer_in_stopped_title", defaultValue: "The move stopped on this phone", bundle: .module)
    }

    static var transferInStoppedBody: String {
        String(
            localized: "transfer_in_stopped_body",
            defaultValue: """
                This phone stopped before it could check whether your old phone approved. If you approved the move there, \
                recover your vault on this phone. If not, show a new code on your old phone.
                """,
            bundle: .module
        )
    }

    /// Back during the check (vettid-android `transfer_in_checking_leave`).
    static var transferInCheckingLeave: String {
        String(
            localized: "transfer_in_checking_leave",
            defaultValue: "You can leave the app. The check finishes in the background or the next time you open VettID.",
            bundle: .module
        )
    }

    /// Under the code while the relay holds this phone's pairing message for a quota (iOS only; VAULT-MESSAGING 0.88.8 §8.6).
    static var transferInRelayBusy: String {
        String(
            localized: "ios_transfer_in_relay_busy",
            defaultValue: "VettID's message relay is busy. This phone will finish pairing as soon as the relay takes its message.",
            bundle: .module
        )
    }

    /// On the comparison: the confirmed cancel was refused, from minute 10 on (iOS only; VAULT-MESSAGING §11.14.10 rule 5).
    static var transferInCancelRefused: String {
        String(
            localized: "ios_transfer_in_cancel_refused",
            defaultValue: "The move can't be stopped now; it ends in a few minutes.",
            bundle: .module
        )
    }

    /// On the comparison: the confirmed cancel did not reach the vault, or could not be read back.
    static var transferInCancelNotReached: String {
        String(
            localized: "ios_transfer_in_cancel_not_reached",
            defaultValue: "Couldn't cancel the move. Check your connection and try again.",
            bundle: .module
        )
    }

    /// After the deadline, while the vault is checked for an approval that came in time.
    static var transferInChecking: String {
        String(localized: "transfer_in_checking", defaultValue: "Checking whether your old phone approved in time…", bundle: .module)
    }

    static var transferInNoAnswerTitle: String {
        String(localized: "transfer_in_no_answer_title", defaultValue: "No answer from your vault", bundle: .module)
    }

    static var transferInScanNew: String {
        String(localized: "transfer_in_scan_new", defaultValue: "Scan a new code", bundle: .module)
    }

    static var onboardingFinishMoveBody: String {
        String(
            localized: "onboarding_finish_move_body",
            defaultValue: """
                Enter your PIN on this phone to finish moving your vault.
                """,
            bundle: .module
        )
    }

    static var onboardingFinishMoveDone: String {
        String(localized: "onboarding_finish_move_done", defaultValue: "Your vault is on this phone now.", bundle: .module)
    }

    static var onboardingFinishMoveLater: String {
        String(localized: "onboarding_finish_move_later", defaultValue: "Later", bundle: .module)
    }

    static var onboardingMovedTitle: String {
        String(localized: "onboarding_moved_title", defaultValue: "Your vault is connected to this phone now", bundle: .module)
    }

    static var onboardingMovedTransferredBody: String {
        String(
            localized: "onboarding_moved_transferred_body",
            defaultValue: """
                Your vault now works with the credential on this phone. Your old phone erases VettID as soon as it \
                hears from your vault. Unlock with the same PIN and credential password as before.
                """,
            bundle: .module
        )
    }

    static var onboardingMovedGo: String {
        String(localized: "onboarding_moved_go", defaultValue: "Go to VettID", bundle: .module)
    }

    static var moveBack: String {
        String(localized: "move_back", defaultValue: "Back", bundle: .module)
    }

    static var recoverNeedTitle: String {
        String(localized: "recover_need_title", defaultValue: "You will need", bundle: .module)
    }

    static var recoverFailedTitle: String {
        String(localized: "recover_failed_title", defaultValue: "Something went wrong", bundle: .module)
    }
}
