import Foundation
import VettIDData
import VettIDNotify
import VettIDPushSnapshot
import VettIDVault

/// What the extension may show now (IOS-PLAN §6.9, 0.1.98), from what it read of the snapshot.
public enum WakeMode: Equatable, Sendable {
    /// A usable open part and the cover's time not passed: the narrower of the keys part's setting and the part's flags, and the
    /// names the part carries (none when the part carries no names).
    case open(previews: NotificationPreviews, names: FeedNames)
    /// A usable open part, but the cover's time has passed, or cannot be judged (another boot, no clock): the public form.
    case covered
    /// No usable open part (missing, expired, unreadable, another generation or identity): no names. With the keys part alone
    /// only what the vault sends while held or locked is shown.
    case closed
}

/// What was built for one wake: the notifications, and the feed items they stand for (recorded as notified once handed over).
public struct WakeBuild: Equatable, Sendable {
    public var notifications: [WakeNotification] = []
    public var notified: [FeedItem] = []
}

/// The Content rules (PUSH-GATEWAY §11.2 steps 3 and 4, ANDROID-PLAN §4 Notification modes 8; mirrors vettid-android
/// `NotificationContent` and `FeedNotifier`), over what the wake collected.
public enum WakeContent {
    // MARK: Mode

    /// The narrower of two settings.
    public static func narrower(_ a: PushPreviews, _ b: PushPreviews) -> PushPreviews {
        rank(a) <= rank(b) ? a : b
    }

    private static func rank(_ p: PushPreviews) -> Int {
        switch p {
        case .nothing: 0
        case .names: 1
        case .namesAndText: 2
        }
    }

    /// The previews an open part allows: two flags, never text without names.
    public static func previews(of part: PushOpenPart) -> PushPreviews {
        guard part.previewNames else { return .nothing }
        return part.previewText ? .namesAndText : .names
    }

    /// The mode for what the snapshot holds: [keys] is the keys part's setting; [open] the usable open part or nil;
    /// [coverPassed] whether the cover's time has passed (or cannot be judged).
    public static func mode(setting: PushPreviews, open: PushOpenPart?, coverPassed: Bool) -> WakeMode {
        guard let open else { return .closed }
        if coverPassed { return .covered }
        let shown = narrower(setting, previews(of: open))
        return .open(previews: NotificationPreviews(rawValue: shown.rawValue) ?? .nothing, names: names(of: open))
    }

