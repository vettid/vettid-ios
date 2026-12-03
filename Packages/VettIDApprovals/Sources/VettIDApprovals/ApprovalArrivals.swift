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
/// announced it ([itemID], which View opens as a notification tap does) and its [kind].
public struct ApprovalArrival: Equatable, Sendable {
    public var key: String
    public var itemID: String
    public var kind: ApprovalArrivalKind
    public var entry: PendingApproval

    public init(key: String, itemID: String, kind: ApprovalArrivalKind, entry: PendingApproval) {
        self.key = key
        self.itemID = itemID
        self.kind = kind
        self.entry = entry
    }
}

/// Which new entries get a banner (ANDROID-PLAN §4 "The approvals indicator" 5 (a) and 7), pure. An arrival is a feed item that
/// reached the app as new (``FeedManager/onArrival``), never a waiting ask replayed after a passed check
/// (``FeedManager/onWaitingAsk``) and never an entry a list read brought back: a read of the open asks after a hold, a lock or
/// a restart cannot tell those from a request that came just now. The item is matched to its Approvals entry by key
/// (``FeedAsks/approvalKey(_:ref:)``), which may be listed a moment after the item; each entry is yielded once.
public struct ApprovalArrivals: Equatable, Sendable {
    /// The most arrivals kept while their entries are not listed yet (the oldest go first).
    static let waitingLimit = 64
    /// The most keys remembered as announced; past it, those no longer listed are forgotten.
    static let shownLimit = 256

    private var waiting: [(key: String, itemID: String)] = []
    private var shown: Set<String> = []

    public init() {}

    public static func == (a: ApprovalArrivals, b: ApprovalArrivals) -> Bool {
        a.shown == b.shown && a.waiting.map(\.key) == b.waiting.map(\.key) && a.waiting.map(\.itemID) == b.waiting.map(\.itemID)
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

    /// A feed item of [kind] with [ref] and [itemID] arrived as new. Nothing for a kind that is not time-critical from arrival.
    public mutating func arrived(kind: String, ref: String?, itemID: String) {
        guard let key = FeedAsks.approvalKey(kind, ref: ref), key.hasPrefix("auth:") || key.hasPrefix("device:") else { return }
        guard !shown.contains(key), !waiting.contains(where: { $0.key == key }) else { return }
        waiting.append((key, itemID))
        if waiting.count > Self.waitingLimit { waiting.removeFirst(waiting.count - Self.waitingLimit) }
    }

    /// Whether an arrival waits for its entry to be listed.
    public var isWaiting: Bool { !waiting.isEmpty }

    /// The arrivals whose entries are in [entries] now, oldest first, each once for ever (until ``reset()``); an arrival whose
    /// entry is not there stays waiting. An entry that is not time-critical from arrival is consumed and yields nothing.
    public mutating func take(_ entries: [PendingApproval]) -> [ApprovalArrival] {
        guard !waiting.isEmpty else { return [] }
        let byKey = Dictionary(entries.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        var out: [ApprovalArrival] = []
        waiting.removeAll { w in
            guard let entry = byKey[w.key] else { return false }
            if shown.insert(w.key).inserted, let kind = Self.kind(of: entry) {
                out.append(ApprovalArrival(key: w.key, itemID: w.itemID, kind: kind, entry: entry))
            }
            return true
        }
        if shown.count > Self.shownLimit { shown.formIntersection(byKey.keys) }
        return out
    }

    /// The vault locked, a hold or the app lock began, or the app went to the background: what waits is forgotten (it would
    /// come as a banner long after), and what was announced stays so.
    public mutating func reset() { waiting = [] }
}
