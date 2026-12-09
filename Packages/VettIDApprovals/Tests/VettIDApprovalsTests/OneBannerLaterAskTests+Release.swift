import Foundation
import Testing
@testable import VettIDApprovals
@testable import VettIDData

/// A system choice released as its notification's presentation is abandoned (IOS-PLAN 0.1.95 §4.12): the request whose
/// arrival it used up is offered its in-app banner again, through the banner as in the app.
extension OneBannerLaterAskTests {
    /// A count's new notification waits past its deadline (its timer not run yet), its count is then taken with its ask (the
    /// count's system banner goes to the ask, whose arrival is used up with no banner), and the notification is replaced
    /// before its handoff: no banner showed, so the ask's in-app banner is offered again, and shows.
    @Test func anAbandonedCountsAskGetsItsInAppBannerAgain() async {
        let stuck = BannerChoicesWaitTests.StuckTimer()
        let clock = clock
        let b = ArrivalBanner(taps: taps, now: { Samples.t0 }, sleep: { try await clock.sleep($0) }, choices: stuck.choices())
        firstAsk(b, inApp: false)
        b.itemsChanged(Self.batch(2))
        let reads = BannerChoicesHandoffTests.Reads(2)
        let task = Task {
            await b.choices.answer(Self.later(2), blocked: { false }, active: { true }, posted: { reads.posted() })
        }
        while b.choices.waitingKeys == 0 { await Task.yield() }
        stuck.instant.withLock { $0 = stuck.base.advanced(by: BannerChoices.wait) }
        b.update(entries: [Self.a1, Self.a2], mayShow: true, text: { $0.key })
        #expect(b.current == nil, "the ask's arrival is used up by the count's system banner")
        stuck.release.withLock { $0 = true }
        #expect(await task.value == .remove)
        #expect(b.current?.arrival.key == "auth:a2")
    }

    /// A single request's wait runs out (its system banner), its entry is kept in the same turn (used up with no banner), and
    /// its notification is replaced before the handoff: its in-app banner is offered again, and shows.
    @Test func anAbandonedRequestGetsItsInAppBannerAgain() async {
        let b = banner()
        b.arrived(kind: Self.signin, ref: "a1", itemID: "i1")
        let reads = BannerChoicesHandoffTests.Reads(2)
        let note = Note(kind: Self.signin, ref: "a1", connectionID: "c1")
        let task = Task { await b.choices.answer(note, blocked: { false }, active: { true }, posted: { reads.posted() }) }
        await clock.waitForAsks(1)
        clock.pass(BannerChoices.wait)
        while b.choices.choices["auth:a1"] == nil { await Task.yield() }
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current == nil)
        #expect(await task.value == .remove)
        #expect(b.current?.arrival.key == "auth:a1")
    }

    /// The same, with a sheet up when the choice is released: no in-app banner (the gates are read live).
    @Test func aReleasedChoiceUnderASheetOffersNoBanner() async {
        let sheet = Flag()
        let b = banner(sheet: sheet)
        b.arrived(kind: Self.signin, ref: "a1", itemID: "i1")
        let reads = BannerChoicesHandoffTests.Reads(2)
        let note = Note(kind: Self.signin, ref: "a1", connectionID: "c1")
        let task = Task { await b.choices.answer(note, blocked: { false }, active: { true }, posted: { reads.posted() }) }
        await clock.waitForAsks(1)
        clock.pass(BannerChoices.wait)
        while b.choices.choices["auth:a1"] == nil { await Task.yield() }
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        sheet.on = true
        #expect(await task.value == .remove)
        #expect(b.current == nil)
    }

    /// The same, with the member on the Approvals list when the choice is released: no in-app banner.
    @Test func aReleasedChoiceOnTheApprovalsListOffersNoBanner() async {
        let b = banner()
        b.arrived(kind: Self.signin, ref: "a1", itemID: "i1")
        let reads = BannerChoicesHandoffTests.Reads(2)
        let note = Note(kind: Self.signin, ref: "a1", connectionID: "c1")
        let task = Task { await b.choices.answer(note, blocked: { false }, active: { true }, posted: { reads.posted() }) }
        await clock.waitForAsks(1)
        clock.pass(BannerChoices.wait)
        while b.choices.choices["auth:a1"] == nil { await Task.yield() }
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        b.update(entries: [Self.a1], mayShow: false, text: { $0.key })
        #expect(await task.value == .remove)
        #expect(b.current == nil)
    }
}
