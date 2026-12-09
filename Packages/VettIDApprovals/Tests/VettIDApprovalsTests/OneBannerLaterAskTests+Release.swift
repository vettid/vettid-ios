import Foundation
import Testing
@testable import VettIDApprovals
@testable import VettIDData

/// A system choice released as its notification's presentation is abandoned (IOS-PLAN 0.1.95 §4.12): the arrival kept as
/// its request's fallback is offered its in-app banner at the next update, once, through the banner as in the app.
extension OneBannerLaterAskTests {
    /// [ready]: a step the answer under way waits on; when it failed, the answer is cancelled so that the test ends.
    func started(_ ready: Bool, _ task: Task<BannerChoices.Answer, Never>, _ step: Comment) -> Bool {
        if !ready {
            task.cancel()
            Issue.record(step)
        }
        return ready
    }

    /// The notification of [ref], whose request has a system choice, replaced before it is handed over: none, and the choice
    /// is released unless a banner was delivered for it. Should it wait (no choice), its 2 s run out, so that it fails rather
    /// than hangs.
    func abandon(_ b: ArrivalBanner, _ ref: String) async -> BannerChoices.Answer {
        let reads = BannerChoicesHandoffTests.Reads(1)
        let note = Note(kind: Self.signin, ref: ref, connectionID: "c1")
        let asked = clock.asked(BannerChoices.wait)
        let task = Task { await b.choices.answer(note, blocked: { false }, active: { true }, posted: { reads.posted() }) }
        for _ in 0..<500 where clock.asked(BannerChoices.wait) == asked { await Task.yield() }
        clock.pass(BannerChoices.wait)
        return await task.value
    }

    /// The request a1's wait runs out (its system banner), its entry is kept in the turn of the handoff (used up with no
    /// banner), and the handoff finds the notification replaced: the choice is released, and nothing shows before the next
    /// update. False when a step failed.
    func releasedAtTheHandoff(_ b: ArrivalBanner) async -> Bool {
        b.arrived(kind: Self.signin, ref: "a1", itemID: "i1")
        let reads = BannerChoicesHandoffTests.Reads(2) {
            #expect(b.choices.choices["auth:a1"] != nil, "the wait's system choice")
            b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
            #expect(b.current == nil, "used up with no banner")
        }
        let revision = b.revision
        let note = Note(kind: Self.signin, ref: "a1", connectionID: "c1")
        let task = Task { await b.choices.answer(note, blocked: { false }, active: { true }, posted: { reads.posted() }) }
        guard started(await clock.waitForAsks(1, of: BannerChoices.wait), task, "the wait began") else { return false }
        clock.pass(BannerChoices.wait)
        #expect(await task.value == .remove)
        #expect(reads.left < 0, "the handoff found it replaced")
        #expect(b.current == nil && b.revision > revision, "offered at the next update, which the revision asks for")
        return true
    }

    /// A count's new notification waits past its deadline (its timer not run yet), its count is then taken with its ask (the
    /// count's system banner goes to the ask, whose arrival is used up with no banner), and the notification is replaced
    /// before its handoff: no banner showed, so the ask's in-app banner is offered at the next update, and shows.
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
        guard started(await waitUntil { b.choices.waitingKeys > 0 }, task, "the wait began") else { return }
        stuck.instant.withLock { $0 = stuck.base.advanced(by: BannerChoices.wait) }
        b.update(entries: [Self.a1, Self.a2], mayShow: true, text: { $0.key })
        #expect(b.current == nil, "the ask's arrival is used up by the count's system banner")
        stuck.release.open()
        #expect(await task.value == .remove)
        #expect(b.current == nil)
        b.update(entries: [Self.a1, Self.a2], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a2")
    }

    /// A single request's wait runs out, its entry is kept in the turn of the handoff, and the notification is replaced: its
    /// in-app banner shows at the next update.
    @Test func anAbandonedRequestGetsItsInAppBannerAgain() async {
        let b = banner()
        guard await releasedAtTheHandoff(b) else { return }
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a1")
    }

