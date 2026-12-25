import Foundation
import VettIDData

extension BannerChoices {
    /// Marks [keys] delivered by their own key, with or without a reservation (a replay, a timed-out wait), the oldest
    /// forgotten past ``deliveredCap``.
    /// A key still open or owed is never evicted at the cap.
    func markDelivered(_ keys: [String]) {
        for k in keys where !deliveredKeys.contains(k) { deliveredKeys.append(k) }
        var over = deliveredKeys.count - Self.deliveredCap
        guard over > 0 else { return }
        deliveredKeys.removeAll { k in
            guard over > 0, !isOpen(k), !owed.isOwed(k) else { return false }
            over -= 1
            return true
        }
    }

    /// A replay's answer: the usual options, except for an ask whose in-app banner showed since this check's replay window
    /// opened (its read failed, then succeeded): the list and the sound only, one banner per check.
    func replayAnswer(_ key: String?) -> Answer {
        guard let key, shownSinceCheck.contains(key), choices[key] == .inApp else { return .usual }
        return .inApp
    }

    /// Forgets the delivered marks (a vault lock, a wipe: what was owed goes with them).
    func forgetDelivered() { deliveredKeys = [] }

    /// What an owed request's delivery reads (IOS-PLAN 0.1.96 §4.12): the iPhone's banner settings as last read (nil while
    /// a read is under way or before the first), a wait for that read, a sleep, the clock, and whether a request is owed now
    /// (``ArrivalBanner``'s ledger).
    public struct Owed {
        public var bannersShow: @MainActor () -> Bool? = { true }
        public var settingsRead: @MainActor () async -> Void = {}
        public var sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
        public var now: @MainActor () -> Date = { Date() }
        public var isOwed: @MainActor (String) -> Bool = { _ in false }
        public init() {}
    }

    /// How long after its posting a pending presentation of an owed request is waited for (IOS-PLAN 0.1.96 §4.12).
    nonisolated static let owedLimit: Duration = .seconds(3)

    /// The time left of [note]'s 3 s after its posting (3 s when its posting time is not known).
    func owedLeft(_ note: Note) -> Duration {
        guard let p = note.postedAt else { return Self.owedLimit }
        let left = Self.owedLimit - .milliseconds(Int(owed.now().timeIntervalSince(p) * 1_000))
        return max(.zero, left)
    }

    /// A `willPresent` more than 3 s after its posting, for a request still owed, is answered `[]` and its notification
    /// removed: the owed in-app banner follows (IOS-PLAN 0.1.96 §4.12). One whose owed banner appeared is no longer owed.
    func isLate(_ note: Note) -> Bool {
        guard note.postedAt != nil, let key = askKey(note), owed.isOwed(key) else { return false }
        return owedLeft(note) == .zero
    }

    /// The ask [note] is for: a batch's later ask's own key once its change is taken with one, else the notification's.
    func askKey(_ note: Note) -> String? {
        if let item = note.itemID, let count = note.laterAsk, let k = laterKey(item, count) { return k }
        return note.key
    }

    /// A notification handed over with a banner among its options. Delivered when the iPhone's settings allow a banner; a
    /// read of them still under way is waited for within the 3 s after the posting, and one still unknown then delivered
    /// nothing. A removal after the handoff (the background, a read, a lock) does not undo a delivery.
    /// [still]: read again after that wait; when the request was blocked, removed, ended or cleared meanwhile, nothing is
    /// delivered and false is returned (the answer becomes none).
    func delivered(_ note: Note, relied: String?, still: @MainActor () -> Bool) async -> Bool {
        var shows = owed.bannersShow()
        if shows == nil {
            let readFirst = await firstOf(owed.settingsRead, or: owed.sleep, owedLeft(note))
            guard still() else {
                handed(relied, shown: false)
                return false
            }
            // Settled by the 3 s: a result published after them is not credited.
            shows = readFirst ? owed.bannersShow() : nil
        }
        if shows == true { markDelivered([note.key, askKey(note), relied].compactMap { $0 }) }
        handed(relied, shown: shows == true)
        return true
    }

    /// Waits for [read] or [sleep] of [limit], whichever ends first, the other cancelled: a read that ignores cancellation
    /// does not hold the bound. True when the read ended first.
    private func firstOf(
        _ read: @escaping @MainActor () async -> Void, or sleep: @escaping @Sendable (Duration) async throws -> Void,
        _ limit: Duration
    ) async -> Bool {
        let race = Race()
        return await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            race.continuation = c
            race.tasks = [
                Task { @MainActor in
                    await read()
                    race.end(readFirst: true)
                },
                Task { @MainActor in
                    try? await sleep(limit)
                    race.end(readFirst: false)
                },
            ]
        }
    }

    /// How many keys are kept as delivered by their own key (chosen; not in the spec).
    static let deliveredCap = 512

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
    /// and the item's `count` that brought it. Before phase P the item names no later ask, so the count is never linked to one:
    /// it is answered by the in-app banner it got when it was taken with its connection's new asks (``laterTaken(_:banner:)``).
    public struct Note: Equatable, Sendable {
        public var kind: String
        public var ref: String?
        public var connectionID: String?
        public var replay: Bool
        public var update: Bool
        public var itemID: String?
        /// None on a passed check's replay, whatever count its item carries: a replay is for the ask it names only (IOS-PLAN
        /// 0.1.96 §4.12), and its banner answers for no later ask.
        public var laterAsk: Int? {
            get { replay ? nil : count }
            set { count = newValue }
        }
        private var count: Int?
        /// When the notification was posted (delivered to the center), for the owed request's 3 s bound.
        public var postedAt: Date?
        /// The notifier's posting of [itemID] this notification is (``FeedNotifier/posting(_:)``): a replay's wait is settled
        /// only by its own posting's handoff.
        public var posting: Int?
        /// The notification service extension's notification (a push), not the app's own: a wait that ends with the scene not
        /// active gives it the usual options, since there a push must show (IOS-PLAN §4.12, from phase P).
        public var fromExtension: Bool

        public init(
            kind: String, ref: String?, connectionID: String? = nil, replay: Bool = false, update: Bool = false,
            itemID: String? = nil, laterAsk: Int? = nil, postedAt: Date? = nil, posting: Int? = nil, fromExtension: Bool = false
        ) {
            self.kind = kind
            self.ref = ref
            self.connectionID = connectionID
            self.replay = replay
            self.update = update
            self.itemID = itemID
            self.count = laterAsk
            self.postedAt = postedAt
            self.posting = posting
            self.fromExtension = fromExtension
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

/// Two waits racing: the first to end resumes the waiter, once, with which it was, and cancels the other.
@MainActor private final class Race {
    var continuation: CheckedContinuation<Bool, Never>?
    var tasks: [Task<Void, Never>] = []

    func end(readFirst: Bool) {
        continuation?.resume(returning: readFirst)
        continuation = nil
        for t in tasks { t.cancel() }
    }
}
