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
        #expect(await waitUntil { b.choices.waitingKeys > 0 })
        stuck.instant.withLock { $0 = stuck.base.advanced(by: BannerChoices.wait) }
        b.update(entries: [Self.a1, Self.a2], mayShow: true, text: { $0.key })
        #expect(b.current == nil, "the ask's arrival is used up by the count's system banner")
        stuck.release.open()
        #expect(await task.value == .remove)
        #expect(b.current?.arrival.key == "auth:a2")
    }

    /// A single request's wait runs out (its system banner), its entry is kept in the same turn (used up with no banner), and
    /// its notification is replaced before the handoff: its in-app banner is offered again, and shows.
    @Test func anAbandonedRequestGetsItsInAppBannerAgain() async {
        let b = banner()
        b.arrived(kind: Self.signin, ref: "a1", itemID: "i1")
        // The handoff's read finds the notification replaced; the entry is kept in that turn, after the wait ran out.
        let reads = BannerChoicesHandoffTests.Reads(2) {
            #expect(b.choices.choices["auth:a1"] != nil, "the wait's system choice")
            b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
            #expect(b.current == nil, "used up with no banner")
        }
        let note = Note(kind: Self.signin, ref: "a1", connectionID: "c1")
        let task = Task { await b.choices.answer(note, blocked: { false }, active: { true }, posted: { reads.posted() }) }
        #expect(await clock.waitForAsks(1, of: BannerChoices.wait))
        clock.pass(BannerChoices.wait)
        #expect(await task.value == .remove)
        #expect(reads.left < 0, "the handoff found it replaced")
        #expect(b.current?.arrival.key == "auth:a1")
    }

    /// The same, with a sheet up when the choice is released: no in-app banner (the gates are read live).
    @Test func aReleasedChoiceUnderASheetOffersNoBanner() async {
        let sheet = Flag()
        let b = banner(sheet: sheet)
        b.arrived(kind: Self.signin, ref: "a1", itemID: "i1")
        // The handoff's read finds the notification replaced; the entry is kept in that turn, after the wait ran out.
        let reads = BannerChoicesHandoffTests.Reads(2) {
            #expect(b.choices.choices["auth:a1"] != nil, "the wait's system choice")
            b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
            sheet.on = true
        }
        let note = Note(kind: Self.signin, ref: "a1", connectionID: "c1")
        let task = Task { await b.choices.answer(note, blocked: { false }, active: { true }, posted: { reads.posted() }) }
        #expect(await clock.waitForAsks(1, of: BannerChoices.wait))
        clock.pass(BannerChoices.wait)
        #expect(await task.value == .remove)
        #expect(reads.left < 0, "the handoff found it replaced")
        #expect(b.current == nil)
    }

    /// The same, with the member on the Approvals list when the choice is released: no in-app banner.
    @Test func aReleasedChoiceOnTheApprovalsListOffersNoBanner() async {
        let b = banner()
        b.arrived(kind: Self.signin, ref: "a1", itemID: "i1")
        // The handoff's read finds the notification replaced; the entry is kept in that turn, after the wait ran out.
        let reads = BannerChoicesHandoffTests.Reads(2) {
            #expect(b.choices.choices["auth:a1"] != nil, "the wait's system choice")
            b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
            b.update(entries: [Self.a1], mayShow: false, text: { $0.key })
        }
        let note = Note(kind: Self.signin, ref: "a1", connectionID: "c1")
        let task = Task { await b.choices.answer(note, blocked: { false }, active: { true }, posted: { reads.posted() }) }
        #expect(await clock.waitForAsks(1, of: BannerChoices.wait))
        clock.pass(BannerChoices.wait)
        #expect(await task.value == .remove)
        #expect(reads.left < 0, "the handoff found it replaced")
        #expect(b.current == nil)
    }
}