    /// Two arrivals taken together: the newer one's banner shows and the older one gets the system banner, which ends its
    /// notification's wait; that notification is replaced before the handoff, and the older one's banner then replaces the
    /// newer one's.
    @Test func ofTwoTakenTogetherTheAbandonedOlderGetsItsInAppBanner() async {
        let b = banner()
        b.arrived(kind: Self.signin, ref: "a1", itemID: "i1")
        b.arrived(kind: Self.signin, ref: "b1", itemID: "i2")
        let reads = BannerChoicesHandoffTests.Reads(2)
        let note = Note(kind: Self.signin, ref: "a1", connectionID: "c1")
        let task = Task { await b.choices.answer(note, blocked: { false }, active: { true }, posted: { reads.posted() }) }
        guard started(await clock.waitForAsks(1, of: BannerChoices.wait), task, "the wait began") else { return }
        b.update(entries: [Self.a1, Self.b1], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:b1" && b.choices.choices["auth:a1"] == .system)
        #expect(await task.value == .remove)
        b.update(entries: [Self.a1, Self.b1], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a1")
    }

    /// A request arriving while another's banner shows, whose notification shows a banner (its system banner), then replaced
    /// before the handoff: its in-app banner replaces the one showing at the next update.
    @Test func anAbandonedRequestWhoseNotificationHadABannerGetsItsInAppBanner() async {
        let b = banner()
        b.arrived(kind: Self.signin, ref: "b1", itemID: "i2")
        b.update(entries: [Self.b1], mayShow: true, text: { $0.key })
        alerting.withLock { _ = $0.insert("i1") }
        b.arrived(kind: Self.signin, ref: "a1", itemID: "i1")
        b.update(entries: [Self.b1, Self.a1], mayShow: true, text: { $0.key })
        #expect(await waitUntil { b.choices.choices["auth:a1"] == .system }, "the notifier's answer: a banner shows")
        #expect(b.current?.arrival.key == "auth:b1")
        #expect(await abandon(b, "a1") == .remove)
        b.update(entries: [Self.b1, Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a1")
    }

    /// A single request's wait past its deadline, its timer not run yet, when its entry is kept: the wait ends first (the
    /// system banner, the arrival kept), the notification is then replaced at the handoff, and the in-app banner shows at the
    /// next update.
    @Test func anOverdueWaitAbandonedAtTheHandoffGetsItsInAppBanner() async {
        let stuck = BannerChoicesWaitTests.StuckTimer()
        let clock = clock
        let b = ArrivalBanner(taps: taps, now: { Samples.t0 }, sleep: { try await clock.sleep($0) }, choices: stuck.choices())
        b.arrived(kind: Self.signin, ref: "a1", itemID: "i1")
        let reads = BannerChoicesHandoffTests.Reads(2)
        let note = Note(kind: Self.signin, ref: "a1", connectionID: "c1")
        let task = Task { await b.choices.answer(note, blocked: { false }, active: { true }, posted: { reads.posted() }) }
        guard started(await waitUntil { b.choices.waitingKeys > 0 }, task, "the wait began") else { return }
        stuck.instant.withLock { $0 = stuck.base.advanced(by: BannerChoices.wait) }
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current == nil && b.choices.choices["auth:a1"] == .system, "the wait ran out first")
        stuck.release.open()
        #expect(await task.value == .remove)
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a1")
    }

    /// Released with a sheet up at the next update: no in-app banner, then or later (offered once; the list only).
    @Test func aReleasedChoiceUnderASheetOffersNoBanner() async {
        let sheet = Flag()
        let b = banner(sheet: sheet)
        guard await releasedAtTheHandoff(b) else { return }
        sheet.on = true
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        sheet.on = false
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current == nil && b.choices.choices["auth:a1"] == .system)
    }

    /// Released with the member on the Approvals list at the next update: no in-app banner, then or later.
    @Test func aReleasedChoiceOnTheApprovalsListOffersNoBanner() async {
        let b = banner()
        guard await releasedAtTheHandoff(b) else { return }
        b.update(entries: [Self.a1], mayShow: false, text: { $0.key })
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current == nil && b.choices.choices["auth:a1"] == .system)
    }

    /// Released with only the scene not active (Control Center pulled down): kept, and shown when the scene is active again.
    @Test func aReleasedChoiceWhileOnlyInactiveShowsOnReturn() async {
        let b = banner()
        guard await releasedAtTheHandoff(b) else { return }
        b.update(entries: [Self.a1], mayShow: false, onlyInactive: true, text: { $0.key })
        #expect(b.current == nil)
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a1")
    }

    /// Released, then answered before the next update (it left the open list): no banner.
    @Test func aReleasedChoiceWhoseAskWasAnsweredOffersNoBanner() async {
        let b = banner()
        guard await releasedAtTheHandoff(b) else { return }
        b.update(entries: [], mayShow: true, text: { $0.key })
        #expect(b.current == nil && b.fallbackKeys.isEmpty)
    }

    /// Released, with the app lock up at the next update: no banner, then or once it is unlocked.
    @Test func aReleasedChoiceUnderTheAppLockOffersNoBanner() async {
        let locked = Flag()
        let b = banner(locked: locked)
        guard await releasedAtTheHandoff(b) else { return }
        locked.on = true
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        locked.on = false
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current == nil)
    }

