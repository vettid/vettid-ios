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

    public init(
        identifier: String, category: NotifyCategory, title: String, body: String? = nil, names: Bool = false, itemID: String? = nil
    ) {
        self.identifier = identifier
        self.category = category
        self.title = title
        self.body = body
        self.names = names
        self.itemID = names ? itemID : nil
    }

    /// The category's sound (a bundled file, set here, never from a payload; nil: none).
    public var sound: String? { category.sound }
    public var level: NotifyLevel { category.level }
    /// One thread per category (PUSH-GATEWAY §11.2 step 4).
    public var threadIdentifier: String { category.identifier }

    /// The notification's `userInfo`: the marks of a notification that names (the item a tap opens, and the removal's mark); none
    /// for one that does not.
    public var userInfo: [AnyHashable: Any] {
        var info: [AnyHashable: Any] = [:]
        if names { info[PushPayload.namesKey] = true }
        if let itemID { info[PushPayload.itemKey] = itemID }
        return info
    }

    public var description: String { "WakeNotification(\(category.rawValue))" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [:]) }

    #if canImport(UserNotifications)
    /// The content to hand to the system: the category (its hidden-previews placeholder is the app's), the sound, the interruption
    /// level and the thread, set here. The Time Sensitive level takes effect only where the app has the capability; without it the
    /// system shows the notification as active.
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
