import Foundation

// The package's texts, from `Resources/Localizable.xcstrings`. Keys are vettid-android's (the app's `strings.xml` and
// `strings_owner_check.xml`; the presence notice from `feature/onboarding`), the English values the same, word for word;
// `ios_` keys are the iPhone's own.

/// The shell's texts: the drawer, the avatar sheet, the owner check's banners.
enum ShellStrings {
    static var navMessages: String {
        String(localized: "nav_messages", defaultValue: "Messages", bundle: .module)
    }

    static var navConnections: String {
        String(localized: "nav_connections", defaultValue: "Connections", bundle: .module)
    }

    static var navApprovals: String {
        String(localized: "nav_approvals", defaultValue: "Approvals", bundle: .module)
    }

    static var navVotes: String {
        String(localized: "nav_votes", defaultValue: "Votes", bundle: .module)
    }

    static var navDevices: String {
        String(localized: "nav_devices", defaultValue: "Devices & agents", bundle: .module)
    }

    static var navItems: String {
        String(localized: "nav_items", defaultValue: "Vault", bundle: .module)
    }

    static var navSettings: String {
        String(localized: "nav_settings", defaultValue: "Settings", bundle: .module)
    }

    static var navHelp: String {
        String(localized: "nav_help", defaultValue: "Help", bundle: .module)
    }

    static var navHistory: String {
        String(localized: "nav_history", defaultValue: "History", bundle: .module)
    }

    /// (iPhone, IOS-PLAN §6.3 item 5) After the earlier-secret step opened the vault.
    static var renewPrompt: String {
        String(
            localized: "ios_shell_new_secret_prompt",
            defaultValue: "Your vault opened with this phone's earlier secret. Make a new phone secret now.",
            bundle: .module
        )
    }

    static var renewPromptAction: String {
        String(localized: "settings_security_new_secret", defaultValue: "New phone secret", bundle: .module)
    }

    /// The clone alarm's banner (VAULT-MESSAGING §3.5.9), vettid-android `feature/credential`'s text.
    static var alarmBanner: String {
        String(localized: "credential_alarm_banner", defaultValue: "Your credential was presented by another device", bundle: .module)
    }

    static var alarmReview: String {
        String(localized: "credential_alarm_review", defaultValue: "Review", bundle: .module)
    }

    /// (VAULT-MESSAGING 0.84.0 §3.4; NEW, for the owner's approval) The lasting notice while `vault.status` has `relay: "refused"`.
    static var relayRefusedTitle: String {
        String(localized: "relay_refused_title", defaultValue: "Your vault couldn't move to its new address", bundle: .module)
    }

    static var relayRefusedBody: String {
        String(
            localized: "relay_refused_body",
            defaultValue: "Your vault may not receive messages until its keys are replaced.",
            bundle: .module
        )
    }

    static var relayRefusedAction: String {
        String(localized: "relay_refused_action", defaultValue: "Replace your vault's keys", bundle: .module)
    }

    /// (VAULT-MESSAGING §3.4.1 rule C; NEW TEXTS, owner approval needed) The two lasting warnings about the vault's keys: the
    /// desktop's texts of vettid-desktop#186 with the device changed for the phone; the unconfirmed one's remedy is the owner's (a
    /// recovery, no button). Each is one text, here.
    static var vaultKeysConflictTitle: String {
        String(localized: "vault_keys_conflict_title", defaultValue: "Another copy of your vault may be in use", bundle: .module)
    }

    static var vaultKeysConflictBody: String {
        String(
            localized: "vault_keys_conflict_body",
            defaultValue: "This phone was given two different new keys for your vault. Replace your vault's keys.",
            bundle: .module
        )
    }

    static var vaultKeysUnconfirmedTitle: String {
        String(localized: "vault_keys_unconfirmed_title", defaultValue: "This phone can't confirm your vault's new keys", bundle: .module)
    }

    static var vaultKeysUnconfirmedBody: String {
        String(
            localized: "vault_keys_unconfirmed_body",
            defaultValue: "It may stop working. If it does, start a recovery on the account site.",
            bundle: .module
        )
    }

