import Foundation
import VettIDData

/// What a new time-critical request says in the in-app banner (IOS-PLAN §4.12; ANDROID-PLAN §4 "The approvals indicator" 7 and
/// 11): which of the four texts it gets.
public enum ApprovalArrivalKind: Equatable, Sendable {
    /// A challenge with `purpose: "signin"`: "Sign in to <Name>?".
    case signin
    /// A challenge with `purpose: "approval"` and an `approval.pending` request: "<Name> asks you to approve".
    case approval
    /// A challenge with no purpose: "<Name> asks you to confirm it is you".
    case confirm
    /// A session request: "<Name> asks for access".
    case session
}

/// A new time-critical request to announce: its Approvals [entry] (its [key] is ``PendingApproval/key``), the feed item that
/// announced it ([itemID], the item View marks read; View opens the entry by its [key]) and its [kind]. [batchCount]: for a
/// batch's later ask, the batch item's newest `count` among the changes it answers for; nil for a first ask.
public struct ApprovalArrival: Equatable, Sendable {
    public var key: String
    /// Its feed item; empty for an owed ask the feed never replayed (``ArrivalBanner/waitingList(_:)``).
    public var itemID: String
    public var kind: ApprovalArrivalKind
    public var entry: PendingApproval
    public var batchCount: Int?

    public init(key: String, itemID: String, kind: ApprovalArrivalKind, entry: PendingApproval, batchCount: Int? = nil) {
        self.key = key
        self.itemID = itemID
        self.kind = kind
        self.entry = entry
        self.batchCount = batchCount
    }
}

/// A feed item as the batch rule reads it: what ``ApprovalArrivals/itemsChanged(_:at:)`` needs of ``FeedItem``. [ref]: the
/// batch's first ask, which is never one of its later asks.
public struct ArrivalFeedItem: Equatable, Sendable {
    public var itemID: String
    public var kind: String
    public var connectionID: String?
    public var count: Int?
    public var ref: String?

    public init(itemID: String, kind: String, connectionID: String?, count: Int?, ref: String? = nil) {
        self.itemID = itemID
        self.kind = kind
        self.connectionID = connectionID
        self.count = count
        self.ref = ref
    }
}

/// A batch change: the item [itemID]'s `count` passed through [counts] at once, one later ask for each count (a range, so
/// that a count that jumps far is one change, not one per count).
public struct LaterChange: Equatable, Hashable, Sendable {
    public var itemID: String
    public var counts: ClosedRange<Int>

    /// The counts of this change outside [other]'s.
    func outside(_ other: LaterChange) -> [LaterChange] {
        guard other.itemID == itemID else { return [self] }
        var parts: [LaterChange] = []
        if counts.lowerBound < other.counts.lowerBound {
            parts.append(LaterChange(itemID: itemID, counts: counts.lowerBound...other.counts.lowerBound - 1))
        }
        if counts.upperBound > other.counts.upperBound {
            parts.append(LaterChange(itemID: itemID, counts: other.counts.upperBound + 1...counts.upperBound))
        }
        return parts
    }

    public init(itemID: String, counts: ClosedRange<Int>) {
        self.itemID = itemID
        self.counts = counts
    }

    public init(itemID: String, count: Int) { self.init(itemID: itemID, counts: count...count) }

    /// Whether the notification of [itemID] at [count] is this change's.
    public func contains(_ itemID: String, _ count: Int) -> Bool { self.itemID == itemID && counts.contains(count) }

    func overlaps(_ other: LaterChange) -> Bool { itemID == other.itemID && counts.overlaps(other.counts) }
}

/// A batch change taken with its connection's new asks: [key] is the ask whose in-app banner answers for the change's
/// notification (the newest time-critical one among them), nil when none of them is time-critical. Never a guess at which
/// ask the change brought: the change does not name it.
public struct LaterLink: Equatable, Sendable {
    public var change: LaterChange
    public var key: String?

    public init(change: LaterChange, key: String?) {
        self.change = change
        self.key = key
    }
}