    /// A system banner delivered for the request: its fallback goes, and holds no place.
    @Test func aDeliveredChoiceKeepsNoFallback() async {
        let b = banner()
        b.arrived(kind: Self.signin, ref: "a1", itemID: "i1")
        b.update(entries: [Self.a1], mayShow: false, text: { $0.key })
        #expect(b.fallbackKeys == ["auth:a1"])
        #expect(await answerNow(b, Note(kind: Self.signin, ref: "a1", connectionID: "c1")) == .usual, "its system banner shows")
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.fallbackKeys.isEmpty)
        #expect(await abandon(b, "a1") == .remove)
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current == nil)
    }

    /// Past ``ArrivalBanner/fallbackLimit``, the oldest fallback's system choice is kept for good: its notification, abandoned,
    /// releases nothing, presented again it gets the usual options (its system banner), and no update gives it the in-app
    /// banner. The next oldest is still offered.
    @Test func atTheCapTheOldestKeepsItsSystemBannerForGood() async {
        let b = banner()
        let n = ArrivalBanner.fallbackLimit + 1
        let entries = (0..<n).map { Samples.auth("x\($0)", conn: "c\($0)", purpose: .signin) }
        // Taken in two updates: fewer arrivals wait at once than the fallbacks kept.
        for part in [0..<n / 2, n / 2..<n] {
            for i in part { b.arrived(kind: Self.signin, ref: "x\(i)", itemID: "ix\(i)") }
            b.update(entries: Array(entries[..<part.upperBound]), mayShow: false, text: { $0.key })
        }
        #expect(b.fallbackKeys.count == ArrivalBanner.fallbackLimit && b.fallbackKeys.first == "auth:x1")
        #expect(await abandon(b, "x0") == .remove)
        b.update(entries: entries, mayShow: true, text: { $0.key })
        #expect(b.current == nil && b.choices.choices["auth:x0"] == .system)
        #expect(await answerNow(b, Note(kind: Self.signin, ref: "x0", connectionID: "c1")) == .usual, "its system banner")
        #expect(await abandon(b, "x1") == .remove)
        b.update(entries: entries, mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:x1")
    }

    /// Two released before one update: the newer's banner shows, and the older keeps its system choice for good.
    @Test func ofTwoReleasedTogetherTheNewerShowsAndTheOlderKeepsItsSystemBanner() async {
        let b = banner()
        b.arrived(kind: Self.signin, ref: "a1", itemID: "i1")
        b.arrived(kind: Self.signin, ref: "b1", itemID: "i2")
        b.update(entries: [Self.a1, Self.b1], mayShow: false, text: { $0.key })
        #expect(await abandon(b, "a1") == .remove)
        #expect(await abandon(b, "b1") == .remove)
        b.update(entries: [Self.a1, Self.b1], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:b1")
        #expect(await abandon(b, "a1") == .remove)
        #expect(b.choices.choices["auth:a1"] == .system, "kept for good")
    }
}
