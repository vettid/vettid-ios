import Foundation
import VettIDData

/// One banner per request (IOS-PLAN 0.1.94 §4.12, "One banner per request"): while the app is in front, a request gets at
/// most one of the in-app banner (``ArrivalBanner``) and a system banner, and one the in-app banner is for keeps its
/// notification's sound. The choice is made once per request, by its approval key (from the `ref` and kind its notification
/// carries in `userInfo`), at the first of: its entry kept (``ArrivalBanner/update(entries:mayShow:forgets:text:)``), or the end
/// of its notification's wait (``answer(_:blocked:active:)``). It is kept until the entry leaves the open list, or, for an entry
/// that never comes, for the life of the process. In memory only.
@MainActor
public final class BannerChoices {
    /// Which of the two banners a request gets.
    public enum Choice: Equatable, Sendable {
        case inApp
        case system
    }

    /// How a request's notification is presented while the app is in front.
    public enum Answer: Equatable, Sendable {
        /// The in-app banner is for it: the category's sound and a Notification Center entry, no banner.
        case inApp
        /// The usual options (a banner with its sound; the list only for a passive one).
        case usual
        /// Not presented, and removed by its identifier.
        case remove
    }

    /// What a request's notification carries: the feed item's kind, `ref` and connection, the replay mark of IOS-PLAN §6.7
    /// (0.1.76), and whether it is passive (an update in place).
    public struct Note: Equatable, Sendable {
        public var kind: String
        public var ref: String?
        public var connectionID: String?
        public var replay: Bool
        public var update: Bool

        public init(kind: String, ref: String?, connectionID: String? = nil, replay: Bool = false, update: Bool = false) {
            self.kind = kind
            self.ref = ref
            self.connectionID = connectionID
            self.replay = replay
            self.update = update
        }

        /// The Approvals entry's key; nil for a notification that is not a request's.
        public var key: String? { FeedAsks.approvalKey(kind, ref: ref) }
    }

    /// How long a notification waits for its entry (IOS-PLAN §4.12).
    public nonisolated static let wait: Duration = .seconds(2)
    /// The most keys remembered as answered or expired (the oldest go first; chosen; not in the spec).
    static let endedLimit = 256
    /// The most choices kept for keys not in the open list (a notification whose entry never came; the oldest go first;
    /// chosen; not in the spec).
    static let unlistedLimit = 256

    public private(set) var choices: [String: Choice] = [:]
    /// Whether the in-app banner could show at the shell's last decision, nil when not known (the shell not mounted, or after a
    /// reset): a notification is judged by it before its wait only when it is known, and otherwise waits for the choice made
    /// as its entry is kept (chosen; not in the spec).
    public var gatesOpen: Bool?
    /// The keys that left the open list while it stayed loaded: answered or expired, oldest first.
    private var ended: [String] = []
    private var listed: Set<String> = []
    /// The keys of ``choices``, in the order they were made.
    private var chosen: [String] = []
    private var exps: [String: Date] = [:]
    /// The open asks of a batch's kinds (VAULT-MESSAGING §10.4.1), by key: their connection.
    private var asks: [String: String] = [:]
    /// The approvals' drop count at the last listing (a lock, a hold or a wipe drops them).
    private var forgets: Int?
    private var waiters: [String: [Waiter]] = [:]
    private let now: @MainActor () -> Date
    private let sleep: @Sendable (Duration) async throws -> Void