    /// (Release R, ANDROID-PLAN "Transfer") The offer to rotate after a PIN or password change.
    static var rotateOffer: String {
        String(
            localized: "rotate_offer",
            defaultValue: "You can now rotate your vault's keys: every older copy of your credential stops working.",
            bundle: .module
        )
    }

    static var rotateOfferAction: String {
        String(localized: "rotate_offer_action", defaultValue: "Rotate now", bundle: .module)
    }

    static func drawerVersion(_ a0: String, _ a1: Int) -> String {
        String(localized: "drawer_version", defaultValue: "VettID \(a0) (\(a1))", bundle: .module)
    }

    static var accountPlaceholderName: String {
        String(localized: "account_placeholder_name", defaultValue: "VettID member", bundle: .module)
    }

    static var accountEmail: String {
        String(localized: "account_email", defaultValue: "Email address", bundle: .module)
    }

    static var accountEmailNote: String {
        String(localized: "account_email_note", defaultValue: "Only you see this address.", bundle: .module)
    }

    static var accountOptions: String {
        String(localized: "account_options", defaultValue: "Options", bundle: .module)
    }

    static var accountNames: String {
        String(localized: "account_names", defaultValue: "VettID account name", bundle: .module)
    }

    static var accountNamesNote: String {
        String(localized: "account_names_note", defaultValue: "Your connections see this name", bundle: .module)
    }

    static var accountNamesNone: String {
        String(localized: "account_names_none", defaultValue: "Shown once your vault has heard from your account", bundle: .module)
    }

    static var accountChangeName: String {
        String(localized: "account_change_name", defaultValue: "Change name", bundle: .module)
    }

    static var accountChangeNameBody: String {
        String(localized: "account_change_name_body", defaultValue: "Only here, in the app, with your PIN and password", bundle: .module)
    }

    static var accountSharedProfile: String {
        String(localized: "account_shared_profile", defaultValue: "Shared profile", bundle: .module)
    }

    static var accountSharedProfileBody: String {
        String(localized: "account_shared_profile_body", defaultValue: "Display name and what your connections see", bundle: .module)
    }

    static var accountVaultStatus: String {
        String(localized: "account_vault_status", defaultValue: "Vault status", bundle: .module)
    }

    static var accountVaultStatusValue: String {
        String(localized: "account_vault_status_value", defaultValue: "Unlocked", bundle: .module)
    }

    static var accountLockVault: String {
        String(localized: "account_lock_vault", defaultValue: "Lock vault", bundle: .module)
    }

    static var accountLockVaultBody: String {
        String(
            localized: "account_lock_vault_body",
            defaultValue: "Locks your vault now. You need your PIN to open it again.",
            bundle: .module
        )
    }

    static var accountPortal: String {
        String(localized: "account_portal", defaultValue: "Open account portal", bundle: .module)
    }

    static var accountPortalBody: String {
        String(localized: "account_portal_body", defaultValue: "Membership, subscription and terms are changed there", bundle: .module)
    }

    static var accountMembership: String {
        String(localized: "account_membership", defaultValue: "Membership", bundle: .module)
    }

    static var accountMembershipMember: String {
        String(localized: "account_membership_member", defaultValue: "Member", bundle: .module)
    }

    static var accountMembershipRegistered: String {
        String(localized: "account_membership_registered", defaultValue: "Registered, not yet a member", bundle: .module)
    }

    static var accountMembershipCanceled: String {
        String(localized: "account_membership_canceled", defaultValue: "Account canceled", bundle: .module)
    }

    static func accountMembershipCanceledUntil(_ s: String) -> String {
        String(
            localized: "account_membership_canceled_until",
            defaultValue: "Account canceled: your vault is deleted on \(s)",
            bundle: .module
        )
    }

    static var accountMembershipUnknown: String {
        String(localized: "account_membership_unknown", defaultValue: "VettID account", bundle: .module)
    }

    static var accountMembershipWaiting: String {
        String(localized: "account_membership_waiting", defaultValue: "Shown once your vault has heard from your account", bundle: .module)
    }

