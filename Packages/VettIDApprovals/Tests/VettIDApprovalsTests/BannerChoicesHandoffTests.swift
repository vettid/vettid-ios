import Foundation
import os
import Testing
@testable import VettIDApprovals
@testable import VettIDData

/// What `willPresent` is handed (IOS-PLAN 0.1.95 §4.12): the answer read again in the turn it is returned, a batch's update in
/// place kept list only wherever a gate said so, and its system banner given once per ask; and the routes by which that
/// system banner comes.
@MainActor
@Suite struct BannerChoicesHandoffTests {
    typealias Note = BannerChoices.Note

    let clock = ArrivalBannerTests.TestSleep()
    static let signin = "connection.authenticate.requested"

    final class Flag: @unchecked Sendable { var on = false }

    func choices() -> BannerChoices {
        let c = BannerChoices(now: { BannerChoicesWaitTests.t }, sleep: { [clock] in try await clock.sleep($0) })
        c.gatesOpen = true
        return c
    }

    static func note(_ ref: String = "a1") -> Note { Note(kind: signin, ref: ref, connectionID: "c1") }

    /// The batch's notification for [count], before phase P.
    static func later(_ count: Int, update: Bool) -> Note {
        Note(kind: signin, ref: "a1", connectionID: "c1", update: update, itemID: "batch-1", laterAsk: count)
    }

    static func change(_ counts: ClosedRange<Int>) -> LaterChange { LaterChange(itemID: "batch-1", counts: counts) }

    func answer(_ c: BannerChoices, _ n: Note, posted: @escaping @MainActor () -> Bool = { true }) async -> BannerChoices.Answer {
        await c.answer(n, blocked: { false }, active: { true }, posted: posted)
    }

    /// The answer of a notification expected with no wait. Should it wait, its 2 s run out, so that it fails rather than hangs.
    func answerNow(_ c: BannerChoices, _ n: Note) async -> BannerChoices.Answer {
        let asked = clock.asked.count
        let task = Task { await answer(c, n) }
        for _ in 0..<500 where clock.asked.count == asked { await Task.yield() }
        clock.pass(BannerChoices.wait)
        return await task.value
    }

    // MARK: - The handoff

    /// A wait answered by its entry's choice, and the vault locked before the answer is handed over: none, removed. The
    /// choice made as the entry was kept stays; nothing more is recorded.
    @Test func aLockBetweenTheWaitsEndAndTheHandoffRemovesIt() async throws {
        let c = choices()
        let blocked = Flag()
        let task = Task { await c.answer(Self.note(), blocked: { blocked.on }, active: { true }) }
        try await clock.waitForAsks(1)
        c.choose("auth:a1", .inApp)
        blocked.on = true
        #expect(await task.value == .remove)
        clock.pass(BannerChoices.wait)
    }

    /// Counts the readings of a notification's posting: posted for the first [reads], replaced after.
    /// A notification posted for [reads] reads of it; at the first read after those (the one that finds it replaced),
    /// [replaced] runs first, in that read's turn.
    final class Reads: @unchecked Sendable {
        var left: Int
        let replaced: @MainActor () -> Void
        init(_ reads: Int, replaced: @escaping @MainActor () -> Void = {}) {
            left = reads
            self.replaced = replaced
        }
        @MainActor func posted() -> Bool {
            left -= 1
            if left == -1 { replaced() }
            return left >= 0
        }
    }

    /// A wait that ran out (the system banner kept for the request), and the notification replaced before the answer is
    /// handed over: none, and the system choice that presentation made is undone, so the request can still get its in-app
    /// banner.
    @Test func anAbandonedHandoffReleasesItsChoice() async throws {
        let c = choices()
        let reads = Reads(2)
        let task = Task { await c.answer(Self.note(), blocked: { false }, active: { true }, posted: { reads.posted() }) }
        try await clock.waitForAsks(1)
        clock.pass(BannerChoices.wait)
        #expect(await task.value == .remove)
        #expect(c.choices["auth:a1"] == nil, "the choice is released")
        #expect(c.choose("auth:a1", .inApp) == .inApp)
    }

    /// A system choice made by an abandoned presentation that another notification of the request was also answered by,
    /// before that one showed its banner: no banner was shown yet, so it is released (at worst a second banner, never none);
    /// the other still shows its system banner.
    @Test func anUndeliveredChoiceIsReleasedThoughAnotherWaitedForIt() async throws {
        let c = choices()
        let other = Task { await answer(c, Self.note()) }
        try await clock.waitForAsks(1)
        c.gatesOpen = false
        let reads = Reads(1)
        #expect(await c.answer(Self.note(), blocked: { false }, active: { true }, posted: { reads.posted() }) == .remove)
        #expect(c.choices["auth:a1"] == nil)
        #expect(await other.value == .usual)
        clock.pass(BannerChoices.wait)
    }

