import Foundation
import VettIDNotify
#if canImport(UserNotifications)
import UserNotifications
#endif

/// A notification the extension hands over (PUSH-GATEWAY §11.2 steps 3 and 4): its category (which sets the sound, the
/// interruption level and the thread, IOS-PLAN §6.7), the texts, and whether it carries names or message text, so that the
/// removal at a lock, a hold and the cover finds it (``PushPayload/namesKey``). Built in memory; the texts are never logged.
public struct WakeNotification: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// The identifier of a notification added next to the wake's own (a state notice replaces its predecessor by it).
    public var identifier: String
    public var category: NotifyCategory
    public var title: String
    public var body: String?
    /// It names a connection or a device, or holds message text: the removal at a lock finds it by the mark.
    public var names: Bool
    /// A tap opens that feed item; set only for a notification that names.
    public var itemID: String?
    /// A request's feed item (its kind, `ref` and connection), as the app's own poster marks a request's notification (IOS-PLAN
    /// 0.1.95 §4.12), so that a tap and the app's banner choice treat it as the request. Set only with the item, so only when it names.
    public var request: RequestMark?
    /// What the app judges the item's screen by while it is in front (ids, never names): the item's kind, `ref` and connection, as the
    /// app's notifier would find the item's target. Set only with the item, so only when it names; a request carries them in `request`.
    public var item: ItemMark?
    /// A summary of several items of this category: marked so that the app removes it once the category has no unread item, also
    /// when it is the wake's main content (whose identifier is the system's). It names no item.
    public var summary: Bool

    public struct ItemMark: Equatable, Sendable {
        public var kind: String
        public var ref: String?
        public var connectionID: String?

        public init(kind: String, ref: String?, connectionID: String?) {
            self.kind = kind
            self.ref = ref
            self.connectionID = connectionID
        }
    }

    public init(
        identifier: String, category: NotifyCategory, title: String, body: String? = nil, names: Bool = false, itemID: String? = nil,
        request: RequestMark? = nil, item: ItemMark? = nil, summary: Bool = false
    ) {
        self.identifier = identifier
        self.summary = summary
        self.category = category
        self.title = title
        self.body = body
        self.names = names
        self.itemID = names ? itemID : nil
        self.request = names ? request : nil
        self.item = names ? item : nil
    }

    /// The category's sound (a bundled file, set here, never from a payload; nil: none).
    public var sound: String? { category.sound }
    public var level: NotifyLevel { category.level }
    /// One thread per category (PUSH-GATEWAY §11.2 step 4).
    public var threadIdentifier: String { category.identifier }

    /// The notification's `userInfo`: the extension's mark (the app does not show it while it is in front), and for a notification
    /// that names the marks the removal, a tap and the app in front use: the item, and its kind, `ref` and connection (a request's as the
    /// app's own poster sets them).
    public var userInfo: [AnyHashable: Any] {
        var info: [AnyHashable: Any] = [PushPayload.extensionKey: true]
        if names { info[PushPayload.namesKey] = true }
        if let itemID { info[PushPayload.itemKey] = itemID }
        if summary { info[PushPayload.summaryKey] = category.rawValue }
        if let r = request {
            info[PushPayload.kindKey] = r.kind
            info[PushPayload.refKey] = r.ref
            if let c = r.connectionID { info[PushPayload.connectionKey] = c }
            if let n = r.laterAsk { info[PushPayload.laterAskKey] = n }
        } else if let m = item {
            info[PushPayload.kindKey] = m.kind
            if let r = m.ref { info[PushPayload.refKey] = r }
            if let c = m.connectionID { info[PushPayload.connectionKey] = c }
        }
        return info
    }

    public var description: String { "WakeNotification(\(category.rawValue))" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [:]) }

    #if canImport(UserNotifications)
    /// The content to hand to the system: the category (its hidden-previews placeholder is the app's), the sound, the interruption
    /// level and the thread, set here. The Time Sensitive level takes effect because the app has the capability (its App ID's; the
    /// extension's content counts as the app's notification); without it the system would show the notification as active.
    public func content() -> UNMutableNotificationContent {
        let c = UNMutableNotificationContent()
        c.title = title
        if let body { c.body = body }
        c.categoryIdentifier = category.identifier
        c.threadIdentifier = threadIdentifier
        c.userInfo = userInfo
        c.sound = sound.map { UNNotificationSound(named: UNNotificationSoundName($0)) }
        c.interruptionLevel = switch level {
        case .passive: .passive
        case .active: .active
        case .timeSensitive: .timeSensitive
        }
        return c
    }
    #endif
}
