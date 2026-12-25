#if os(iOS)
import Foundation
import UserNotifications
import VettIDData

/// What the poster asks of the notification center (`UNUserNotificationCenter`; a fake in tests).
@MainActor
public protocol NotificationCenterOps: AnyObject {
    /// Adds [request]; [landed] is called once the center answered (on its own queue), with whether it took it.
    func add(_ request: UNNotificationRequest, landed: @escaping @Sendable (Bool) -> Void)
    func removePending(_ ids: [String])
    func removeDelivered(_ ids: [String])
    /// The delivered notifications: identifier and `userInfo`.
    func delivered() async -> [(String, [AnyHashable: Any])]
}

extension UNUserNotificationCenter: NotificationCenterOps {
    public func add(_ request: UNNotificationRequest, landed: @escaping @Sendable (Bool) -> Void) {
        add(request, withCompletionHandler: { @Sendable error in landed(error == nil) })
    }

    public func removePending(_ ids: [String]) { removePendingNotificationRequests(withIdentifiers: ids) }

    public func removeDelivered(_ ids: [String]) { removeDeliveredNotifications(withIdentifiers: ids) }

    public func delivered() async -> [(String, [AnyHashable: Any])] {
        await deliveredNotifications().map { ($0.request.identifier, $0.request.content.userInfo) }
    }
}

/// ``NotificationPoster`` over the notification center (IOS-PLAN §6.7): each notification in its category, with the
/// category's sound (bundled, set here, never from a payload) and level, and its item's `item_id` as identifier and in
/// `userInfo` (the tap's target; the leftovers' mark). An update replaces the one showing without sound. Nothing is logged.
///
/// The center answers adds on its own queue, so the poster keeps each add under way: one removed, or overtaken by a sweep
/// (a lock, a hold, a wipe), while under way goes once it lands; one replaced by a later add of the same identifier is the
/// later add's business. A sweep keeps what it did not ask about: the adds under way and those posted after it began.
@MainActor
public final class SystemNotificationPoster: NotificationPoster {
    /// The `userInfo` key holding a feed item notification's `item_id`.
    public nonisolated static let itemKey = "vettid.feed_item"
    /// The `userInfo` keys of a request's notification (IOS-PLAN 0.1.95 §4.12): its feed item's kind, `ref` and connection,
    /// the mark of §6.7's replay (0.1.76), and a batch's later ask's count (``RequestMark/laterAsk``).
    public nonisolated static let kindKey = PushPayload.kindKey
    public nonisolated static let refKey = PushPayload.refKey
    /// The connection, so that a batch's notification is judged by its batch (VAULT-MESSAGING §10.4.1; chosen; not in the
    /// spec: §4.12 names only the `ref` in `userInfo`).
    public nonisolated static let connectionKey = PushPayload.connectionKey
    public nonisolated static let replayKey = "vettid.replay"
    public nonisolated static let laterAskKey = PushPayload.laterAskKey
    /// The `userInfo` key holding a feed item notification's posting number (``LocalNotification/posting``, set by
    /// ``FeedNotifier`` as it posts): read by the app's `willPresent` (``posting(_:)``), which answers and removes a request's
    /// notification only while that posting is still the item's current one.
    public nonisolated static let postingKey = "vettid.posting"

    private struct Add {
        let token: Int
        let sweep: Int
    }

    private let center: any NotificationCenterOps
    /// Bumped by each sweep: an add still under way when one ran is removed once it lands.
    private var sweeps = 0
    /// Bumped by each post.
    private var posts = 0
    /// The adds under way, by identifier: the latest add's token and the sweep count when it was asked.
    private var adding: [String: Add] = [:]
    /// Removed while their add was under way.
    private var removedWhileAdding = Set<String>()
    /// The post count when each identifier was last posted (a sweep keeps those posted after it began).
    private var postedAt: [String: Int] = [:]

    public init(center: any NotificationCenterOps = UNUserNotificationCenter.current()) {
        self.center = center
    }

    /// The categories, registered at launch: what the lock screen says while previews are hidden.
    public static var categories: Set<UNNotificationCategory> {
        Set(NotifyCategory.allCases.map { c in
            UNNotificationCategory(
                identifier: c.identifier, actions: [], intentIdentifiers: [], hiddenPreviewsBodyPlaceholder: c.publicTitle,
                options: []
            )
        })
    }

    /// The feed item a delivered notification opens; nil for any other notification.
    public nonisolated static func itemID(_ userInfo: [AnyHashable: Any]) -> String? { userInfo[itemKey] as? String }

    /// The request a notification is for; nil for any other notification.
    public nonisolated static func request(_ userInfo: [AnyHashable: Any]) -> RequestMark? {
        guard let kind = userInfo[kindKey] as? String, let ref = userInfo[refKey] as? String else { return nil }
        return RequestMark(
            kind: kind, ref: ref, connectionID: userInfo[connectionKey] as? String, replay: userInfo[replayKey] as? Bool ?? false,
            laterAsk: userInfo[laterAskKey] as? Int
        )
    }

    /// The posting a delivered notification is (``LocalNotification/posting``); nil when it carries none.
    public nonisolated static func posting(_ userInfo: [AnyHashable: Any]) -> Int? { userInfo[postingKey] as? Int }