    /// A count's wait past its deadline is settled as the count is taken (its system choice moves to the ask), and its
    /// notification is replaced before the handoff: the ask's reservation is released, and it can get its in-app banner.
    @Test func anAbandonedCountsReservationIsReleasedAtItsAsk() async throws {
        let stuck = BannerChoicesWaitTests.StuckTimer()
        let c = stuck.choices()
        c.laterSeen(Self.change(2...2))
        let reads = Reads(2)
        let task = Task {
            await c.answer(Self.later(2, update: false), blocked: { false }, active: { true }, posted: { reads.posted() })
        }
        try #require(await waitUntil { c.waitingKeys > 0 }, "the wait began")
        stuck.instant.withLock { $0 = stuck.base.advanced(by: BannerChoices.wait) }
        c.laterTaken(Self.change(2...2), banner: "auth:a2")
        stuck.release.open()
        #expect(await task.value == .remove)
        #expect(c.choices["auth:a2"] == nil)
        #expect(c.choose("auth:a2", .inApp) == .inApp, "the in-app banner can show")
    }

    /// Two notifications of one request wait, the wait runs out (the system choice), and both are replaced before their
    /// handoffs: no banner was shown, so the choice is released.
    @Test func twoAbandonedWaitersReleaseTheChoice() async throws {
        let c = choices()
        let first = Reads(2)
        let second = Reads(2)
        let a = Task { await c.answer(Self.note(), blocked: { false }, active: { true }, posted: { first.posted() }) }
        let b = Task { await c.answer(Self.note(), blocked: { false }, active: { true }, posted: { second.posted() }) }
        try await clock.waitForAsks(2)
        clock.pass(BannerChoices.wait)
        let answers = [await a.value, await b.value]
        #expect(answers == [.remove, .remove])
        #expect(c.choices["auth:a1"] == nil)
    }

    /// A wait ran out (the system choice), another notification of the request then shows that system banner, and the first
    /// is replaced before its handoff: a banner was shown for the choice, which is kept. The order is the test's own, not the
    /// scheduler's: the wait ends inside one synchronous step of the test, and the other notification is answered in the next,
    /// with no suspension between them where the first could hand over (its choice is undone by a handoff that shows nothing,
    /// so it is there to be seen only until then).
    @Test func aBannerShownFromTheChoiceKeepsIt() async throws {
        let stuck = BannerChoicesWaitTests.StuckTimer()
        let c = stuck.choices()
        let reads = Reads(2)
        let a = Task { await c.answer(Self.note(), blocked: { false }, active: { true }, posted: { reads.posted() }) }
        defer { a.cancel() }
        try #require(await waitUntil { c.waitingKeys > 0 }, "its wait began")
        stuck.instant.withLock { $0 = stuck.base.advanced(by: BannerChoices.wait) }
        // The deadline passed: this ends the wait as a timeout, and the system choice is made, in this step.
        #expect(c.choose("auth:a1", .inApp) == .system, "its wait ran out: the system choice")
        // Answered on the main actor at once, with nothing to wait for: its system banner.
        #expect(await answer(c, Self.note()) == .usual, "its system banner")
        #expect(await a.value == .remove)
        #expect(c.choices["auth:a1"] == .system)
        stuck.release.open()
    }

    /// The order the old form of the test above could lose: the first notification's handoff completes before anyone looks at
    /// its choice. The choice it made is then gone for good (an abandoned handoff that showed nothing releases it), so a
    /// poll for it, however long, can never see it.
    @Test func aChoiceReleasedByTheFirstHandoffIsGoneForGood() async throws {
        let c = choices()
        let reads = Reads(2)
        let a = Task { await c.answer(Self.note(), blocked: { false }, active: { true }, posted: { reads.posted() }) }
        defer { a.cancel() }
        try await clock.waitForAsks(1, of: BannerChoices.wait)
        clock.pass(BannerChoices.wait)
        #expect(await a.value == .remove)
        for _ in 0..<1_000 { await Task.yield() }
        #expect(c.choices["auth:a1"] == nil, "released, and never made again")
    }

    /// A count's notification showed its system banner, the count is then taken with its ask, and an update of the count is
    /// abandoned: the reservation moved with its delivered banner, and is kept.
    @Test func aDeliveredReservationMovesWithTheClaim() async {
        let c = choices()
        c.laterSeen(Self.change(2...2))
        #expect(await answerNow(c, Self.later(2, update: false)) == .usual)
        c.laterTaken(Self.change(2...2), banner: "auth:a2")
        let reads = Reads(1)
        let update = await c.answer(Self.later(2, update: true), blocked: { false }, active: { true }, posted: { reads.posted() })
        #expect(update == .remove)
        #expect(c.choices["auth:a2"] == .system)
    }