/// Which new entries get a banner (ANDROID-PLAN §4 "The approvals indicator" 5 (a) and 7), pure. An arrival is a feed item that
/// reached the app as new (``FeedManager/onArrival``), never a waiting ask replayed after a passed check
/// (``FeedManager/onWaitingAsk``) and never an entry a list read brought back: a read of the open asks after a hold, a lock or
/// a restart cannot tell those from a request that came just now. The item is matched to its Approvals entry by key
/// (``FeedAsks/approvalKey(_:ref:)``), which may be listed a moment after the item; each entry is yielded once.
///
/// A connection's later ask within the batch window (VAULT-MESSAGING §10.4.1) changes its batch's feed item, whatever kind the
/// batch started as (it keeps its first ask's kind, so every ask kind is watched; its `count`
/// grows; the item keeps the first ask's `ref`, and the status the member left, so ``FeedManager/onArrival`` may not fire). That
/// change is read from the items (``itemsChanged(_:at:)``). Nothing the change carries names the ask it brought (the item
/// keeps its first ask's `ref`, and the count and `seq` name none; VAULT-MESSAGING §10.4.1, §10.9), and the asks listed near
/// it in time may be others: so a change is never linked to one ask by timing. Once new asks of the batch's kinds are listed
/// for its connection, the connection's waiting counts are taken, at most one per new ask (oldest first; the rest wait for
/// more asks): the newest of those asks that is time-critical from arrival gets the in-app banner, by its own entry key, so
/// that View opens a real ask, and the counts' notifications are answered by that banner (``LaterLink``); the other asks
/// get none. Counts taken with no time-critical ask stay open: a time-critical ask of the connection listed later, with no
/// count waiting, still gets the in-app banner for them. Time decides only which asks are new (``batchSlack``), never
/// which ask a count brought (all chosen; not in the spec).
public struct ApprovalArrivals: Equatable, Sendable {
    /// The most arrivals kept while their entries are not listed yet (the oldest go first).
    static let waitingLimit = 64
    /// The most keys remembered as announced; past it, those no longer listed are forgotten.
    static let shownLimit = 256
    /// How long an arrival waits for its entry to be listed (chosen; not in the spec).
    static let waitingLife: TimeInterval = 30
    /// How much older than a batch's change an entry may be and still be one of its connection's new asks: a freshness
    /// filter, the one place time still decides, never a link (chosen; not in the spec).
    static let batchSlack: TimeInterval = 10

    /// [held]: left waiting by the last take though listed (the scene only inactive): it does not expire until a take that
    /// does not hold it.
    private struct Waiting: Equatable, Sendable { var key: String; var itemID: String; var at: Date; var held = false }
    private struct Batch: Equatable, Sendable {
        var connectionID: String
        var itemID: String
        /// The count before the change, and after it.
        var from: Int
        var count: Int
        var at: Date
        /// The batch's first ask, never a later one.
        var first: String?
        var held = false

        var counts: Int { count - from }
    }
    private var waiting: [Waiting] = []
    private var batches: [Batch] = []
    /// Counts taken with no time-critical ask, kept open for one listed later (``waitingLife`` from their change).
    private var opened: [Batch] = []
    private var counts: [String: Int] = [:]
    private var shown: Set<String> = []
    /// When each key was first listed here: a list read stamps every open ask as received now, so this, kept across
    /// ``reset()``, tells a new ask from an old one listed again (an unlock). At most ``listedLimit`` keys besides those listed
    /// now, oldest first out.
    private var firstListed: [String: Date] = [:]
    private var listedOrder: [String] = []
    /// How many first listings are kept (chosen; not in the spec).
    static let listedLimit = 512

    public init() {}

    public static func == (a: ApprovalArrivals, b: ApprovalArrivals) -> Bool {
        a.shown == b.shown && a.counts == b.counts && a.waiting.map(\.key) == b.waiting.map(\.key)
            && a.waiting.map(\.itemID) == b.waiting.map(\.itemID) && a.batches.map(\.itemID) == b.batches.map(\.itemID)
    }