    static var accountSubscription: String {
        String(localized: "account_subscription", defaultValue: "Subscription", bundle: .module)
    }

    static var accountSubscriptionNone: String {
        String(localized: "account_subscription_none", defaultValue: "No subscription", bundle: .module)
    }

    static var accountSubscriptionDefaultName: String {
        String(localized: "account_subscription_default_name", defaultValue: "Subscription", bundle: .module)
    }

    static func accountSubscriptionTrial(_ s: String) -> String {
        String(localized: "account_subscription_trial", defaultValue: "\(s): trial", bundle: .module)
    }

    static func accountSubscriptionTrialUntil(_ a0: String, _ a1: String) -> String {
        String(localized: "account_subscription_trial_until", defaultValue: "\(a0): trial until \(a1)", bundle: .module)
    }

    static func accountSubscriptionActive(_ s: String) -> String {
        String(localized: "account_subscription_active", defaultValue: "\(s): active", bundle: .module)
    }

    static func accountSubscriptionActiveUntil(_ a0: String, _ a1: String) -> String {
        String(localized: "account_subscription_active_until", defaultValue: "\(a0): active until \(a1)", bundle: .module)
    }

    static func accountSubscriptionExpired(_ s: String) -> String {
        String(localized: "account_subscription_expired", defaultValue: "\(s): expired", bundle: .module)
    }

    static func accountSubscriptionCanceled(_ s: String) -> String {
        String(localized: "account_subscription_canceled", defaultValue: "\(s): canceled", bundle: .module)
    }

    static var accountTerms: String {
        String(localized: "account_terms", defaultValue: "Terms", bundle: .module)
    }

    static var accountTermsNeeded: String {
        String(
            localized: "account_terms_needed",
            defaultValue: "Updated terms are waiting: accept them on the account site",
            bundle: .module
        )
    }

    static var accountVoting: String {
        String(localized: "account_voting", defaultValue: "Voting rights", bundle: .module)
    }

    static var accountVotingYes: String {
        String(localized: "account_voting_yes", defaultValue: "Yes", bundle: .module)
    }

    static var accountVotingNo: String {
        String(localized: "account_voting_no", defaultValue: "No", bundle: .module)
    }

    static func ownerCheckWarning(_ s: String) -> String {
        String(localized: "owner_check_warning", defaultValue: "Your daily check is due at \(s).", bundle: .module)
    }

    static var ownerCheckWarningSoon: String {
        String(localized: "owner_check_warning_soon", defaultValue: "Your daily check is due within the hour.", bundle: .module)
    }

    /// ``ownerCheckWarningSoon`` on a scaled vault: [ahead], the early warning's hour at the vault's time scale
    /// (STAGING-TIME-SCALE S2; the owner's decision of 2026-10-19). The key is chosen; not in the spec.
    static func ownerCheckWarningSoonScaled(_ ahead: String) -> String {
        String(localized: "owner_check_warning_soon_scaled", defaultValue: "Your daily check is due within \(ahead).", bundle: .module)
    }

    static var ownerCheckNow: String {
        String(localized: "owner_check_now", defaultValue: "Check now", bundle: .module)
    }

    static var ownerCheckHoldOff: String {
        String(localized: "owner_check_hold_off", defaultValue: "The hold is off.", bundle: .module)
    }

    static func ownerCheckHoldOffUntil(_ s: String) -> String {
        String(localized: "owner_check_hold_off_until", defaultValue: "The hold is off until \(s).", bundle: .module)
    }

    static var ownerCheckHoldOn: String {
        String(localized: "owner_check_hold_on", defaultValue: "Turn on", bundle: .module)
    }

    static var ownerCheckNoticeOk: String {
        String(localized: "owner_check_notice_ok", defaultValue: "OK", bundle: .module)
    }

    static var ownerCheckNoticeLocked: String {
        String(localized: "owner_check_notice_locked", defaultValue: "Your vault locked after ten wrong daily checks.", bundle: .module)
    }

    static var ownerCheckNoticeFailedPin: String {
        String(localized: "owner_check_notice_failed_pin", defaultValue: "A PIN check failed: wrong PIN.", bundle: .module)
    }