    /// The `userInfo` of [n]: its item, its posting, and for a request what ``request(_:)`` reads.
    nonisolated static func userInfo(_ n: LocalNotification) -> [AnyHashable: Any] {
        var info: [AnyHashable: Any] = [:]
        if let item = n.itemID { info[itemKey] = item }
        if let p = n.posting { info[postingKey] = p }
        if n.names { info[PushPayload.namesKey] = true }
        if let r = n.request {
            info[kindKey] = r.kind
            info[refKey] = r.ref
            if let c = r.connectionID { info[connectionKey] = c }
            if r.replay { info[replayKey] = true }
            if let n = r.laterAsk { info[laterAskKey] = n }
        }
        return info
    }

    /// How a notification shows while the app is in the foreground: a banner with its sound, except a passive one (Vault
    /// activity, and an update in place), which goes to the list only.
    public nonisolated static func presentation(_ level: UNNotificationInterruptionLevel) -> UNNotificationPresentationOptions {
        level == .passive ? [.list] : [.banner, .list, .sound]
    }

    public func post(_ n: LocalNotification, added: @escaping @MainActor (Bool) -> Void) {
        let content = UNMutableNotificationContent()
        content.title = n.title
        if let body = n.body { content.body = body }
        content.categoryIdentifier = n.category.identifier
        content.threadIdentifier = n.category.identifier
        content.userInfo = Self.userInfo(n)
        if n.update {
            content.interruptionLevel = .passive
        } else {
            content.sound = n.category.sound.map { UNNotificationSound(named: UNNotificationSoundName($0)) }
            content.interruptionLevel = switch n.category.level {
            case .passive: .passive
            case .active: .active
            case .timeSensitive: .timeSensitive
            }
        }
        let request = UNNotificationRequest(identifier: n.id, content: content, trigger: nil)
        let id = n.id
        posts += 1
        let token = posts
        adding[id] = Add(token: token, sweep: sweeps)
        postedAt[id] = posts
        removedWhileAdding.remove(id)
        // Asked now, in this main-actor job, so that a removal made after it (a lock, "Nothing") reaches the center after the
        // add; the answer comes on the center's own queue and hops back.
        center.add(request) { @Sendable ok in
            Task { @MainActor [weak self] in
                // Taken by the center and still wanted: a removal or a sweep while it was under way, or a later add of the
                // same identifier, took it away.
                added(self?.added(id, token: token, took: ok) ?? false)
            }
        }
    }

    /// An add landed: if it was removed, or a sweep ran, while it was under way, it goes now (the removal at a lock or a
    /// wipe must not be overtaken by an add it did not see). An earlier add of an identifier posted again is ignored.
    private func added(_ id: String, token: Int, took: Bool) -> Bool {
        guard let add = adding[id], add.token == token else { return false }
        adding[id] = nil
        if removedWhileAdding.remove(id) != nil || add.sweep != sweeps {
            postedAt[id] = nil
            center.removePending([id])
            center.removeDelivered([id])
            return false
        }
        return took
    }

    public func remove(_ ids: [String]) {
        for id in ids {
            if adding[id] != nil { removedWhileAdding.insert(id) }
            postedAt[id] = nil
        }
        center.removePending(ids)
        center.removeDelivered(ids)
    }

    /// Only delivered notifications are looked for: the app schedules no pending notification (every one is posted at once, with no
    /// trigger), and the extension's are delivered ones, so there is nothing pending to remove for a lock, a hold or the cover.
    public func removeLeftovers() {
        sweeps += 1
        let since = posts
        Task { @MainActor [weak self] in
            guard let self else { return }
            let ids = Self.itemIDs(await center.delivered()).filter { id in
                // An add under way is the add's business; one posted after the sweep began is wanted.
                adding[id] == nil && (postedAt[id] ?? 0) <= since
            }
            if !ids.isEmpty { center.removeDelivered(ids) }
        }
    }

    public func removeExtensionCopies(ofItems itemIDs: Set<String>) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let ids = Self.extensionCopies(of: itemIDs, await center.delivered())
            if !ids.isEmpty { center.removeDelivered(ids) }
        }
    }

    public func removeExtensionSummaries(of categories: Set<NotifyCategory>) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let ids = Self.extensionSummaries(of: categories, await center.delivered())
            if !ids.isEmpty { center.removeDelivered(ids) }
        }
    }

    /// The identifiers of the extension's summaries of [categories] among [delivered]: marked as the extension's, with the category.
    nonisolated static func extensionSummaries(
        of categories: Set<NotifyCategory>, _ delivered: [(String, [AnyHashable: Any])]
    ) -> [String] {
        let raw = Set(categories.map(\.rawValue))
        return delivered.filter { d in
            PushPayload.isExtensions(d.1) && (d.1[PushPayload.summaryKey] as? String).map(raw.contains) == true
        }.map(\.0)
    }

    /// The identifiers of the extension's notifications of [itemIDs] among [delivered]: marked as the extension's and keyed to one of
    /// the items (the app's own notification of an item carries the key but not the mark).
    nonisolated static func extensionCopies(of itemIDs: Set<String>, _ delivered: [(String, [AnyHashable: Any])]) -> [String] {
        delivered.filter { d in
            PushPayload.isExtensions(d.1) && (d.1[PushPayload.itemKey] as? String).map(itemIDs.contains) == true
        }.map(\.0)
    }

    /// The feed item notifications among [delivered] (identifier, `userInfo`), and any other that carries names or message text
    /// (``PushPayload/namesKey``, which the notification service extension's notifications also carry): the others are kept.
    nonisolated static func itemIDs(_ delivered: [(String, [AnyHashable: Any])]) -> [String] {
        delivered.filter { itemID($0.1) != nil || PushPayload.carriesNames($0.1) }.map(\.0)
    }
}
#endif
