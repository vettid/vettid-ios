import Foundation
import VettIDData

/// The countdown a time-critical row shows (ANDROID-PLAN §4 "The approvals indicator" 5): [deadline] is the entry's soonest
/// deadline, [urgent] whether it is other than a sign-in (urgency color; a sign-in's is neutral).
public struct ApprovalCountdown: Equatable, Sendable {
    public var deadline: Date
    public var urgent: Bool

    public init(deadline: Date, urgent: Bool) {
        self.deadline = deadline
        self.urgent = urgent
    }
}

/// The order of the Approvals list and a row's countdown (ANDROID-PLAN §4 "The approvals indicator" 5; IOS-PLAN §4.12): time-critical
/// entries first, soonest deadline first, then the others as they are (newest first). The rules of what is time-critical, open
/// and a sign-in are ``OpenApprovalRules``'. A batch counts by the earliest deadline among its asks, and is time-critical when
/// any of its asks is. An entry whose deadline has passed is no longer time-critical. Pure; [now] comes from the screen's clock.
public enum ApprovalOrder {
    private static func asks(_ e: ApprovalEntry) -> [PendingApproval] {
        switch e {
        case .one(let a): [a]
        case .batch(_, let asks): asks
        }
    }

    /// The open asks of [e] at [now] that are time-critical.
    private static func critical(_ e: ApprovalEntry, now: Date) -> [PendingApproval] {
        asks(e).filter { OpenApprovalRules.counts($0, now: now) && OpenApprovalRules.timeCritical($0, now: now) }
    }

    /// Whether [e] is time-critical at [now]: any of its open asks is.
    public static func isTimeCritical(_ e: ApprovalEntry, now: Date) -> Bool { !critical(e, now: now).isEmpty }

    /// The entry's countdown at [now]: nil unless it is time-critical and an open ask of it has a deadline. The deadline is
    /// the earliest among its open asks (a batch's); urgent when any time-critical ask is other than a sign-in.
    public static func countdown(_ e: ApprovalEntry, now: Date) -> ApprovalCountdown? {
        let critical = critical(e, now: now)
        guard !critical.isEmpty else { return nil }
        let open = asks(e).filter { OpenApprovalRules.counts($0, now: now) }
        guard let deadline = open.compactMap(\.exp).min() else { return nil }
        return ApprovalCountdown(deadline: deadline, urgent: critical.contains { !OpenApprovalRules.signIn($0) })
    }

    /// [entries] (newest first) at [now]: time-critical entries with a deadline by soonest deadline, then time-critical entries
    /// with none (the clock alone), then the rest, each group in the order given.
    public static func ordered(_ entries: [ApprovalEntry], now: Date) -> [ApprovalEntry] {
        struct Ranked {
            var index: Int
            var entry: ApprovalEntry
            var group: Int
            var deadline: Date
        }
        let ranked = entries.enumerated().map { i, e -> Ranked in
            if let c = countdown(e, now: now) { return Ranked(index: i, entry: e, group: 0, deadline: c.deadline) }
            if isTimeCritical(e, now: now) { return Ranked(index: i, entry: e, group: 1, deadline: .distantFuture) }
            return Ranked(index: i, entry: e, group: 2, deadline: .distantFuture)
        }
        return ranked.sorted { a, b in
            if a.group != b.group { return a.group < b.group }
            if a.deadline != b.deadline { return a.deadline < b.deadline }
            return a.index < b.index
        }.map(\.entry)
    }

    /// What the list's content is: each entry's key and its asks' keys, sorted. It changes on an arrival or a removal (or a
    /// batch gaining or losing an ask), never by time alone.
    public static func identity(_ entries: [ApprovalEntry]) -> [String] {
        entries.map { e in ([e.key] + asks(e).map(\.key)).joined(separator: "|") }.sorted()
    }

    /// [entries] as the held [order] (entry keys) has them: the order is computed only when the list's content changes or the
    /// screen appears (``ordered(_:now:)``), so that no row moves under the member's finger as time passes: an entry that
    /// expires stays where it is, one entering its last 2 minutes does not jump. (chosen; not in the spec) Entries the order
    /// does not name yet follow it, as given; an order that names none of [entries] (none held yet) is the sort at [now], so
    /// that the first frame is not shown unsorted.
    public static func arranged(_ entries: [ApprovalEntry], order: [String], now: Date) -> [ApprovalEntry] {
        let known = Set(order)
        guard entries.contains(where: { known.contains($0.key) }) else { return ordered(entries, now: now) }
        let rank = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        return entries.enumerated().sorted { a, b in
            let ra = rank[a.element.key] ?? Int.max, rb = rank[b.element.key] ?? Int.max
            return ra != rb ? ra < rb : a.offset < b.offset
        }.map(\.element)
    }
}

/// The instants the Approvals list's clock stops at, a pure function of the open [approvals] (the screen drives a
/// `TimelineView` with it; the view is given ``key`` as its identity, so that it is built again, with the new schedule,
/// whenever these inputs change): every second inside each entry's countdown window (from when
/// it becomes time-critical, its deadline less 2 minutes, or from the start when it is critical from arrival, up to its
/// deadline, the seconds aligned to that deadline), and elsewhere the instants something changes by time alone
/// (``OpenApprovalRules/changesAt(_:)``). [covered]: nothing.
public struct ApprovalsListTimes: Sendable {
    private let windows: [(from: Date, deadline: Date)]
    private let points: [Date]
    private let covered: Bool

    public init(_ approvals: [PendingApproval], covered: Bool) {
        self.covered = covered
        let open = approvals.filter(\.needsDecision)
        windows = open.compactMap { a in
            a.exp.map { exp in
                let opens = exp.addingTimeInterval(-OpenApprovalRules.approvalUrgentSeconds)
                return (OpenApprovalRules.criticalFromArrival(a) ? .distantPast : opens, exp)
            }
        }
        points = OpenApprovalRules.changesAt(approvals)
    }

    /// What the instants depend on, and nothing that changes with time: equal keys, equal instants. A `TimelineView` is given
    /// it as its identity, since SwiftUI does not read a new schedule for a view it keeps.
    public struct Key: Hashable, Sendable {
        let windows: [[Date]]
        let points: [Date]
        let covered: Bool
    }

    public var key: Key { Key(windows: windows.map { [$0.from, $0.deadline] }, points: points, covered: covered) }

    /// The first instant after [t] (nil: none left).
    public func next(after t: Date) -> Date? {
        if covered { return nil }
        var best = points.filter { $0 > t }.min()
        for w in windows where t < w.deadline {
            let c: Date
            if t < w.from {
                c = w.from
            } else {
                let k = (w.deadline.timeIntervalSince(t)).rounded(.up) - 1
                c = w.deadline.addingTimeInterval(-k)
            }
            if c > t, best.map({ c < $0 }) ?? true { best = c }
        }
        return best
    }

    /// [start], then every instant after it.
    public func instants(from start: Date) -> some Sequence<Date> {
        sequence(first: start) { next(after: $0) }
    }
}