    /// The text kind of [entry] when it is time-critical from arrival (``OpenApprovalRules/criticalFromArrival(_:)``), else nil: a
    /// challenge of any purpose, a session request and an `approval.pending` request.
    public static func kind(of entry: PendingApproval) -> ApprovalArrivalKind? {
        switch entry {
        case .authentication(let a):
            switch a.purpose {
            case .signin: .signin
            case .approval: .approval
            case .absent: .confirm
            }
        case .device(let d):
            if DeviceAsks.isSession(d) { .session } else if DeviceAsks.isHeld(d) { .approval } else { nil }
        default: nil
        }
    }

    /// A feed item of [kind] with [ref] and [itemID] arrived as new at [at]. Nothing for a kind that is not time-critical from
    /// arrival.
    public mutating func arrived(kind: String, ref: String?, itemID: String, at: Date = Date()) {
        guard let key = FeedAsks.approvalKey(kind, ref: ref), key.hasPrefix("auth:") || key.hasPrefix("device:") else { return }
        guard !shown.contains(key), !waiting.contains(where: { $0.key == key }) else { return }
        waiting.append(Waiting(key: key, itemID: itemID, at: at))
        if waiting.count > Self.waitingLimit { waiting.removeFirst(waiting.count - Self.waitingLimit) }
    }

    /// The feed's items changed. A batch whose `count` grew since it was last seen has a new ask at [at] for each count it
    /// passed, returned as one change. An item seen for the first time (a full read, the first items after the feed was
    /// cleared) only sets the count: it is never a change.
    @discardableResult
    public mutating func itemsChanged(_ items: [ArrivalFeedItem], at: Date = Date()) -> [LaterChange] {
        var changes: [LaterChange] = []
        for i in items where FeedAsks.askKinds.contains(i.kind) {
            let count = i.count ?? 1
            if let before = counts[i.itemID], count > before, let c = i.connectionID {
                batches.append(Batch(
                    connectionID: c, itemID: i.itemID, from: before, count: count, at: at,
                    first: FeedAsks.approvalKey(i.kind, ref: i.ref)
                ))
                changes.append(LaterChange(itemID: i.itemID, counts: before + 1...count))
            }
            counts[i.itemID] = count
        }
        // Items no longer in the feed (answered, archived, deleted) are forgotten.
        let listed = Set(items.map(\.itemID))
        counts = counts.filter { listed.contains($0.key) }
        return changes
    }

    /// Whether an arrival waits for its entry to be listed.
    public var isWaiting: Bool { !waiting.isEmpty || !batches.isEmpty || !opened.isEmpty }

    /// The arrivals whose entries are in [entries] now, oldest first, each once for ever (until ``reset()``); an arrival whose
    /// entry is not there stays waiting for ``waitingLife`` after [now]. An entry that is not time-critical from arrival is
    /// consumed and yields nothing. A connection's batch changes yield the newest time-critical ask among the new asks listed
    /// with them; the others are not shown later.
    public mutating func take(_ entries: [PendingApproval], now: Date = Date()) -> [ApprovalArrival] {
        takeAll(entries, now: now).arrivals
    }

    /// What ``takeAll(_:now:holding:)`` took: the arrivals; the keys of entries that came and get no banner ([quiet]: an entry
    /// that is not time-critical from arrival, or a batch's new ask that is not the one its changes' banner is for); and each
    /// batch change with the ask whose banner answers for it ([links]).
    public struct Taken: Equatable, Sendable {
        public var arrivals: [ApprovalArrival] = []
        public var quiet: [String] = []
        /// The other time-critical asks taken with a batch's change beside its banner ask (``arrivals``): used up with it, each
        /// with no banner of its own (they are among ``quiet``).
        public var others: [ApprovalArrival] = []
        public var links: [LaterLink] = []
    }

