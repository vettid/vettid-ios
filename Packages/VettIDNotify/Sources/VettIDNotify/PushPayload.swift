import Foundation
import VettIDVault

/// What a remote notification of Apple push is (PUSH-GATEWAY §5.1, §6, §11.2; mirrors vettid-android `PushChallenge.classify`):
///
/// - a **challenge**: the registration's background push, `{"aps":{"content-available":1},"c":"<code>"}`, with a top-level `c`
///   and no `aps.alert`; shown to nobody. Its code is 1 to 64 characters of the base64url alphabet, anything else is dropped.
/// - a **wake**: the alert push the gateway sends for new activity, `aps.alert.loc-key` `WAKE_FALLBACK`, no item of the feed in
///   its `userInfo` (the app's own local notifications carry `vettid.feed_item`). The app collects what is new as it does when
///   it is open; while it is in front the wake is not shown (PUSH-GATEWAY §11.2).
///
/// The payload and the code are never logged.
public enum PushPayload: Equatable, Sendable {
    case challenge(String)
    /// A top-level `c` that is not a valid code.
    case invalidChallenge
    case wake
    case other

    /// The `loc-key` of the wake's alert, resolved in the app's main bundle (Localizable): "New activity in VettID".
    public static let wakeKey = "WAKE_FALLBACK"

    /// The `userInfo` key of the app's own notification of a feed item (the poster's, which exists on iOS only; a test holds them equal).
    public static let itemKey = "vettid.feed_item"

    /// The `userInfo` key marking a notification that carries names or message text (IOS-PLAN §6.9, 0.1.98): the app's own poster
    /// and the notification service extension set it to `true`, and the removal at a lock, a hold, a wipe and the cover finds
    /// the notifications to remove by it. A notification without it (the held and locked notices, a public form) is never removed
    /// for that reason.
    public static let namesKey = "vettid.names"

    /// The `userInfo` keys of a request's notification (IOS-PLAN 0.1.95 §4.12): the app's poster and the extension set the same ones.
    public static let kindKey = "vettid.kind"
    public static let refKey = "vettid.ref"
    public static let connectionKey = "vettid.connection"
    public static let laterAskKey = "vettid.later_ask"

    /// The `userInfo` key marking a notification the extension built (all of its notifications carry it). With the app in front the
    /// app hides one only when it has posted that item itself or the item's screen is in front (``FeedNotifier/hides(_:)``); any other
    /// shows with the usual options, since the app's own notifier skips an item the extension notified.
    public static let extensionKey = "vettid.extension"

    /// The `userInfo` key of the extension's summary of several items: its category's raw value. A summary that is a wake's main content
    /// keeps the system's identifier, so the app finds it by this, with the extension's mark, once its category has no unread item.
    public static let summaryKey = "vettid.summary"

    /// The identifier of the extension's notification of one feed item, and of its summary of several items of a category (the
    /// extension builds its identifiers by these, and the app removes them by these when an item is read).
    public static func extensionItemIdentifier(_ itemID: String) -> String { "vettid.item.\(itemID)" }
    public static func extensionSummaryIdentifier(_ category: NotifyCategory) -> String { "vettid.summary.\(category.rawValue)" }

    /// Whether [userInfo] marks a notification that carries names or message text.
    public static func carriesNames(_ userInfo: [AnyHashable: Any]) -> Bool { userInfo[namesKey] as? Bool == true }

    public static func classify(_ userInfo: [AnyHashable: Any]) -> PushPayload {
        let aps = userInfo["aps"] as? [String: Any]
        let alert = aps?["alert"]
        if let c = userInfo["c"], alert == nil {
            guard let code = c as? String, PushChallengeCode.valid(code) else { return .invalidChallenge }
            return .challenge(code)
        }
        guard userInfo[itemKey] == nil, let alert = alert as? [String: Any],
              alert["loc-key"] as? String == wakeKey else { return .other }
        return .wake
    }

    /// Whether a notification about to be shown while the app is in front is the gateway's wake, which is not shown then.
    public static func suppressedInFront(_ userInfo: [AnyHashable: Any]) -> Bool { classify(userInfo) == .wake }

    /// Whether [userInfo] marks a notification the notification service extension built.
    public static func isExtensions(_ userInfo: [AnyHashable: Any]) -> Bool { userInfo[extensionKey] as? Bool == true }
}