    /// An answer given with no wait reads the posting too: a notification no longer posted gets none.
    @Test func anImmediateAnswerReadsThePosting() async {
        let c = choices()
        c.choose("auth:a1", .inApp)
        #expect(await answer(c, Self.note(), posted: { false }) == .remove)
        #expect(await answer(c, Self.note()) == .inApp)
    }

    // MARK: - List only sticks, and the system banner goes once

    /// A new notification of a count where no banner could show (a sheet up) kept the system banner for the count; its ask,
    /// taken later, keeps the list only for an update in place.
    @Test func aClaimsListOnlyCarriesToItsAsk() async {
        let c = choices()
        c.gatesOpen = false
        c.laterSeen(Self.change(2...2))
        #expect(await answerNow(c, Self.later(2, update: false)) == .usual)
        c.gatesOpen = true
        c.laterTaken(Self.change(2...2), banner: "auth:a2")
        #expect(await answerNow(c, Self.later(2, update: true)) == .usual)
    }

    /// A system choice made with no gate, then a gate that says no for the same ask: list only from then on.
    @Test func aGateAfterASystemChoiceStillKeepsListOnly() async {
        let c = choices()
        c.choose("auth:a2", .system)
        c.choose("auth:a2", .system, listOnly: true)
        c.laterTaken(Self.change(2...2), banner: "auth:a2")
        #expect(await answerNow(c, Self.later(2, update: true)) == .usual)
    }

    /// A batch's update in place is list only, whatever the gates and however often (IOS-PLAN 0.1.96 §4.12): a time-critical
    /// ask it brought that got no banner is owed its in-app banner instead.
    @Test func anUpdateInPlaceIsListOnlyWhateverTheGates() async {
        let c = choices()
        c.choose("auth:a2", .system)
        c.laterTaken(Self.change(2...3), banner: "auth:a2")
        c.gatesOpen = false
        #expect(await answerNow(c, Self.later(2, update: true)) == .usual)
        c.gatesOpen = true
        #expect(await answerNow(c, Self.later(2, update: true)) == .usual)
        #expect(await answerNow(c, Self.later(3, update: true)) == .usual)
        #expect(!c.isDelivered("auth:a2"), "list only delivers no banner")
    }

    /// An ask known as expired by the time its update in place is answered: never the system banner.
    @Test func anExpiredAsksUpdateGetsNoSystemBanner() async {
        let c = choices()
        let expired = PendingApproval.authentication(AuthenticationRequest(
            requestID: "a2", connectionID: "c1", context: nil, receivedAt: BannerChoicesWaitTests.t,
            exp: BannerChoicesWaitTests.t.addingTimeInterval(-1), purpose: .signin
        ))
        c.listed([BannerChoicesWaitTests.auth("a1"), expired], forgets: 0)
        c.choose("auth:a2", .system)
        c.laterTaken(Self.change(2...2), banner: "auth:a2")
        #expect(await answerNow(c, Self.later(2, update: true)) == .usual)
    }

    /// Where the banner cannot show, a notification no longer posted is removed before anything is chosen for it.
    @Test func aGatedNotificationNoLongerPostedChoosesNothing() async {
        let c = choices()
        c.gatesOpen = false
        #expect(await answer(c, Self.note(), posted: { false }) == .remove)
        #expect(c.choices["auth:a1"] == nil)
    }

    /// Two counts linked to one ask: count 2's notification waits with its claim not delivered, count 3's showed its system
    /// banner; count 2 is taken first, then count 3, and count 2's presentation is abandoned: a banner was delivered for the
    /// ask, whose choice stays.
    @Test func linksMeetingAtOneAskKeepItsDeliveredMark() async throws {
        let c = choices()
        c.laterSeen(Self.change(2...2))
        c.laterSeen(Self.change(3...3))
        #expect(await answerNow(c, Self.later(3, update: false)) == .usual, "a banner shown for count 3")
        let reads = Reads(2)
        let first = Task {
            await c.answer(Self.later(2, update: false), blocked: { false }, active: { true }, posted: { reads.posted() })
        }
        try await clock.waitForAsks(2)
        c.choose("later:batch-1#2", .system)
        c.laterTaken(Self.change(2...2), banner: "auth:a2")
        c.laterTaken(Self.change(3...3), banner: "auth:a2")
        #expect(await first.value == .remove)
        #expect(c.choices["auth:a2"] == .system)
        clock.pass(BannerChoices.wait)
    }