    /// ``take(_:now:)``, with what else was taken (``Taken``). [holding]: the keys left waiting though their entries are
    /// listed (the banner cannot show only because the scene is not active, and they have no choice yet): they are taken
    /// later, within ``waitingLife``; a connection's changes whose banner ask is held wait with it.
    public mutating func takeAll(
        _ entries: [PendingApproval], now: Date = Date(), holding: (String) -> Bool = { _ in false }
    ) -> Taken {
        age(entries, now: now)
        guard isWaiting else { return Taken() }
        let byKey = Dictionary(entries.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        var t = Taken()
        for i in waiting.indices where byKey[waiting[i].key] != nil && holding(waiting[i].key) { waiting[i].held = true }
        waiting.removeAll { w in
            guard let entry = byKey[w.key], !w.held else { return false }
            if shown.insert(w.key).inserted {
                if let kind = Self.kind(of: entry) {
                    t.arrivals.append(ApprovalArrival(key: w.key, itemID: w.itemID, kind: kind, entry: entry))
                } else {
                    t.quiet.append(w.key)
                }
            }
            return true
        }
        takeBatches(entries, now: now, holding: holding, into: &t)
        if shown.count > Self.shownLimit { shown.formIntersection(byKey.keys) }
        return t
    }

    /// Notes when [entries] were first listed, and lets what waits, not held by the last take, run out.
    private mutating func age(_ entries: [PendingApproval], now: Date) {
        for e in entries where firstListed[e.key] == nil {
            firstListed[e.key] = now
            listedOrder.append(e.key)
        }
        var over = listedOrder.count - Self.listedLimit
        if over > 0 {
            // Oldest first, never a key listed now.
            let listedNow = Set(entries.map(\.key))
            listedOrder.removeAll { k in
                guard over > 0, !listedNow.contains(k) else { return false }
                firstListed[k] = nil
                over -= 1
                return true
            }
        }
        waiting.removeAll { !$0.held && now.timeIntervalSince($0.at) > Self.waitingLife }
        batches.removeAll { !$0.held && now.timeIntervalSince($0.at) > Self.waitingLife }
        opened.removeAll { !$0.held && now.timeIntervalSince($0.at) > Self.waitingLife }
        for i in waiting.indices { waiting[i].held = false }
        for i in batches.indices { batches[i].held = false }
        for i in opened.indices { opened[i].held = false }
    }

    /// Holds [c]'s counts, waiting and reopened, while its ask is held.
    private mutating func hold(_ c: String) {
        for i in batches.indices where batches[i].connectionID == c { batches[i].held = true }
        for i in opened.indices where opened[i].connectionID == c { opened[i].held = true }
    }

    /// Takes each connection's waiting batch counts once new asks of the batch's kinds are listed for it (``LaterLink``), at
    /// most one count per new ask; with no count waiting, counts taken before with no time-critical ask take one.
    private mutating func takeBatches(
        _ entries: [PendingApproval], now: Date, holding: (String) -> Bool, into t: inout Taken
    ) {
        var connections: [String] = []
        for b in batches + opened where !connections.contains(b.connectionID) { connections.append(b.connectionID) }
        for c in connections {
            var changes = batches.filter { $0.connectionID == c }
            let reopen = changes.isEmpty
            if reopen { changes = opened.filter { $0.connectionID == c } }
            let fresh = freshAsks(entries, of: c, for: changes, now: now, critical: reopen)
            guard !fresh.isEmpty else { continue }
            let ask = Self.newestCritical(fresh)
            if let ask, holding(ask.key) {
                hold(c)
                continue
            }
            let taken: [Batch]
            if reopen {
                opened.removeAll { $0.connectionID == c }
                taken = changes
            } else {
                let split = Self.take(fresh.count, of: changes)
                taken = split.taken
                batches = batches.filter { $0.connectionID != c } + split.rest
                if ask == nil { opened += taken }
            }
            shown.formUnion(fresh.map(\.key))
            for b in taken {
                t.links.append(LaterLink(change: LaterChange(itemID: b.itemID, counts: b.from + 1...b.count), key: ask?.key))
            }
            if let ask, let kind = Self.kind(of: ask), let last = taken.last {
                t.arrivals.append(ApprovalArrival(key: ask.key, itemID: last.itemID, kind: kind, entry: ask, batchCount: last.count))
            }
            t.quiet += fresh.map(\.key).filter { $0 != ask?.key }
            if let last = taken.last { t.others += Self.others(fresh, beside: ask, of: last) }
        }
    }

    /// The time-critical asks of [fresh] other than [ask], each an arrival of [last]'s item.
    private static func others(_ fresh: [PendingApproval], beside ask: PendingApproval?, of last: Batch) -> [ApprovalArrival] {
        fresh.compactMap { e in
            guard e.key != ask?.key, let kind = kind(of: e) else { return nil }
            return ApprovalArrival(key: e.key, itemID: last.itemID, kind: kind, entry: e, batchCount: last.count)
        }
    }

    /// The asks of [c] new with [changes]: of the batch's kinds, not shown, not a batch's first, not one whose own arrival
    /// waits, received and first listed here at most ``batchSlack`` before them; with [critical], only those time-critical
    /// from arrival.
    private func freshAsks(
        _ entries: [PendingApproval], of c: String, for changes: [Batch], now: Date, critical: Bool
    ) -> [PendingApproval] {
        let firsts = Set(changes.compactMap(\.first)).union(waiting.map(\.key))
        let since = (changes.map(\.at).min() ?? now).addingTimeInterval(-Self.batchSlack)
        return entries.filter { e in
            e.connectionID == c && Self.batchKinds.contains { e.key.hasPrefix($0) } && !shown.contains(e.key)
                && !firsts.contains(e.key) && e.receivedAt >= since && (firstListed[e.key] ?? now) >= since
                && (!critical || Self.kind(of: e) != nil)
        }
    }

    /// The oldest [n] counts of [changes], and the counts left.
    private static func take(_ n: Int, of changes: [Batch]) -> (taken: [Batch], rest: [Batch]) {
        var left = n
        var taken: [Batch] = []
        var rest: [Batch] = []
        for b in changes {
            guard left > 0 else {
                rest.append(b)
                continue
            }
            let k = min(left, b.counts)
            var head = b
            head.count = b.from + k
            taken.append(head)
            left -= k
            if k < b.counts {
                var tail = b
                tail.from = b.from + k
                rest.append(tail)
            }
        }
        return (taken, rest)
    }

    /// The newest of [asks] that is time-critical from arrival (the later in the list of two received together), or nil.
    private static func newestCritical(_ asks: [PendingApproval]) -> PendingApproval? {
        var best: PendingApproval?
        for a in asks where kind(of: a) != nil {
            if let b = best, a.receivedAt < b.receivedAt { continue }
            best = a
        }
        return best
    }

    /// The key types of a batch's asks (``FeedAsks/askKinds``).
    static let batchKinds = ["auth:", "grant:", "critical:"]

    /// Takes [key] as a passed check's replay named it (``ArrivalBanner/waitingAsk(kind:ref:itemID:)``): true unless its
    /// arrival was taken already, here or by an earlier replay, whose banner was decided then (owed or delivered). Taken, it is
    /// never an arrival again: the feed sending its item once more, or a later check's replay, owes it nothing.
    public mutating func take(_ key: String) -> Bool { shown.insert(key).inserted }

    /// Whether [key] arrived here and waits to be taken (a live arrival not listed yet, or held while the scene is inactive).
    func waits(_ key: String) -> Bool { waiting.contains { $0.key == key } }

    /// The vault locked, a hold or the app lock began, or the app went to the background: what waits is forgotten (it would
    /// come as a banner long after), and what was announced stays so.
    public mutating func reset() {
        waiting = []
        batches = []
        opened = []
    }

    /// The feed was cleared (a lock, a hold, a wipe): the batch counts go, so that the next read sets them again without a change.
    public mutating func forgetFeed() {
        counts = [:]
        reset()
    }
}
