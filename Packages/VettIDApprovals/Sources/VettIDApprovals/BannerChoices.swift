import Foundation
import VettIDData

/// One banner per request (IOS-PLAN 0.1.95 §4.12, "One banner per request"): while the app is in front, a request gets at
/// most one of the in-app banner (``ArrivalBanner``) and a system banner, and one the in-app banner is for keeps its
/// notification's sound. The choice is made once per request, by its approval key (from the `ref` and kind its notification
/// carries in `userInfo`), at the first of: its entry kept (``ArrivalBanner/update(entries:mayShow:forgets:text:)``; for a
/// batch's later ask, the ask kept into its batch's entry), or the end of its notification's wait
/// (``answer(_:blocked:active:)``). It is kept until the entry leaves the open list, or, for an entry that never comes, for
/// the life of the process, at most ``unlistedLimit`` of those, the oldest dropped first. A batch's later ask is judged on its
/// own, by its own key, whatever the batch's earlier choice was. In memory only.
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
    /// (0.1.76), and whether it is passive (an update in place). [itemID] and [laterAsk]: a batch's later ask, by its feed item
    /// and the item's `count` that brought it (its own `ref` is not on the item before phase P; ``laterAsk(itemID:count:key:)``).
    public struct Note: Equatable, Sendable {
        public var kind: String
        public var ref: String?
        public var connectionID: String?
        public var replay: Bool
        public var update: Bool
        public var itemID: String?
        public var laterAsk: Int?

        public init(
            kind: String, ref: String?, connectionID: String? = nil, replay: Bool = false, update: Bool = false,
            itemID: String? = nil, laterAsk: Int? = nil
        ) {
            self.kind = kind
            self.ref = ref
            self.connectionID = connectionID
            self.replay = replay
            self.update = update
            self.itemID = itemID
            self.laterAsk = laterAsk
        }

        /// The Approvals entry's key; nil for a notification that is not a request's.
        public var key: String? { FeedAsks.approvalKey(kind, ref: ref) }
    }

    /// How long a notification waits for its entry (IOS-PLAN §4.12).
    public nonisolated static let wait: Duration = .seconds(2)
    /// The most keys remembered as answered or expired (the oldest go first; chosen; not in the spec). Past it, an older key is
    /// no longer known as answered or expired: a notification of it presented again (before phase P the app posts none for a
    /// request that left the open list, so only a push from phase P) is then judged as one whose entry has not come: it waits
    /// and gets the usual options.
    static let endedLimit = 256
    /// The most choices kept for keys not in the open list: a notification whose wait ran out with no entry (IOS-PLAN 0.1.95
    /// §4.12: 256, the oldest dropped first; a choice whose entry has come is not counted).
    static let unlistedLimit = 256
    /// The most batch changes remembered, linked to their asks or waiting for them (the oldest go first, except those whose
    /// ask is still open, which are kept; chosen; not in the spec).
    static let laterLimit = 256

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
    /// The notifications waiting, by the key they wait for; a key with none has no entry.
    private var waiters: [String: [Waiter]] = [:]
    /// A batch's later asks kept into its entry: by ``laterID(_:_:)`` of the item and its count, the ask's key; oldest first.
    private var laters: [String: String] = [:]
    private var laterOrder: [String] = []
    /// The batch changes seen whose ask is not linked yet (``laterSeen(_:)``), oldest first.
    private var pending: [String] = []
    private let now: @MainActor () -> Date
    private let instant: @Sendable () -> ContinuousClock.Instant
    private let sleepUntil: @Sendable (ContinuousClock.Instant) async throws -> Void

    /// [now]: the time an entry's `exp` is compared with. [sleep]: a test's own time for the wait, in place of the monotonic
    /// clock's deadline.
    public convenience init(
        now: @escaping @MainActor () -> Date = { Date() },
        sleep: (@Sendable (Duration) async throws -> Void)? = nil
    ) {
        if let sleep {
            self.init(now: now, instant: { ContinuousClock.now }, sleepUntil: { _ in try await sleep(Self.wait) })
        } else {
            self.init(now: now, instant: { ContinuousClock.now }, sleepUntil: { try await ContinuousClock().sleep(until: $0) })
        }
    }

    /// [instant]: the monotonic clock's now, read once as a wait is registered, whose deadline is then fixed. [sleepUntil]:
    /// returns at that deadline.
    init(
        now: @escaping @MainActor () -> Date,
        instant: @escaping @Sendable () -> ContinuousClock.Instant,
        sleepUntil: @escaping @Sendable (ContinuousClock.Instant) async throws -> Void
    ) {
        self.now = now
        self.instant = instant
        self.sleepUntil = sleepUntil
    }

    /// Makes [choice] for [key] unless one was made, and returns the choice that holds. A notification waiting for it is answered.
    /// A wait for [key] whose deadline has passed, its timer not run yet, ended first: it is decided now, before [choice].
    @discardableResult
    public func choose(_ key: String, _ choice: Choice) -> Choice {
        if let made = choices[key] { return made }
        if let list = waiters[key] {
            let t = instant()
            for w in list where w.deadline <= t { w.end(.timedOut) }
            if let made = choices[key] { return made }
        }
        choices[key] = choice
        chosen.append(key)
        trimUnlisted()
        for w in waiters.removeValue(forKey: key) ?? [] { w.end(.chosen) }
        return choice
    }

    /// A batch change was seen (``ApprovalArrivals/itemsChanged(_:at:)``): a notification of it is a later ask's, judged by
    /// the ask linked to it. A notification that names a change not seen (an item first seen at its count, a catch-up) is
    /// judged by its own key, as a request's is.
    public func laterSeen(_ change: LaterChange) {
        let id = Self.laterID(change.itemID, change.count)
        guard laters[id] == nil, !pending.contains(id) else { return }
        pending.append(id)
        if pending.count > Self.laterLimit { pending.removeFirst(pending.count - Self.laterLimit) }
    }

    /// A batch change that could not be linked to one ask (``ApprovalArrivals/Taken/unclear``): no key is guessed for it, and
    /// its notification gets the usual options.
    public func laterUnclear(_ change: LaterChange) {
        let id = Self.laterID(change.itemID, change.count)
        pending.removeAll { $0 == id }
        guard laters[id] == nil else { return }
        choose(Self.claimKey(id), .system)
    }

    /// A batch's later ask was kept into its entry: the change of [itemID] to [count] brought the ask [key] (the banner's
    /// ``ApprovalArrival/batchCount``). A notification of that change waiting for it now waits for [key]'s choice; one whose
    /// wait already ran out with no entry made the choice for it: the system banner.
    public func laterAsk(itemID: String, count: Int, key: String) {
        let id = Self.laterID(itemID, count)
        pending.removeAll { $0 == id }
        if laters.updateValue(key, forKey: id) == nil { laterOrder.append(id) }
        trimLaters()
        let claim = Self.claimKey(id)
        if choices.removeValue(forKey: claim) != nil {
            chosen.removeAll { $0 == claim }
            choose(key, .system)
        }
        let moved = waiters.removeValue(forKey: claim) ?? []
        guard !moved.isEmpty else { return }
        if choices[key] != nil {
            for w in moved { w.end(.chosen) }
        } else {
            for w in moved { w.key = key }
            waiters[key, default: []].append(contentsOf: moved)
        }
    }

    /// Drops the oldest links beyond ``laterLimit``, keeping those whose ask is still open: a notification of it may still
    /// come.
    private func trimLaters() {
        var over = laterOrder.count - Self.laterLimit
        guard over > 0 else { return }
        laterOrder.removeAll { id in
            guard over > 0, let k = laters[id], !listed.contains(k) else { return false }
            laters[id] = nil
            over -= 1
            return true
        }
    }

    /// The key of a batch change: its item and the count it brought.
    private static func laterID(_ itemID: String, _ count: Int) -> String { "\(itemID)#\(count)" }

    /// The key under which a later ask's choice is kept while its ask is not known: never an approval key.
    private static func claimKey(_ laterID: String) -> String { "later:\(laterID)" }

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
        trimLaters()
        exps = Dictionary(entries.compactMap { e in e.exp.map { (e.key, $0) } }, uniquingKeysWith: { a, _ in a })
        asks = Dictionary(entries.compactMap { e in
            guard ApprovalArrivals.batchKinds.contains(where: { e.key.hasPrefix($0) }), let c = e.connectionID else { return nil }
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

    /// The keys with a notification waiting (tests).
    var waitingKeys: Int { waiters.count }

    /// The answer for a request's notification while the app is in front. [blocked]: the vault locked, held or due, or the app
    /// lock covering the app. [active]: the scene is active. [posted]: its notification is still posted (it may be removed,
    /// its item read or the feed cleared, during the wait). In this order: a blocked or ended request goes; a replay, an
    /// update in place and a request that is not time-critical from arrival get the usual options; a choice made answers, and
    /// one the banner cannot show for with none made gets the usual options; otherwise the notification waits for its entry
    /// at most ``wait``, and then, if nothing blocks and it is still posted, answers by the choice made, or, the scene still
    /// active, with the usual options (and the request gets no in-app banner later). A batch's later ask is judged by its own
    /// ask (``laterSeen(_:)``). The end of a wait is decided at once, as it ends, on the main actor: the gates are read then
    /// (also for a call cancelled during its wait, which records nothing).
    public func answer(
        _ note: Note, blocked: @escaping @MainActor () -> Bool, active: @escaping @MainActor () -> Bool,
        posted: @escaping @MainActor () -> Bool = { true }
    ) async -> Answer {
        guard let key = note.key else { return .usual }
        if let count = note.laterAsk, let item = note.itemID {
            let id = Self.laterID(item, count)
            if laters[id] != nil || pending.contains(id) || choices[Self.claimKey(id)] != nil {
                return await answerLater(note, id: id, blocked: blocked, active: active, posted: posted)
            }
            // No change seen for this count: the item was first seen at it (a catch-up), and its first ask's arrival is the
            // one this notification announces, judged by that ask's key.
        }
        if blocked() || ended(note, key) { return .remove }
        if note.replay || note.update || !Self.critical(key) { return .usual }
        // A choice already made holds "however the banner closed"; only a request with none gets the system banner here.
        if gatesOpen == false { return Self.answer(choose(key, .system)) }
        if let c = choices[key] { return Self.answer(c) }
        // A batch's first ask that ended while a later one is open: no entry comes for it.
        if known(key) { return .usual }
        return await wait(for: key) { [weak self] how in
            guard let self else { return .usual }
            if blocked() || ended(note, key) || !posted() { return .remove }
            return settle(key, how, active: active)
        }
    }

    /// The end of a wait, once the gates let it through: the choice made as the entry was kept during it answers, even with
    /// the scene no longer active (the entry came, so the request has its banner; chosen; not in the spec: IOS-PLAN 0.1.95
    /// §4.12 removes a notification whose wait ends with the scene inactive, which left no banner at all when the entry was
    /// kept while the scene was inactive). With no choice: a cancelled call gets the usual options and records nothing
    /// (chosen; not in the spec); else removed when the scene is not active, or the usual options, kept as the system banner.
    private func settle(_ key: String, _ how: WaitEnd, active: () -> Bool) -> Answer {
        if let c = choices[key] { return Self.answer(c) }
        if how == .cancelled { return .usual }
        if !active() { return .remove }
        return Self.answer(choose(key, .system))
    }

    /// A batch's later ask, judged by its own key (IOS-PLAN 0.1.95 §4.12), which is known once the ask is kept into its batch's
    /// entry ([id]). Blocked: removed; ended: when its ask is known as answered or expired and no other ask of the batch is
    /// open. The replay and an update in place (the list only, no sound) are unchanged. An ask that is not time-critical from
    /// arrival (a grant, a critical-secret use) gets the usual options with no wait; one known as answered or expired, with
    /// another of its batch open, the same. Otherwise as a new request: a choice made answers; where the banner cannot show,
    /// the system banner; else a wait of at most ``wait`` for the ask's choice, and with none by then the usual options, kept
    /// for its ask (an ask not known by then is kept by the change [id]). A wait that ends blocked, ended or no longer posted
    /// records nothing. Before its ask is kept the app does not know its kind, so any later ask not linked yet waits (chosen;
    /// not in the spec).
    private func answerLater(
        _ note: Note, id: String, blocked: @escaping @MainActor () -> Bool, active: @escaping @MainActor () -> Bool,
        posted: @escaping @MainActor () -> Bool
    ) async -> Answer {
        if blocked() || laterEnded(note, id) { return .remove }
        if note.replay || note.update { return .usual }
        if let a = laterKnown(id) { return a }
        let claim = Self.claimKey(id)
        return await wait(for: laters[id] ?? claim) { [weak self] how in
            guard let self else { return .usual }
            if blocked() || laterEnded(note, id) || !posted() { return .remove }
            if let k = laters[id], !Self.critical(k) { return .usual }
            return settle(laters[id] ?? claim, how, active: active)
        }
    }

    /// A later ask's answer before its wait, when one is known: its ask is not time-critical, or has a choice, or is known as
    /// answered or expired; or the change has a choice; or the banner cannot show.
    private func laterKnown(_ id: String) -> Answer? {
        let claim = Self.claimKey(id)
        if let k = laters[id] {
            if !Self.critical(k) { return .usual }
            if let c = choices[k] { return Self.answer(c) }
            if known(k) { return .usual }
        }
        if let c = choices[claim] { return Self.answer(c) }
        if gatesOpen == false { return Self.answer(choose(laters[id] ?? claim, .system)) }
        return nil
    }

    /// A later ask's notification ends with its ask when that ask is known as answered or expired, judged by its batch.
    private func laterEnded(_ note: Note, _ id: String) -> Bool {
        guard let k = laters[id] else { return false }
        return ended(note, k)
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

    /// Known as answered or expired. A batch's notification (one that names a later ask: before phase P its item's count of 2
    /// or more) is judged by its batch, and ends only when no ask of it is still open: one of the same connection's open asks
    /// (chosen; not in the spec: the batch is read as the connection's asks). A single request's ends with it.
    private func ended(_ note: Note, _ key: String) -> Bool {
        guard known(key) else { return false }
        guard note.laterAsk != nil, FeedAsks.askKinds.contains(note.kind), let c = note.connectionID else { return true }
        let t = now()
        return !asks.contains { k, conn in conn == c && k != key && (exps[k].map { $0 > t } ?? true) }
    }

    /// How a wait ended: by the choice, by its deadline, or by the cancellation of the call waiting.
    enum WaitEnd: Equatable {
        case chosen
        case timedOut
        case cancelled
    }

    /// Returns when [key]'s choice is made, its deadline (``wait`` after now, fixed here) has passed, or the call is
    /// cancelled, whichever is first, with [decide]'s answer for that end: the three settle once, on the main actor, and the
    /// answer is decided in the same step as the end (a choice made after it cannot change it).
    private func wait(for key: String, decide: @escaping @MainActor (WaitEnd) -> Answer) async -> Answer {
        if Task.isCancelled { return decide(.cancelled) }
        let deadline = instant().advanced(by: Self.wait)
        let w = Waiter(key: key, deadline: deadline, decide: decide)
        let sleepUntil = sleepUntil
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Answer, Never>) in
                w.continuation = continuation
                w.onEnd = { [weak self] w in self?.drop(w) }
                waiters[key, default: []].append(w)
                w.timer = Task { @MainActor in
                    try? await sleepUntil(deadline)
                    w.end(.timedOut)
                }
            }
        } onCancel: {
            Task { @MainActor in w.end(.cancelled) }
        }
    }

    /// Takes the ended [w] out of its key's waiters, and the key with it when none is left.
    private func drop(_ w: Waiter) {
        guard var list = waiters[w.key] else { return }
        list.removeAll { $0 === w }
        waiters[w.key] = list.isEmpty ? nil : list
    }

    /// A wait, ended once: by the choice, by the time, or by a cancellation. Its answer is decided as it ends, after it left
    /// its key's waiters.
    @MainActor
    private final class Waiter {
        /// The key it waits for (it may move to a later ask's key, ``laterAsk(itemID:count:key:)``).
        var key: String
        let deadline: ContinuousClock.Instant
        var decide: ((WaitEnd) -> Answer)?
        var continuation: CheckedContinuation<Answer, Never>?
        var timer: Task<Void, Never>?
        var onEnd: ((Waiter) -> Void)?

        init(key: String, deadline: ContinuousClock.Instant, decide: @escaping (WaitEnd) -> Answer) {
            self.key = key
            self.deadline = deadline
            self.decide = decide
        }

        func end(_ how: WaitEnd) {
            guard let continuation else { return }
            self.continuation = nil
            timer?.cancel()
            timer = nil
            onEnd?(self)
            onEnd = nil
            let answer = decide?(how) ?? .usual
            decide = nil
            continuation.resume(returning: answer)
        }
    }
}