    /// A count's delivered system banner moves to its ask, with the choices for keys not listed at their cap: the take's
    /// choice for the ask trims the oldest of them, and the delivered mark still moves with the reservation, so an abandoned
    /// update of the count keeps the ask's choice.
    @Test func aDeliveredMarkMovesToItsAskWithTheUnlistedChoicesAtTheirCap() async {
        let c = choices()
        for i in 0..<BannerChoices.unlistedLimit { c.choose("auth:x\(i)", .system) }
        c.laterSeen(Self.change(2...2))
        #expect(await answerNow(c, Self.later(2, update: false)) == .usual, "a banner shown for count 2")
        c.laterTaken(Self.change(2...2), banner: "auth:a2")
        let reads = Reads(1)
        let update = await c.answer(Self.later(2, update: true), blocked: { false }, active: { true }, posted: { reads.posted() })
        #expect(update == .remove)
        #expect(c.choices["auth:a2"] == .system)
    }

    // MARK: - The timeout against a take

    /// The wait of an update in place has passed its deadline, its timer not run yet, when its count is taken with an ask: it
    /// ran out before the take, with no ask known, so the list only, and no choice for the ask.
    @Test func aWaitPastItsDeadlineIsDecidedBeforeTheTake() async throws {
        let stuck = BannerChoicesWaitTests.StuckTimer()
        let c = stuck.choices()
        c.laterSeen(Self.change(2...2))
        let task = Task { await answer(c, Self.later(2, update: true)) }
        try #require(await waitUntil { c.waitingKeys > 0 }, "the wait began")
        stuck.instant.withLock { $0 = stuck.base.advanced(by: BannerChoices.wait) }
        c.laterTaken(Self.change(2...2), banner: "auth:a2")
        stuck.release.open()
        #expect(await task.value == .usual)
        #expect(c.choices["auth:a2"] == nil)
    }

    // MARK: - A count dropped long ago

    /// A count whose change was seen, then dropped from every list by the caps: still not taken for an item first seen at its
    /// count, so it does not take the first ask's choice.
    @Test func aCountUnderTheItemsFloorIsNotAFirstSeenItem() async {
        let c = choices()
        c.listed([BannerChoicesWaitTests.auth("a1")], forgets: 0)
        c.choose("auth:a1", .inApp)
        c.laterSeen(LaterChange(itemID: "batch-0", count: 2))
        for n in 2...(3 * BannerChoices.laterLimit) { c.laterSeen(LaterChange(itemID: "batch-1", count: n)) }
        let old = Note(kind: Self.signin, ref: "a1", connectionID: "c1", itemID: "batch-0", laterAsk: 2)
        #expect(await answerNow(c, old) == .usual)
    }

    /// An item first seen at count 2 (no change seen for it), then grown to 3: count 2's notification is judged by its own
    /// key, the first ask's, and not as a count dropped.
    @Test func aCountUnderTheLowestSeenIsJudgedByItsOwnKey() async {
        let c = choices()
        c.listed([BannerChoicesWaitTests.auth("a1")], forgets: 0)
        c.choose("auth:a1", .inApp)
        c.laterSeen(LaterChange(itemID: "batch-0", count: 3))
        for n in 2...(2 * BannerChoices.laterLimit) { c.laterSeen(LaterChange(itemID: "batch-1", count: n)) }
        let first = Note(kind: Self.signin, ref: "a1", connectionID: "c1", itemID: "batch-0", laterAsk: 2)
        #expect(await answerNow(c, first) == .inApp)
    }

    // MARK: - Updates in place stay list only

    /// A new notification's wait ran out first (its count kept the system banner), then the count is taken with its ask: the
    /// ask gets no in-app banner, and an update in place of that count stays list only.
    @Test func afterAClaimRanOutTheUpdateStaysListOnly() async {
        let c = choices()
        c.laterSeen(Self.change(2...2))
        #expect(await answerNow(c, Self.later(2, update: false)) == .usual)
        c.laterTaken(Self.change(2...2), banner: "auth:a2")
        #expect(c.choices["auth:a2"] == .system)
        #expect(await answerNow(c, Self.later(2, update: true)) == .usual, "list only")
    }

    /// An update in place waiting while its count is taken with an ask whose banner is still being decided: its wait runs out,
    /// the ask gets the system banner, and the update stays list only.
    @Test func anUpdateWhoseAskIsKnownWhenItRunsOutStaysListOnly() async throws {
        let c = choices()
        c.laterSeen(Self.change(2...2))
        let task = Task { await answer(c, Self.later(2, update: true)) }
        try await clock.waitForAsks(1)
        c.laterTaken(Self.change(2...2), banner: "auth:a2")
        clock.pass(BannerChoices.wait)
        #expect(await task.value == .usual, "list only")
        #expect(c.choices["auth:a2"] == .system)
    }
}
