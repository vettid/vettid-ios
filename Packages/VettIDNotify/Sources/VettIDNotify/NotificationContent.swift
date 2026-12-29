import Foundation
import VettIDData
import VettIDVault

/// A notification as the app builds it: [id] (an item's `item_id`), the [category], the texts, and the lock screen's
/// [publicTitle]. [names]: it names a connection, a device or an item, so it goes when the vault locks or is held
/// (ANDROID-PLAN §4 Notification modes 8). [itemID]: a tap opens that item. [update]: it replaces one still showing,
/// without sound (vettid-android's `alertOnce`). Built in memory; nothing of it is kept by the app.
public struct LocalNotification: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var id: String
    public var category: NotifyCategory
    public var title: String
    public var body: String?
    public var publicTitle: String
    public var itemID: String?
    public var names = false
    public var update = false
    /// A request's feed item: its kind, `ref` and connection, by which the app chooses its banner (IOS-PLAN 0.1.95 §4.12); nil
    /// for any other item.
    public var request: RequestMark?
    /// This process's posting of the item's notification (``FeedNotifier/posting(_:)``), carried with it so that an answer
    /// for it is never taken for a later posting that replaced it in place; nil when not set.
    public var posting: Int?

    public init(
        id: String, category: NotifyCategory, title: String, body: String? = nil, publicTitle: String, itemID: String? = nil,
        names: Bool = false
    ) {
        self.id = id
        self.category = category
        self.title = title
        self.body = body
        self.publicTitle = publicTitle
        self.itemID = itemID
        self.names = names
    }

    /// Never the texts: they name people and may hold message text.
    public var description: String { "LocalNotification(\(category.rawValue))" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [:]) }
}

/// What a request's notification carries for the choice of its banner (IOS-PLAN 0.1.95 §4.12): the feed item's kind, `ref`
/// and connection, whether it is §6.7's replay of a waiting ask (0.1.76), and [laterAsk] for a batch's later ask.
public struct RequestMark: Equatable, Sendable {
    public var kind: String
    public var ref: String
    public var connectionID: String?
    public var replay = false
    /// A batch's later ask (VAULT-MESSAGING §10.4.1): the batch item's `count` that this arrival brought, 2 or more; nil for
    /// a first ask. Before phase P the item names no later ask (it keeps the first ask's `ref`), so this count is never linked
    /// to one ask: its notification is answered by the in-app banner its count got when it was taken with its connection's
    /// new asks, one count per new ask (chosen; not in the spec: how a later ask's notification is judged before phase P).
    public var laterAsk: Int?

    public init(kind: String, ref: String, connectionID: String?, replay: Bool = false, laterAsk: Int? = nil) {
        self.kind = kind
        self.ref = ref
        self.connectionID = connectionID
        self.replay = replay
        self.laterAsk = laterAsk
    }
}

/// What a feed item's notification says, by the member's choice of **Show in notifications** (ANDROID-PLAN §4
/// Notification modes 8): ``NotificationPreviews/names`` the connection's "First Last" (or the device) and the kind, never
/// message text, item names or values, tags or amounts; ``NotificationPreviews/namesAndText`` adds the message text
/// (decrypted on the phone) and item names, never values; ``NotificationPreviews/nothing`` "New activity in VettID". The
/// member's email never appears. Mirrors vettid-android `NotificationContent`.
public enum NotificationContent {
    public static func of(
        _ item: FeedItem, category: NotifyCategory, previews: NotificationPreviews, names: FeedNames, messageText: String? = nil
    ) -> LocalNotification {
        let newer = NotificationMapping.needsNewerApp(item) ? NotifyStrings.newerApp : nil
        // The undelivered and the storage items (VAULT-MESSAGING 0.101.4 §7.5, §8.3) are whole sentences: a title shows one
        // line, so the sentence is the text and the title the plain "New activity in VettID". Mirrors vettid-android #530.
        if previews != .nothing, FeedKinds.isSentence(item.kind) {
            return LocalNotification(
                id: item.itemID, category: category, title: NotifyStrings.publicActivity, body: FeedKinds.title(item, names),
                publicTitle: category.publicTitle, itemID: item.itemID, names: true
            )
        }
        switch previews {
        case .nothing:
            return LocalNotification(
                id: item.itemID, category: category, title: NotifyStrings.publicActivity, publicTitle: category.publicTitle,
                itemID: item.itemID
            )
        case .names:
            return LocalNotification(
                id: item.itemID, category: category, title: FeedKinds.title(item, names, details: false), body: newer,
                publicTitle: category.publicTitle, itemID: item.itemID, names: true
            )
        case .namesAndText:
            let text = item.kind == "message.received" ? messageText : nil
            return LocalNotification(
                id: item.itemID, category: category, title: FeedKinds.title(item, names),
                body: text ?? newer ?? FeedKinds.supporting(item, names), publicTitle: category.publicTitle, itemID: item.itemID,
                names: true
            )
        }
    }

    /// A received message's text for a notification: the first line that shows something, cleaned and isolated
    /// (VAULT-MESSAGING §10.8 step 6); "Photo" for a photo with nothing to show, "Photo: <caption>" otherwise; nil for a
    /// text with nothing to show. Mirrors vettid-android `notifyMessageText`.
    public static func messageText(_ text: String, photo: Bool) -> String? {
        let line = AccountNames.firstLineIsolated(text)
        guard photo else { return line }
        guard let line else { return NotifyStrings.photo }
        return NotifyStrings.photoCaption(line)
    }
}

/// The texts of the notifications, Android's `core/notify` strings word for word.
enum NotifyStrings {
    static var publicActivity: String { text("notify_public_activity", "New activity in VettID") }
    static var publicAttention: String { text("notify_public_attention", "VettID needs your attention") }
    static var newerApp: String { text("notify_newer_app", "Open VettID on a newer version") }
    static var photo: String { text("notify_photo", "Photo") }
    static func photoCaption(_ caption: String) -> String { String(format: text("notify_photo_caption", "Photo: %@"), caption) }

    private static func text(_ key: String, _ english: String) -> String {
        Bundle.module.localizedString(forKey: key, value: english, table: nil)
    }
}
