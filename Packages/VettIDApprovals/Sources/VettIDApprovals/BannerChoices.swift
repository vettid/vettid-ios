import Foundation
import VettIDData

/// One banner per request (IOS-PLAN 0.1.95 §4.12, "One banner per request"): while the app is in front, a request gets at
/// most one of the in-app banner (``ArrivalBanner``) and a system banner, and one the in-app banner is for keeps its
/// notification's sound. The choice is made once per request, by its approval key (from the `ref` and kind its notification
/// carries in `userInfo`), at the first of: its entry kept (``ArrivalBanner/update(entries:mayShow:onlyInactive:forgets:text:)``; for a
/// batch's later ask, the ask kept into its batch's entry), or the end of its notification's wait
/// (``answer(_:blocked:active:)``). It is kept until the entry leaves the open list, or, for an entry that never comes, for
/// the life of the process, at most ``unlistedLimit`` of those, the oldest dropped first. A batch's later ask is judged on its
/// own, by its own key, whatever the batch's earlier choice was; its notification, which does not name it, is answered by
/// the in-app banner its change got (``laterTaken(_:banner:)``). In memory only.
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
        /// The options of a system banner (`[.banner, .list, .sound]`), also for an update in place: a batch change's
        /// notification whose new asks include a time-critical one that got no in-app banner, not expired, with no gate saying
        /// list only, once per ask (IOS-PLAN 0.1.95 §4.12 gives a time-critical later ask an alert of its own; chosen; not in
        /// the spec: which ask the change brought is not known). Whether iOS shows a banner, and plays a sound, for a passive
        /// update with these options is checked on the iPhone.
        case alert
        /// Not presented, and removed by its identifier.
        case remove
    }

    /// What a request's notification carries: the feed item's kind, `ref` and connection, the replay mark of IOS-PLAN §6.7
    /// (0.1.76), and whether it is passive (an update in place). [itemID] and [laterAsk]: a batch's later ask, by its feed item
    /// and the item's `count` that brought it. Before phase P the item names no later ask, so the count is never linked to one:
    /// it is answered by the in-app banner it got when it was taken with its connection's new asks (``laterTaken(_:banner:)``).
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
    /// The most batch changes remembered, taken with their asks or waiting for them, and the most remembered as dropped (the
    /// oldest go first, except taken ones whose banner ask is still open, which are kept; chosen; not in the spec).
    static let laterLimit = 256

    public private(set) var choices: [String: Choice] = [:]
    /// The keys whose system choice was made because a gate of the banner said no (the Approvals list or a request screen in
    /// front, a sheet up, the scene not active): there IOS-PLAN §4.12 "Unchanged" keeps a later ask's update in place list
    /// only.
    private var listOnly: Set<String> = []
    /// Whether the in-app banner could show at the shell's last decision, nil when not known (the shell not mounted, or after a
    /// reset): a notification is judged by it before its wait only when it is known, and otherwise waits for the choice made
    /// as its entry is kept (chosen; not in the spec).
    public var gatesOpen: Bool?
    /// A gate read live that says no now (the app lock covering the app, a sheet presented over the shell), read as an answer
    /// is handed over (``ArrivalBanner`` sets it).
    public var closedNow: @MainActor () -> Bool = { false }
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
    /// A batch change taken with its connection's new asks, and the ask whose in-app banner answers for its notification (nil:
    /// none).
    private struct Later {
        var change: LaterChange
        var key: String?
    }
    /// The batch changes taken (``laterTaken(_:banner:)``), oldest first.
    private var laters: [Later] = []
    /// The batch changes seen and not taken yet (``laterSeen(_:)``), oldest first.
    private var pending: [LaterChange] = []
    /// The batch changes dropped from ``pending`` or ``laters`` by their cap, oldest first: a notification of one is not taken
    /// for an item first seen at its count.
    private var dropped: [LaterChange] = []
    /// By item, the lowest and the highest count of a change seen, for ``laterLimit`` items (oldest dropped first): a count
    /// between them was a change seen, even once ``dropped`` no longer holds it, so it is never taken for an item first seen
    /// at its count; one under the lowest was not seen (the item was first seen at or above it).
    private var floors: [String: ClosedRange<Int>] = [:]
    private var floorOrder: [String] = []
    /// The keys whose system banner an update in place was given (``Answer/alert``): once per key.
    private var alerted: Set<String> = []
    /// Each system choice's reservation, which moves with it to the ask that takes a count's claim; and the reservations a
    /// banner was shown for (chosen; not in the spec: a system choice is kept only once its banner showed).
    private var reservations: [String: Int] = [:]
    private var reserved = 0
    private var delivered: Set<Int> = []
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
    /// [listOnly]: a system choice made because a gate of the banner said no. A system choice gets a reservation
    /// (``reservations``), kept once a notification shows its banner for it.
    @discardableResult
    public func choose(_ key: String, _ choice: Choice, listOnly gated: Bool = false) -> Choice {
        if let made = choices[key] {
            // A gate that says no later still keeps an update in place list only.
            if gated, made == .system { listOnly.insert(key) }
            return made
        }
        if let list = waiters[key] {
            let t = instant()
            for w in list where w.deadline <= t { w.end(.timedOut) }
            if let made = choices[key] { return made }
        }
        choices[key] = choice
        if choice == .system {
            reserved += 1
            reservations[key] = reserved
        }
        if gated, choice == .system { listOnly.insert(key) }
        chosen.append(key)
        trimUnlisted()
        for w in waiters.removeValue(forKey: key) ?? [] { w.end(.chosen) }
        return choice
    }

    /// Called with each approval key whose system choice was released (``ArrivalBanner`` offers its in-app banner again).
    public var onRelease: @MainActor (String) -> Void = { _ in }

    /// A presentation relying on [key]'s system choice was handed over: with a banner it keeps the choice (delivered);
    /// abandoned ([shown] false: its notification replaced or removed), it releases the choice unless a banner was delivered
    /// for it, so that it does not keep the in-app banner from its request (at worst a second banner, never none).
    private func handed(_ key: String?, shown: Bool) {
        guard let key, let r = reservations[key] else { return }
        if shown {
            delivered.insert(r)
            return
        }
        guard !delivered.contains(r) else { return }
        var released: [String] = []
        for (k, kr) in reservations where kr == r {
            choices[k] = nil
            reservations[k] = nil
            chosen.removeAll { $0 == k }
            listOnly.remove(k)
            released.append(k)
        }
        for k in released where Self.critical(k) { onRelease(k) }
    }

    /// A batch change was seen (``ApprovalArrivals/itemsChanged(_:at:)``): a notification of it is a later ask's, answered by
    /// the banner its change gets when it is taken. A notification that names a change not seen (an item first seen at its
    /// count, a catch-up) is judged by its own key, as a request's is.
    public func laterSeen(_ change: LaterChange) {
        guard !laters.contains(where: { $0.change.overlaps(change) }), !pending.contains(where: { $0.overlaps(change) }) else {
            return
        }
        pending.append(change)
        let seen = floors[change.itemID].map {
            min($0.lowerBound, change.counts.lowerBound)...max($0.upperBound, change.counts.upperBound)
        }
        if floors.updateValue(seen ?? change.counts, forKey: change.itemID) == nil {
            floorOrder.append(change.itemID)
            if floorOrder.count > Self.laterLimit { floors[floorOrder.removeFirst()] = nil }
        }
        let over = pending.count - Self.laterLimit
        guard over > 0 else { return }
        drop(pending.prefix(over))
        pending.removeFirst(over)
    }

    /// A batch change was taken with its connection's new asks (``ApprovalArrivals/Taken/links``): [key] is the ask whose
    /// in-app banner answers for its notification, nil when none of them is time-critical. A notification of the change
    /// waiting now waits for [key]'s choice, or, with none, gets the system banner. One whose wait already ran out with no
    /// ask got the system banner: [key] gets it too, and no in-app banner beside it.
    public func laterTaken(_ change: LaterChange, banner key: String?) {
        // A wait of the change whose deadline has passed, its timer not run yet, ended first: it is decided against what was
        // known before this take.
        let t = instant()
        for claim in waiters.keys.filter({ Self.claim($0, in: change) }) {
            for w in waiters[claim] ?? [] where w.deadline <= t { w.end(.timedOut) }
        }
        pending = pending.flatMap { $0.overlaps(change) ? $0.outside(change) : [$0] }
        dropped = dropped.flatMap { $0.overlaps(change) ? $0.outside(change) : [$0] }
        laters.append(Later(change: change, key: key))
        trimLaters()
        // With no ask, a claim stays: should a time-critical ask take these counts later (reopened), it already had its
        // system banner.
        let claims = key == nil ? [] : choices.keys.filter { Self.claim($0, in: change) }
        let gated = claims.contains { listOnly.contains($0) }
        let carried = claims.compactMap { reservations[$0] }
        // The claims go only once the ask holds their reservation, so that no prune in between drops a delivered mark.
        if !claims.isEmpty, let key, choices[key] == nil, let r = carried.first(where: delivered.contains) ?? carried.first {
            // The ask takes the claim's reservation: an abandoned presentation releases it there.
            choose(key, .system, listOnly: gated)
            reservations[key] = r
        } else if !claims.isEmpty, let key {
            choose(key, .system, listOnly: gated)
            // Links that meet at one ask: a banner delivered for any of them was delivered for the ask.
            if carried.contains(where: delivered.contains), let r = reservations[key] { delivered.insert(r) }
        }
        for claim in claims {
            choices[claim] = nil
            reservations[claim] = nil
            chosen.removeAll { $0 == claim }
        }
        for claim in waiters.keys.filter({ Self.claim($0, in: change) }) {
            let moved = waiters.removeValue(forKey: claim) ?? []
            if let key, choices[key] == nil {
                for w in moved { w.key = key }
                waiters[key, default: []].append(contentsOf: moved)
            } else {
                for w in moved { w.end(.chosen) }
            }
        }
    }

    /// Drops the oldest changes taken beyond ``laterLimit``, keeping those whose banner ask is still open: a notification of
    /// it may still come.
    private func trimLaters() {
        var over = laters.count - Self.laterLimit
        guard over > 0 else { return }
        var gone: [LaterChange] = []
        laters.removeAll { l in
            guard over > 0, !(l.key.map(listed.contains) ?? false) else { return false }
            gone.append(l.change)
            over -= 1
            return true
        }
        drop(gone)
    }

    /// Remembers [changes] as dropped by a cap, at most ``laterLimit``.
    private func drop(_ changes: some Sequence<LaterChange>) {
        dropped.append(contentsOf: changes)
        if dropped.count > Self.laterLimit { dropped.removeFirst(dropped.count - Self.laterLimit) }
    }

    /// What is known of the change that brought the count [count] of [itemID].
    private enum LaterState {
        /// Taken, with the ask whose banner answers for it.
        case taken(String?)
        /// Seen, not taken yet.
        case pending
        /// Dropped by a cap: it was seen, so the item was not first seen at that count.
        case dropped
    }

    private func laterState(_ itemID: String, _ count: Int) -> LaterState? {
        if let l = laters.last(where: { $0.change.contains(itemID, count) }) { return .taken(l.key) }
        if pending.contains(where: { $0.contains(itemID, count) }) { return .pending }
        if dropped.contains(where: { $0.contains(itemID, count) }) || floors[itemID]?.contains(count) == true { return .dropped }
        if choices[Self.claimKey(Self.laterID(itemID, count))] != nil { return .pending }
        return nil
    }

    /// The feed was cleared (a lock, a hold, a wipe): its batch changes, their claims and the keys known as answered or
    /// expired go, as the counts do (``ApprovalArrivals/forgetFeed()``).
    public func feedCleared() {
        pending = []
        laters = []
        dropped = []
        floors = [:]
        floorOrder = []
        alerted = []
        ended = []
        for k in choices.keys where k.hasPrefix("later:") { choices[k] = nil }
        chosen.removeAll { $0.hasPrefix("later:") }
        pruneReservations()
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
        listOnly = listOnly.filter { choices[$0] != nil }
        alerted = alerted.filter { choices[$0] != nil }
        pruneReservations()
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
        pruneReservations()
    }

    /// Forgets the reservations of choices that went.
    private func pruneReservations() {
        reservations = reservations.filter { choices[$0.key] != nil }
        delivered.formIntersection(reservations.values)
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
    /// change (``laterSeen(_:)``). The end of a wait is decided at once, as it ends, on the main actor: the gates are read then
    /// (also for a call cancelled during its wait, which records nothing).
    public func answer(
        _ note: Note, blocked: @escaping @MainActor () -> Bool, active: @escaping @MainActor () -> Bool,
        posted: @escaping @MainActor () -> Bool = { true }
    ) async -> Answer {
        let decided = await decide(note, blocked: blocked, active: active, posted: posted)
        let a = handoff(decided, note, blocked: blocked, posted: posted)
        if a == .remove, decided != .remove {
            handed(reliedOn(note), shown: false)
        } else if a == .alert || (a == .usual && !note.update) {
            handed(reliedOn(note), shown: true)
        }
        return a
    }

    /// The key whose system choice a notification's answer relies on: its request's, or for a batch's later ask its banner
    /// ask's, or its count's claim.
    private func reliedOn(_ note: Note) -> String? {
        guard let item = note.itemID, let count = note.laterAsk, laterState(item, count) != nil else { return note.key }
        return laterKey(item, count) ?? Self.claimKey(Self.laterID(item, count))
    }

    /// The answer as it is handed to `willPresent`, read again in the same turn: a wait's answer was decided on an earlier
    /// one, and the immediate answers read no posting. Blocked, ended or no longer posted: none, removed. A system banner
    /// for an update in place goes once per key, and only while no gate says list only; else the list only. Nothing is
    /// recorded here.
    private func handoff(
        _ a: Answer, _ note: Note, blocked: @MainActor () -> Bool, posted: @MainActor () -> Bool
    ) -> Answer {
        guard a != .remove, let key = note.key else { return a }
        if blocked() || !posted() { return .remove }
        if let item = note.itemID, let count = note.laterAsk, laterState(item, count) != nil {
            if laterEnded(note, item, count) { return .remove }
            guard a == .alert else { return a }
            guard gatesOpen != false, !closedNow(), let k = laterKey(item, count), !known(k), alerted.insert(k).inserted else {
                return .usual
            }
            return a
        }
        return ended(note, key) ? .remove : a
    }

    private func decide(
        _ note: Note, blocked: @escaping @MainActor () -> Bool, active: @escaping @MainActor () -> Bool,
        posted: @escaping @MainActor () -> Bool
    ) async -> Answer {
        guard let key = note.key else { return .usual }
        // Not posted any more: nothing is chosen for it.
        if !posted() { return .remove }
        if let count = note.laterAsk, let item = note.itemID, laterState(item, count) != nil {
            return await answerLater(note, blocked: blocked, active: active, posted: posted)
        }
        // No change seen for this count: the item was first seen at it (a catch-up), and its first ask's arrival is the one
        // this notification announces, judged by that ask's key.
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

    /// A batch's later ask (IOS-PLAN 0.1.95 §4.12). Its notification names its change, not its ask, so it is answered by the
    /// in-app banner its change gets as it is taken with the connection's new asks (``laterTaken(_:banner:)``): with that
    /// banner, the sound and the list only (the list only for an update in place, as the spec says of a later ask's update).
    /// Without it, a new notification gets the usual options, and an update in place stays list only (VAULT-MESSAGING
    /// §10.4.1: no notification for each ask of a batch; IOS-PLAN §4.12 "Unchanged") unless the change's new asks include a
    /// time-critical one and no gate of the banner said list only: then the system banner (``Answer/alert``). Blocked:
    /// removed; ended: when its banner ask is known as answered or expired and no other ask of the batch is open. The replay
    /// is unchanged. Where the banner cannot show, at once: a new notification the system banner, kept for its ask; an
    /// update the list only, recording nothing. Otherwise a wait of at most ``wait`` for the change to be taken and its banner
    /// chosen; with neither by then the same, kept for its banner ask (or, not taken, for the change's count). A wait that
    /// ends blocked, ended or no longer posted records nothing, nor does a cancelled one (chosen; not in the spec: an update
    /// whose ask is not known yet records nothing, so the ask can still get its in-app banner).
    private func answerLater(
        _ note: Note, blocked: @escaping @MainActor () -> Bool, active: @escaping @MainActor () -> Bool,
        posted: @escaping @MainActor () -> Bool
    ) async -> Answer {
        guard let item = note.itemID, let count = note.laterAsk else { return .usual }
        if blocked() || laterEnded(note, item, count) { return .remove }
        if note.replay { return .usual }
        if let a = laterKnown(note, item, count) { return a }
        let claim = Self.claimKey(Self.laterID(item, count))
        if gatesOpen == false { return ranOut(note, item, count, listOnly: true) }
        return await wait(for: laterKey(item, count) ?? claim) { [weak self] how in
            guard let self else { return .usual }
            if blocked() || laterEnded(note, item, count) || !posted() { return .remove }
            if let a = laterKnown(note, item, count) { return a }
            if how == .cancelled { return .usual }
            if !active() { return .remove }
            return ranOut(note, item, count, listOnly: false)
        }
    }

    /// A later ask with no in-app banner chosen for it: a new notification gets the system banner, kept for its ask (or the
    /// change's count); an update in place records nothing unless its time-critical ask is known, which then gets the system
    /// banner (so it gets no in-app banner beside it).
    private func ranOut(_ note: Note, _ item: String, _ count: Int, listOnly: Bool) -> Answer {
        let k = laterKey(item, count)
        let claim = Self.claimKey(Self.laterID(item, count))
        guard note.update else { return later(choose(k ?? claim, .system, listOnly: listOnly), note, k) }
        guard let k, !listOnly else { return .usual }
        return later(choose(k, .system), note, k)
    }

    /// The ask whose banner answers for the change of [itemID] at [count], once the change is taken with one.
    private func laterKey(_ itemID: String, _ count: Int) -> String? {
        if case .taken(let k?) = laterState(itemID, count) { return k }
        return nil
    }

    /// A later ask's answer when it is known: its change was taken with no banner ask, or dropped; its banner ask has a choice,
    /// or is known as answered or expired; or a wait for its count ran out.
    private func laterKnown(_ note: Note, _ itemID: String, _ count: Int) -> Answer? {
        switch laterState(itemID, count) {
        case .taken(nil):
            // A new notification shows its system banner: kept for the count, so that an ask that takes it later (reopened)
            // gets no in-app banner beside it. An update in place shows none, and leaves that banner open.
            if !note.update { choose(Self.claimKey(Self.laterID(itemID, count)), .system) }
            return .usual
        case .dropped: return .usual
        case .taken(let k?):
            if let c = choices[k] { return later(c, note, k) }
            if known(k) { return .usual }
        case .pending, nil:
            if let c = choices[Self.claimKey(Self.laterID(itemID, count))] { return later(c, note, nil) }
        }
        return nil
    }

    /// A later ask's answer by its change's banner, whose ask is [key] (nil: no time-critical ask known): the in-app one gives
    /// the sound and the list only, or for an update in place the list only (``Answer/usual`` on a passive notification).
    /// None: the usual options, except for an update in place whose time-critical ask got no in-app banner with no gate saying
    /// list only, which gets the system banner.
    private func later(_ c: Choice, _ note: Note, _ key: String?) -> Answer {
        if c == .inApp { return note.update ? .usual : .inApp }
        guard note.update, let key, !listOnly.contains(key) else { return .usual }
        return .alert
    }

    /// A later ask's notification ends with its banner ask when that ask is known as answered or expired, judged by its batch.
    private func laterEnded(_ note: Note, _ itemID: String, _ count: Int) -> Bool {
        guard let k = laterKey(itemID, count) else { return false }
        return ended(note, k)
    }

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
}