    /// The names the Content rules show, from the open part: connections' "First Last" and display names, devices' names.
    public static func names(of part: PushOpenPart) -> FeedNames {
        guard part.previewNames, let names = part.names else { return FeedNames() }
        var connections: [String: ConnectionInfo] = [:]
        for c in names.connections {
            var info = ConnectionInfo(id: c.id, name: c.display, state: .active)
            info.firstName = c.first.isEmpty ? nil : c.first
            info.lastName = c.last.isEmpty ? nil : c.last
            connections[c.id] = info
        }
        let devices = Dictionary(names.devices.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
        return FeedNames(connections: connections, devices: devices)
    }

    // MARK: Items

    /// A message's text key: the `message.new` event and the feed item of a received message are matched by it.
    public static func textKey(_ connectionID: String, _ messageID: String) -> String { connectionID + "\u{0}" + messageID }

    /// The feed item of a security alarm: the one item shown with no open part (it names nobody).
    static let alarmKind = "credential.alarm"

    private static let order: [NotifyCategory] = [.security, .ownerCheck, .requests, .messages, .missedCalls, .activity]

    /// The category of highest priority among [categories].
    static func top(_ categories: [NotifyCategory]) -> NotifyCategory {
        order.first { categories.contains($0) } ?? .activity
    }

    /// The notification for the new feed items [items] (those not notified before) in [mode], under the keys part's [setting].
    /// [texts]: the collected `message.new` texts by ``textKey(_:_:)``, already cleaned (``NotificationContent/messageText(_:photo:)``).
    ///
    /// One item is one notification; several are one summary ("3 new messages from Sam Lee"; chosen; not in the spec: the wording
    /// and the grouping, which never carries message text). A public form says only the category's lock-screen text. With no
    /// open part, only a security alarm shows, as Android does while the vault is held; the others are left to the app, which
    /// shows them once it is open, and are not recorded as notified.
    public static func items(_ items: [FeedItem], texts: [String: String], mode: WakeMode, setting: PushPreviews) -> WakeBuild {
        var shown: [(item: FeedItem, category: NotifyCategory)] = items.compactMap { item in
            guard item.status == FeedManager.statusActive, let category = NotificationMapping.category(item) else { return nil }
            return (item, category)
        }
        let previews: NotificationPreviews
        var names = FeedNames()
        var publicForm = false
        var closed = false
        switch mode {
        case .open(let p, let n):
            previews = p
            names = n
            publicForm = p == .nothing
        case .covered:
            previews = .nothing
            publicForm = true
        case .closed:
            closed = true
            shown = shown.filter { $0.item.kind == alarmKind }
            // chosen; not in the spec: with no open part and the setting Nothing, even the alarm shows in the public form
            previews = setting == .nothing ? .nothing : .names
            publicForm = setting == .nothing
        }
        guard !shown.isEmpty else { return WakeBuild() }
        let notified = shown.map(\.item)
        if shown.count == 1, let one = shown.first {
            let rules = Rules(previews: previews, names: names, texts: texts, publicForm: publicForm, closed: closed)
            return WakeBuild(notifications: [single(one.item, one.category, rules)], notified: notified)
        }
        let category = top(shown.map(\.category))
        if publicForm {
            return WakeBuild(
                notifications: [
                    WakeNotification(
                        identifier: PushPayload.extensionSummaryIdentifier(category), category: category, title: category.publicTitle,
                        summary: true
                    )
                ],
                notified: notified
            )
        }
        return WakeBuild(notifications: [summary(shown, category, names: names)], notified: notified)
    }

    /// How the items of a wake are shown: what the mode allows.
    private struct Rules {
        var previews: NotificationPreviews
        var names: FeedNames
        var texts: [String: String]
        var publicForm: Bool
        var closed: Bool
    }

    private static func single(_ item: FeedItem, _ category: NotifyCategory, _ rules: Rules) -> WakeNotification {
        let id = PushPayload.extensionItemIdentifier(item.itemID)
        if rules.publicForm { return WakeNotification(identifier: id, category: category, title: category.publicTitle) }
        let text: String? = if rules.previews == .namesAndText, item.kind == "message.received", let c = item.connectionID,
                               let m = item.ref {
            rules.texts[textKey(c, m)]
        } else {
            nil
        }
        let n = NotificationContent.of(item, category: category, previews: rules.previews, names: rules.names, messageText: text)
        // With no open part there are no names to show: the alarm's title names nobody, and it is never removed for that reason.
        return WakeNotification(
            identifier: id, category: category, title: n.title, body: n.body, names: n.names && !rules.closed, itemID: item.itemID,
            request: request(item), item: .init(kind: item.kind, ref: item.ref, connectionID: item.connectionID)
        )
    }

    /// A request's mark, as the app's notifier sets it: an ask's feed item with its `ref`; a batch's later ask by its count.
    private static func request(_ item: FeedItem) -> RequestMark? {
        guard let ref = item.ref, FeedAsks.approvalKey(item.kind, ref: ref) != nil else { return nil }
        let later = FeedAsks.askKinds.contains(item.kind) ? item.count.flatMap { $0 >= 2 ? $0 : nil } : nil
        return RequestMark(kind: item.kind, ref: ref, connectionID: item.connectionID, laterAsk: later)
    }

    /// The summary of several items: messages from one connection say its name ("3 new messages from Sam Lee"); other messages
    /// say the count; a mix says the count of notifications. Never a body, never message text.
    private static func summary(
        _ shown: [(item: FeedItem, category: NotifyCategory)], _ category: NotifyCategory, names: FeedNames
    ) -> WakeNotification {
        let id = PushPayload.extensionSummaryIdentifier(category)
        let n = shown.count
        let messages = shown.allSatisfy { $0.item.kind == "message.received" }
        guard messages else {
            return WakeNotification(identifier: id, category: category, title: WakeStrings.summaryMixed(n), summary: true)
        }
        let ids = Set(shown.compactMap(\.item.connectionID))
        if ids.count == 1, shown.allSatisfy({ $0.item.connectionID != nil }), let id1 = ids.first,
           let name = names.connections[id1]?.displayName, let isolated = AccountNames.isolateOrNull(name) {
            return WakeNotification(
                identifier: id, category: category, title: WakeStrings.summaryMessagesFrom(n, isolated), names: true, summary: true
            )
        }
        return WakeNotification(identifier: id, category: category, title: WakeStrings.summaryMessages(n), summary: true)
    }

    // MARK: The vault's own notices

    /// "Your vault is locked", or the idle lock's text (Security). Nothing in it names anyone; the setting Nothing shows the lock
    /// screen's public text only (chosen; not in the spec).
    public static func lockNotice(idle: Bool, setting: PushPreviews) -> WakeNotification {
        let id = "vettid.vault.locked"
        let n = LockedNotification.of(idle: idle ? IdleLocked(afterSeconds: nil) : nil)
        guard setting != .nothing else {
            return WakeNotification(identifier: id, category: .security, title: NotifyCategory.security.publicTitle)
        }
        return WakeNotification(identifier: id, category: .security, title: n.title, body: n.body)
    }

    /// The counts of `vault.held` (VAULT-MESSAGING §3.6.3): counts only.
    public struct Waiting: Equatable, Sendable {
        public var messages: Int
        public var requests: Int
        public var calls: Int
        public var other: Int

        public init(messages: Int, requests: Int, calls: Int, other: Int) {
            self.messages = messages
            self.requests = requests
            self.calls = calls
            self.other = other
        }
    }

    /// One "Daily check due" with the counts only; never names (Android `onOwnerCheck`). Unknown counts are "Something may be
    /// waiting", never "nothing new".
    public static func checkDue(_ waiting: Waiting?, setting: PushPreviews) -> WakeNotification {
        let id = "vettid.owner_check.due"
        guard setting != .nothing else {
            return WakeNotification(identifier: id, category: .ownerCheck, title: NotifyCategory.ownerCheck.publicTitle)
        }
        return WakeNotification(identifier: id, category: .ownerCheck, title: WakeStrings.checkDueTitle, body: waitingText(waiting))
    }

    /// "3 messages and 1 request are waiting" (Android `waitingText`).
    static func waitingText(_ w: Waiting?) -> String {
        guard let w else { return WakeStrings.checkUnknown }
        let parts = [
            w.messages > 0 ? WakeStrings.messages(w.messages) : nil, w.requests > 0 ? WakeStrings.requests(w.requests) : nil,
            w.calls > 0 ? WakeStrings.calls(w.calls) : nil, w.other > 0 ? WakeStrings.other(w.other) : nil,
        ].compactMap { $0 }
        switch parts.count {
        case 0: return WakeStrings.checkNothingCounted
        case 1: return WakeStrings.checkWaiting(parts[0])
        default: return WakeStrings.checkWaiting(WakeStrings.and(parts.dropLast().joined(separator: ", "), parts[parts.count - 1]))
        }
    }
}