    /// A failed check whose `ref` is neither `pin` nor `password` (the vault sends only those two today).
    static var ownerCheckNoticeFailed: String {
        String(localized: "owner_check_notice_failed", defaultValue: "A daily check failed.", bundle: .module)
    }

    static var ownerCheckNoticeFailedPassword: String {
        String(
            localized: "owner_check_notice_failed_password",
            defaultValue: "A daily check failed: wrong credential password.",
            bundle: .module
        )
    }

    static var ownerCheckNoticeHoldOff: String {
        String(localized: "owner_check_notice_hold_off", defaultValue: "The hold was turned off.", bundle: .module)
    }

    static func ownerCheckNoticeHoldOffUntil(_ s: String) -> String {
        String(localized: "owner_check_notice_hold_off_until", defaultValue: "The hold was turned off until \(s).", bundle: .module)
    }

    static var ownerCheckNoticeHoldOn: String {
        String(localized: "owner_check_notice_hold_on", defaultValue: "The hold was turned back on.", bundle: .module)
    }

    static var ownerCheckNoticeHoldExpired: String {
        String(localized: "owner_check_notice_hold_expired", defaultValue: "The hold is back on: its end date passed.", bundle: .module)
    }

    static func ownerCheckNoticeAt(_ a0: String, _ a1: String) -> String {
        String(localized: "owner_check_notice_at", defaultValue: "\(a0) (\(a1))", bundle: .module)
    }

    static func ownerCheckNoticeMore(_ a0: String, _ a1: Int) -> String {
        String(localized: "owner_check_notice_more", defaultValue: "\(a0) And \(a1) more.", bundle: .module)
    }

    static var ownercheckPresenceTitle: String {
        String(localized: "ownercheck_presence_title", defaultValue: "Your vault could not record that you were here.", bundle: .module)
    }

    /// ANDROID-PLAN §4 "Recovery and unlock from release R", "Owner check and status", verbatim: the text in real time.
    static var ownercheckPresenceBody: String {
        String(
            localized: "ownercheck_presence_body",
            defaultValue: """
                If this stays for three days, your vault is no longer protected against a recovery started by someone \
                else. Try again later. If it does not go away, contact VettID.
                """,
            bundle: .module
        )
    }
    /// The same on a scaled vault: [quiet], the recovery quiet period at the vault's time scale (STAGING-TIME-SCALE S7;
    /// the owner's decision of 2026-10-19). The key is chosen; not in the spec.
    static func ownercheckPresenceBodyScaled(_ quiet: String) -> String {
        String(
            localized: "ownercheck_presence_body_scaled",
            defaultValue: """
                If this stays for \(quiet), your vault is no longer protected against a recovery started by someone \
                else. Try again later. If it does not go away, contact VettID.
                """,
            bundle: .module
        )
    }

    static var comingLater: String {
        String(
            localized: "ios_shell_coming_later",
            defaultValue: "This part of VettID is not in the iPhone app yet. It comes with a later update.",
            bundle: .module
        )
    }
}

// The release banner's texts: vettid-android's `release_banner_*`, word for word.
extension ShellStrings {
    static func releaseBannerAvailable(_ release: Int) -> String {
        String(
            localized: "release_banner_available", defaultValue: "A new vault release is available (release \(release)).", bundle: .module
        )
    }
    static func releaseBannerEnding(_ date: String) -> String {
        String(
            localized: "release_banner_ending", defaultValue: "Your vault's release ends on \(date). Update now to keep your vault.",
            bundle: .module
        )
    }
    static var releaseBannerEndingSoon: String {
        String(
            localized: "release_banner_ending_soon", defaultValue: "Your vault's release is ending. Update now to keep your vault.",
            bundle: .module
        )
    }
    static var releaseBannerEnded: String {
        String(
            localized: "release_banner_ended", defaultValue: "Your vault's release has ended. Update now to keep your vault.",
            bundle: .module
        )
    }
    static var releaseBannerUpdate: String {
        String(localized: "release_banner_update", defaultValue: "Update now", bundle: .module)
    }
}
