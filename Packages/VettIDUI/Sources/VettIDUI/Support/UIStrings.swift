import Foundation

/// The package's texts, from `Resources/Localizable.xcstrings`. Keys are the Android string names
/// (vettid-android `core/ui/src/main/res/values/strings.xml`); the English values are the same.
enum UIStrings {
    static var openMenu: String { String(localized: "core_ui_cd_open_menu", defaultValue: "Open navigation menu", bundle: .module) }
    /// iPhone only: Android's drawer takes Material's own text.
    static var closeMenu: String {
        String(localized: "ios_core_ui_cd_close_menu", defaultValue: "Close navigation menu", bundle: .module)
    }
    static var search: String { String(localized: "core_ui_cd_search", defaultValue: "Search", bundle: .module) }
    static var closeSearch: String { String(localized: "core_ui_cd_close_search", defaultValue: "Close search", bundle: .module) }
    static var dismiss: String { String(localized: "core_ui_cd_dismiss", defaultValue: "Dismiss", bundle: .module) }
    static var clearSearch: String {
        String(localized: "core_ui_cd_clear_search", defaultValue: "Clear and close search", bundle: .module)
    }
    static func account(_ name: String) -> String {
        String(localized: "core_ui_cd_account", defaultValue: "Account: \(name)", bundle: .module)
    }
    static func showSecret(_ label: String) -> String {
        String(localized: "core_ui_cd_show_secret", defaultValue: "Show \(label)", bundle: .module)
    }
    static func hideSecret(_ label: String) -> String {
        String(localized: "core_ui_cd_hide_secret", defaultValue: "Hide \(label)", bundle: .module)
    }
    /// iOS-only (IOS-PLAN §14 "Capture hiding").
    static var captureHidden: String {
        String(localized: "ios_capture_hidden", defaultValue: "Hidden while your screen is being recorded or shared.", bundle: .module)
    }
    /// iOS-only: the PIN keypad's delete key (IOS-PLAN ID11; Android types the PIN on the system keyboard).
    static var keypadDelete: String { String(localized: "ios_keypad_delete", defaultValue: "Delete", bundle: .module) }
    /// iOS-only: the keypad's dots, read with how many digits are typed ("Digits entered, 3"; chosen; not in the spec).
    static var keypadEntered: String { String(localized: "ios_keypad_entered", defaultValue: "Digits entered", bundle: .module) }
    static var back: String { String(localized: "core_ui_cd_back", defaultValue: "Back", bundle: .module) }
    static var logo: String { String(localized: "core_ui_cd_logo", defaultValue: "VettID", bundle: .module) }
    static var cancel: String { String(localized: "core_ui_cancel", defaultValue: "Cancel", bundle: .module) }
    static var scannerNoCamera: String {
        String(
            localized: "core_ui_scanner_no_camera",
            defaultValue: "This device has no camera that VettID can use. Type or paste the code instead.",
            bundle: .module
        )
    }
    static func badgeCount(_ count: Int) -> String {
        String(localized: "core_ui_badge_count", defaultValue: "\(count) pending", bundle: .module)
    }
    static var notifications: String { String(localized: "core_ui_notifications", defaultValue: "Notifications", bundle: .module) }
    static func notificationsUnread(_ count: Int) -> String {
        String(localized: "core_ui_notifications_unread", defaultValue: "Notifications, \(count) unread", bundle: .module)
    }
    /// The approvals indicator (ID19; the Android texts the owner approved, GC #17779).
    static func approvalsIndicator(_ count: Int) -> String {
        String(localized: "approvals_indicator_description", defaultValue: "Approvals, \(count) waiting", bundle: .module)
    }
    static func approvalsIndicatorUrgent(_ count: Int, label: String, time: String) -> String {
        String(
            localized: "approvals_indicator_description_urgent",
            defaultValue: "Approvals, \(count) waiting. \(label) expires in \(time)",
            bundle: .module
        )
    }
    /// The polite announcement that the soonest time-critical request is running out (IOS-PLAN §14 `approval_expires_announce`;
    /// placeholder text).
    static func approvalsExpiresAnnounce(label: String, time: String) -> String {
        String(localized: "approvals_expires_announce", defaultValue: "\(label) expires in \(time)", bundle: .module)
    }
    static func approvalsIndicatorTime(_ minutes: Int64, _ seconds: Int64) -> String {
        String(format: "%lld:%02lld", minutes, seconds)
    }
    static func notificationsUnreadUrgent(_ count: Int) -> String {
        String(
            localized: "core_ui_notifications_unread_urgent",
            defaultValue: "Notifications, \(count) unread, one is urgent",
            bundle: .module
        )
    }
    static func filterOn(_ label: String) -> String {
        String(localized: "core_ui_filter_on", defaultValue: "\(label) filter on", bundle: .module)
    }
    static func filterOff(_ label: String) -> String {
        String(localized: "core_ui_filter_off", defaultValue: "\(label) filter off", bundle: .module)
    }
    static func favoriteAdd(_ name: String) -> String {
        String(localized: "core_ui_favorite_add", defaultValue: "Add \(name) to favorites", bundle: .module)
    }
    static func favoriteRemove(_ name: String) -> String {
        String(localized: "core_ui_favorite_remove", defaultValue: "Remove \(name) from favorites", bundle: .module)
    }
    static func strength(_ label: String) -> String {
        String(localized: "core_ui_cd_strength", defaultValue: "Password strength: \(label)", bundle: .module)
    }
    static var stepPending: String { String(localized: "core_ui_step_pending", defaultValue: "waiting", bundle: .module) }
    static var stepActive: String { String(localized: "core_ui_step_active", defaultValue: "in progress", bundle: .module) }
    static var stepDone: String { String(localized: "core_ui_step_done", defaultValue: "done", bundle: .module) }
    static var stepFailed: String { String(localized: "core_ui_step_failed", defaultValue: "failed", bundle: .module) }
    static func safetyCode(_ spokenDigits: String) -> String {
        String(localized: "core_ui_cd_safety_code", defaultValue: "Safety code \(spokenDigits)", bundle: .module)
    }
    static var clear: String { String(localized: "core_ui_clear", defaultValue: "Clear", bundle: .module) }
    static var clearFilters: String { String(localized: "core_ui_cd_clear_filters", defaultValue: "Clear filters", bundle: .module) }
    static func tagsMore(_ count: Int) -> String {
        String(localized: "core_ui_tags_more", defaultValue: "+\(count)", bundle: .module)
    }
    static func tagsMoreDescription(_ count: Int) -> String {
        String(localized: "core_ui_cd_tags_more", defaultValue: "\(count) more tags", bundle: .module)
    }
}
