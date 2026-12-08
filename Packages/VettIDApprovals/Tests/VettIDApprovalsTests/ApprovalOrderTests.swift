import Foundation
import Testing
@testable import VettIDApprovals
@testable import VettIDData

// Fixtures stay on one line each.
// swiftlint:disable line_length

/// The Approvals list's order and a row's countdown (ANDROID-PLAN §4 "The approvals indicator" 5; IOS-PLAN §4.12). Android has
/// not built it; a grant request stands in for a location request, time-critical in its last 2 minutes.
@Suite struct ApprovalOrderTests {
    typealias Open = OpenApprovalsTests
    static let now = Open.now

    static func keys(_ approvals: [PendingApproval], at: Date = now) -> [String] {
        ApprovalOrder.ordered(AskBatches.group(approvals), now: at).map { entry in
            switch entry {
            case .one(let a): a.key
            case .batch(_, let asks): "batch:" + asks.map(\.key).joined(separator: "+")
            }
        }
    }

    /// Time-critical entries first, soonest deadline first, then the rest newest first.
    @Test func timeCriticalFirstSoonestDeadlineFirstThenNewestFirst() {
        let list: [PendingApproval] = [
            Open.grant("g-old", nil, conn: "c-1", at: Open.sec(-300)),
            Open.auth("a-late", Open.sec(300), conn: "c-2", at: Open.sec(-200)),
            Open.grant("g-new", nil, conn: "c-3", at: Open.sec(-10)),
            Open.grant("g-90", Open.sec(90), conn: "c-4", at: Open.sec(-400)),
            Open.auth("a-soon", Open.sec(100), conn: "c-5", at: Open.sec(-500)),
            Open.grant("g-far", Open.sec(900), conn: "c-6", at: Open.sec(-100)),
        ]
        #expect(Self.keys(list) == [
            Open.grant("g-90", nil).key, Open.auth("a-soon", nil).key, Open.auth("a-late", nil).key,
            Open.grant("g-new", nil).key, Open.grant("g-far", nil).key, Open.grant("g-old", nil).key,
        ])
    }

    /// A time-critical entry without a deadline (the clock alone) follows those with one and precedes the rest.
    @Test func aCriticalEntryWithNoDeadlineFollowsThoseWithOne() {
        let list: [PendingApproval] = [
            Open.grant("g-new", nil, conn: "c-1", at: Open.sec(-10)),
            Open.auth("a-none", nil, conn: "c-2", at: Open.sec(-500)),
            Open.auth("a-exp", Open.sec(900), conn: "c-3", at: Open.sec(-600)),
        ]
        #expect(Self.keys(list) == [Open.auth("a-exp", nil).key, Open.auth("a-none", nil).key, Open.grant("g-new", nil).key])
    }

    /// A batch counts by the earliest deadline among its asks, and is time-critical when any of them is.
    @Test func aBatchIsPlacedByItsEarliestAsk() {
        let batch: [PendingApproval] = [Open.auth("a1", Open.sec(500), conn: "c-a", at: Open.sec(-60)), Open.grant("g1", Open.sec(60), conn: "c-a", at: Open.sec(-30))]
        let other = Open.auth("a2", Open.sec(200), conn: "c-s", at: Open.sec(-20))
        let entries = AskBatches.group(batch + [other])
        #expect(entries.count == 2)
        #expect(ApprovalOrder.countdown(entries[0], now: Self.now)?.deadline == Open.sec(60) || ApprovalOrder.countdown(entries[1], now: Self.now)?.deadline == Open.sec(60))
        #expect(Self.keys(batch + [other]) == ["batch:" + batch.map(\.key).joined(separator: "+"), other.key])
        // A batch with one critical ask among quiet ones is time-critical.
        let quiet: [PendingApproval] = [Open.grant("q1", Open.sec(900), conn: "c-k", at: Open.sec(-60)), Open.grant("q2", Open.sec(90), conn: "c-k", at: Open.sec(-30))]
        let later = Open.grant("later", Open.sec(1500), conn: "c-p", at: Open.sec(-5))
        #expect(Self.keys([later] + quiet).first == "batch:" + quiet.map(\.key).joined(separator: "+"))
    }

    /// A sign-in's countdown is neutral, every other kind's urgent; a batch is urgent when any critical ask is.
    @Test func aSignInIsNeutralAndOtherKindsAreUrgent() {
        let now = Self.now
        #expect(ApprovalOrder.countdown(.one(Open.auth("s", Open.sec(80), .signin)), now: now) == ApprovalCountdown(deadline: Open.sec(80), urgent: false))
        #expect(ApprovalOrder.countdown(.one(Open.auth("a", Open.sec(80))), now: now) == ApprovalCountdown(deadline: Open.sec(80), urgent: true))
        #expect(ApprovalOrder.countdown(.one(Open.grant("g", Open.sec(80))), now: now)?.urgent == true)
        #expect(ApprovalOrder.countdown(.one(Open.device("device.session.pending", Open.sec(300))), now: now)?.urgent == true)
        let mixed = ApprovalEntry.batch(connectionID: "c-a", asks: [Open.auth("s", Open.sec(80), .signin), Open.auth("a", Open.sec(200))])
        #expect(ApprovalOrder.countdown(mixed, now: now) == ApprovalCountdown(deadline: Open.sec(80), urgent: true))
        let signIns = ApprovalEntry.batch(connectionID: "c-a", asks: [Open.auth("s1", Open.sec(80), .signin), Open.auth("s2", Open.sec(200), .signin)])
        #expect(ApprovalOrder.countdown(signIns, now: now)?.urgent == false)
    }

    /// No countdown once the deadline has passed, for an entry that is not time-critical, or for one with no deadline; and a
    /// passed deadline leaves the order.
    @Test func noCountdownOnceExpiredOrWhenNotCritical() {
        let now = Self.now
        #expect(ApprovalOrder.countdown(.one(Open.auth("a", Open.sec(-1))), now: now) == nil)
        #expect(ApprovalOrder.countdown(.one(Open.auth("a", Open.sec(0))), now: now) == nil)
        #expect(ApprovalOrder.countdown(.one(Open.grant("g", Open.sec(600))), now: now) == nil)
        #expect(ApprovalOrder.countdown(.one(Open.grant("g", nil)), now: now) == nil)
        #expect(ApprovalOrder.countdown(.one(Open.auth("a", nil)), now: now) == nil)
        #expect(!ApprovalOrder.isTimeCritical(.one(Open.auth("a", Open.sec(-1))), now: now))
        #expect(ApprovalOrder.isTimeCritical(.one(Open.auth("a", nil)), now: now))
        // As time passes a quiet grant becomes critical and moves up; an expired one drops out of the front.
        let list: [PendingApproval] = [Open.auth("a", Open.sec(100), conn: "c-1", at: Open.sec(-10)), Open.grant("g", Open.sec(500), conn: "c-2", at: Open.sec(-50))]
        #expect(Self.keys(list) == [list[0].key, list[1].key])
        #expect(Self.keys(list, at: Open.sec(390)) == [list[1].key, list[0].key])
        #expect(Self.keys(list, at: Open.sec(101)) == [list[0].key, list[1].key])
    }

    /// The state hands the list in this order.
    @Test @MainActor func theStateOrdersItsEntries() {
        var s = ApprovalsState()
        s.approvals = [Open.grant("g-new", nil, conn: "c-1", at: Open.sec(-10)), Open.auth("a1", Open.sec(90), conn: "c-2", at: Open.sec(-500))]
        #expect(s.ordered(now: Self.now).map(\.key) == [Open.auth("a1", nil).key, Open.grant("g-new", nil).key])
    }

    /// A batch's expired ask does not count: its deadline is the earliest among the asks still open.
    @Test func aBatchsExpiredAskDoesNotCount() {
        let batch = ApprovalEntry.batch(connectionID: "c-a", asks: [Open.auth("old", Open.sec(-30), conn: "c-a"), Open.grant("g", Open.sec(60), conn: "c-a")])
        #expect(ApprovalOrder.countdown(batch, now: Self.now) == ApprovalCountdown(deadline: Open.sec(60), urgent: true))
        let allGone = ApprovalEntry.batch(connectionID: "c-a", asks: [Open.auth("o1", Open.sec(-30), conn: "c-a"), Open.auth("o2", Open.sec(-5), conn: "c-a")])
        #expect(ApprovalOrder.countdown(allGone, now: Self.now) == nil && !ApprovalOrder.isTimeCritical(allGone, now: Self.now))
    }

    /// Rows do not move as time passes: the order is held from the last change of the list's content, and only an arrival (or a
    /// removal) sorts again.
    @Test func timeAloneDoesNotMoveRows() {
        let list: [PendingApproval] = [
            Open.grant("g-new", nil, conn: "c-1", at: Open.sec(-10)),
            Open.auth("a-soon", Open.sec(100), conn: "c-2", at: Open.sec(-500)),
            Open.grant("g-late", Open.sec(500), conn: "c-3", at: Open.sec(-50)),
        ]
        let entries = AskBatches.group(list)
        let held = ApprovalOrder.ordered(entries, now: Self.now).map(\.key)
        #expect(held == [list[1].key, list[0].key, list[2].key])
        // Later, a-soon has expired and g-late is in its last 2 minutes: sorting again would move them, holding does not.
        #expect(ApprovalOrder.ordered(entries, now: Open.sec(390)).map(\.key) != held)
        #expect(ApprovalOrder.arranged(entries, order: held, now: Self.now.addingTimeInterval(390)).map(\.key) == held)
        #expect(ApprovalOrder.identity(entries) == ApprovalOrder.identity(AskBatches.group(list.reversed())))
        // An arrival changes the content: the order is computed again, at that moment.
        let arrival = Open.auth("a-new", Open.sec(80), conn: "c-4", at: Open.sec(0))
        let more = AskBatches.group(list + [arrival])
        #expect(ApprovalOrder.identity(more) != ApprovalOrder.identity(entries))
        let resorted = ApprovalOrder.ordered(more, now: Self.now).map(\.key)
        #expect(resorted.first == arrival.key)
        // Until then a new key follows the held order.
        #expect(ApprovalOrder.arranged(more, order: held, now: Self.now.addingTimeInterval(390)).map(\.key) == held + [arrival.key])
        #expect(ApprovalOrder.arranged(more, order: resorted, now: Self.now.addingTimeInterval(390)).map(\.key) == resorted)
        // No order held yet (or none of its keys is here): the sort at that moment, not the list as given.
        let sorted = ApprovalOrder.ordered(entries, now: Self.now).map(\.key)
        #expect(sorted != entries.map(\.key))
        #expect(ApprovalOrder.arranged(entries, order: [], now: Self.now).map(\.key) == sorted)
        #expect(ApprovalOrder.arranged(entries, order: ["gone"], now: Self.now).map(\.key) == sorted)
    }

    /// The list's clock is a function of the approvals alone: no tick before a grant's countdown window opens at its deadline
    /// less 2 minutes, then a tick each second (aligned to its deadline) up to the deadline, then the change points again.
    @Test func theListClockTicksInsideEachCountdownWindow() {
        let start = Self.now
        let list = [Open.grant("g", Open.sec(300), conn: "c-1")]
        func instants(_ l: [PendingApproval], covered: Bool = false) -> [Date] { Array(ApprovalsListTimes(l, covered: covered).instants(from: start)) }
        let all = instants(list)
        #expect(all.first == start && all[1] == Open.sec(180))  // nothing in between: no countdown at the start
        let window = all.dropFirst(1).prefix(121).map(\.timeIntervalSinceReferenceDate)
        #expect(window.count == 121 && zip(window, window.dropFirst()).allSatisfy { abs($1 - $0 - 1) < 0.001 })
        #expect(all.last == Open.sec(300) && all.count == 122)
        // Already inside the window (and critical from arrival): ticks from the start, aligned to the deadline.
        let inside = Array(ApprovalsListTimes([Open.auth("a", Open.sec(10.5), conn: "c-2")], covered: false).instants(from: start))
        #expect(inside.count == 12 && inside[1] == Open.sec(0.5) && inside.last == Open.sec(10.5))
        // A quiet entry far off waits for its window; one with no deadline never ticks; covered: the start alone.
        #expect(instants([Open.grant("q", Open.sec(900), conn: "c-3")])[1] == Open.sec(780))
        #expect(instants([Open.grant("n", nil, conn: "c-3")]) == [start])
        #expect(instants(list, covered: true) == [start])
        #expect(instants([]) == [start])
    }
}
// swiftlint:enable line_length
