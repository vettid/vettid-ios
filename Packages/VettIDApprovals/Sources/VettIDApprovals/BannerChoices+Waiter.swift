import VettIDData

extension BannerChoices {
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

    /// Time-critical from arrival by its key (ANDROID-PLAN §4 "The approvals indicator" 5 (a)): a challenge, a session request
    /// or an `approval.pending` request. An entry of these that is not (``ApprovalArrivals/kind(of:)``) is chosen
    /// ``Choice/system`` when it is kept.
    static func critical(_ key: String) -> Bool { key.hasPrefix("auth:") || key.hasPrefix("device:") }

    /// The key of a batch change's count: its item and the count.
    static func laterID(_ itemID: String, _ count: Int) -> String { "\(itemID)#\(count)" }

    /// The key under which a later ask's choice is kept while its change is not taken: never an approval key.
    static func claimKey(_ laterID: String) -> String { "later:\(laterID)" }

    /// Whether [key] is the claim of a count within [change].
    static func claim(_ key: String, in change: LaterChange) -> Bool {
        let prefix = "later:\(change.itemID)#"
        guard key.hasPrefix(prefix), let n = Int(key.dropFirst(prefix.count)) else { return false }
        return change.counts.contains(n)
    }

    /// How a wait ended: by the choice, by its deadline, or by the cancellation of the call waiting.
    enum WaitEnd: Equatable {
        case chosen
        case timedOut
        case cancelled
    }

    /// A wait, ended once: by the choice, by the time, or by a cancellation. Its answer is decided as it ends, after it left
    /// its key's waiters.
    @MainActor
    final class Waiter {
        /// The key it waits for (it may move to the key of the ask whose banner answers for a batch change, ``laterTaken(_:banner:)``).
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