    /// [now]: the time an entry's `exp` is compared with. [sleep]: how the wait passes, on a monotonic clock (a test's own).
    public init(
        now: @escaping @MainActor () -> Date = { Date() },
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await ContinuousClock().sleep(for: $0) }
    ) {
        self.now = now
        self.sleep = sleep
    }

    /// Makes [choice] for [key] unless one was made, and returns the choice that holds. A notification waiting for it is answered.
    @discardableResult
    public func choose(_ key: String, _ choice: Choice) -> Choice {
        if let made = choices[key] { return made }
        choices[key] = choice
        chosen.append(key)
        trimUnlisted()
        for w in waiters.removeValue(forKey: key) ?? [] { w.finish() }
        return choice
    }

    /// The open list now. An entry that left it while it stayed loaded ([forgets] unchanged) was answered or expired; one
    /// dropped with the list (a lock, a hold, a wipe) was not. Either way its choice goes.
    public func listed(_ entries: [PendingApproval], forgets: Int) {
        let keys = Set(entries.map(\.key))
        let kept = forgets == self.forgets
        for k in listed.subtracting(keys) {
            choices[k] = nil
            if kept { ended.append(k) }
        }
        ended.removeAll { keys.contains($0) }
        if ended.count > Self.endedLimit { ended.removeFirst(ended.count - Self.endedLimit) }
        listed = keys
        self.forgets = forgets
        chosen.removeAll { choices[$0] == nil }
        trimUnlisted()
        exps = Dictionary(entries.compactMap { e in e.exp.map { (e.key, $0) } }, uniquingKeysWith: { a, _ in a })
        asks = Dictionary(entries.compactMap { e in
            guard Self.batchKinds.contains(where: { e.key.hasPrefix($0) }), let c = e.connectionID else { return nil }
            return (e.key, c)
        }, uniquingKeysWith: { a, _ in a })
    }

    /// Drops the oldest choices for keys not in the open list beyond ``unlistedLimit``.
    private func trimUnlisted() {
        let unlisted = chosen.filter { !listed.contains($0) }
        guard unlisted.count > Self.unlistedLimit else { return }
        let drop = Set(unlisted.prefix(unlisted.count - Self.unlistedLimit))
        for k in drop { choices[k] = nil }
        chosen.removeAll { drop.contains($0) }
    }

    /// Whether [key]'s entry is in the open list at its last listing.
    public func isOpen(_ key: String) -> Bool { listed.contains(key) }

    /// The key types of a batch's asks (``FeedAsks/askKinds``).
    static let batchKinds = ["auth:", "grant:", "critical:"]

    /// The answer for a request's notification while the app is in front. [blocked]: the vault locked, held or due, or the app
    /// lock covering the app. [active]: the scene is active. In this order: a blocked or ended request goes; a replay, an
    /// update in place and a request that is not time-critical from arrival get the usual options; a choice made answers, and
    /// one the banner cannot show for with none made gets the usual options; otherwise the notification waits for its entry at most ``wait``, and then, if nothing
    /// blocks and the scene is active, answers by the choice made, or with the usual options (and the request gets no in-app
    /// banner later).
    public func answer(_ note: Note, blocked: () -> Bool, active: () -> Bool) async -> Answer {
        guard let key = note.key else { return .usual }
        if blocked() || ended(note, key) { return .remove }
        if note.replay || note.update || !Self.critical(key) { return .usual }
        // A choice already made holds "however the banner closed"; only a request with none gets the system banner here.
        if gatesOpen == false { return Self.answer(choose(key, .system)) }
        if let c = choices[key] { return Self.answer(c) }
        // A batch's first ask that ended while a later one is open: no entry comes for it.
        if known(key) { return .usual }
        await waitForChoice(key)
        if blocked() || ended(note, key) || !active() { return .remove }
        return Self.answer(choose(key, .system))
    }

    /// Time-critical from arrival by its key (ANDROID-PLAN §4 "The approvals indicator" 5 (a)): a challenge, a session request
    /// or an `approval.pending` request. An entry of these that is not (``ApprovalArrivals/kind(of:)``) is chosen
    /// ``Choice/system`` when it is kept.
    static func critical(_ key: String) -> Bool { key.hasPrefix("auth:") || key.hasPrefix("device:") }

    private static func answer(_ c: Choice) -> Answer { c == .inApp ? .inApp : .usual }

    /// Known in this process as answered or expired: it left the open list while the list stayed loaded, or its `exp` in the
    /// list has passed (chosen; not in the spec: how "known" is read).
    private func known(_ key: String) -> Bool {
        ended.contains(key) || (exps[key].map { $0 <= now() } ?? false)
    }

    /// Known as answered or expired; a batch's notification is judged by its batch, and ends only when no ask of it is still
    /// open: one of the same connection's open asks (chosen; not in the spec: the batch is read as the connection's asks).
    private func ended(_ note: Note, _ key: String) -> Bool {
        guard known(key) else { return false }
        guard FeedAsks.askKinds.contains(note.kind), let c = note.connectionID else { return true }
        let t = now()
        return !asks.contains { k, conn in conn == c && k != key && (exps[k].map { $0 > t } ?? true) }
    }

    /// Returns when [key]'s choice is made or ``wait`` has passed, whichever is first, once.
    private func waitForChoice(_ key: String) async {
        let sleep = sleep
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let w = Waiter(continuation)
            waiters[key, default: []].append(w)
            w.timer = Task { @MainActor [weak self] in
                try? await sleep(Self.wait)
                self?.waiters[key]?.removeAll { $0 === w }
                w.finish()
            }
        }
    }

    /// A wait resumed once, by the choice or by the time.
    @MainActor
    private final class Waiter {
        private var continuation: CheckedContinuation<Void, Never>?
        var timer: Task<Void, Never>?

        init(_ continuation: CheckedContinuation<Void, Never>) { self.continuation = continuation }

        func finish() {
            timer?.cancel()
            continuation?.resume()
            continuation = nil
        }
    }
}
