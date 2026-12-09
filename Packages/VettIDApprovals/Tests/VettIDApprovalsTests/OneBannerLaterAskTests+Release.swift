import Foundation
import Testing
@testable import VettIDApprovals
@testable import VettIDData

/// The ledger (IOS-PLAN 0.1.95 §4.12, "One banner per request"; chosen; not in the spec): an open ask whose arrival was used
/// up and that no banner of either kind was delivered for is due its in-app banner, offered at each update while nothing
/// shows, the gates are open and no system presentation of it is in flight. Through the banner as in the app.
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
    /// is released unless a banner was delivered for it. It is answered at once; should it wait instead (no choice), it is
    /// cancelled and the test fails, rather than hangs. Nil then.
    func abandon(_ b: ArrivalBanner, _ ref: String) async -> BannerChoices.Answer? {
        let reads = BannerChoicesHandoffTests.Reads(1)
        let note = Note(kind: Self.signin, ref: ref, connectionID: "c1")
        let asked = clock.asked(BannerChoices.wait)
        let done = Flag()
        let task = Task {
            let a = await b.choices.answer(note, blocked: { false }, active: { true }, posted: { reads.posted() })
            done.on = true
            return a
        }
        _ = await waitUntil { done.on || clock.asked(BannerChoices.wait) > asked }
        guard started(done.on, task, "answered at once") else { return nil }
        return await task.value
    }

    /// The banner showing runs its time out; with asks due, the shell is asked for an update.
    func runOut(_ b: ArrivalBanner) async {
        let revision = b.revision
        #expect(await clock.waitForAsks(1, of: ArrivalBanner.shortDuration), "the banner's time began")
        clock.pass(ArrivalBanner.shortDuration)
        #expect(await waitUntil { b.current == nil })
        #expect(b.revision > revision, "the next update is asked for")
    }

    /// A banner whose notifier read waits at [gate], then answers that the notification shows a banner.
    func heldBanner(_ gate: TestGate) -> ArrivalBanner {
        let clock = clock
        return ArrivalBanner(
            taps: taps, alerted: { _ in
                try? await gate.wait()
                return true
            }, now: { Samples.t0 }, sleep: { try await clock.sleep($0) }, choices: BannerChoices(sleep: { try await clock.sleep($0) })
        )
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
        await firstAsk(b, inApp: false)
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
    /// notification's wait; that notification is replaced before the handoff, and the older one's banner shows once the
    /// newer one's goes.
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
        #expect(b.current?.arrival.key == "auth:b1", "the banner showing keeps its time")
        await runOut(b)
        b.update(entries: [Self.a1, Self.b1], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a1")
    }

    /// A request arriving while another's banner shows, whose notification shows a banner (its system banner), then replaced
    /// before the handoff: its in-app banner shows once the one showing goes.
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
        await runOut(b)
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

    /// Released with a sheet up: no banner while it is up, and the in-app banner when it closes.
    @Test func aReleaseUnderASheetShowsWhenTheSheetCloses() async {
        let sheet = Flag()
        let b = banner(sheet: sheet)
        guard await releasedAtTheHandoff(b) else { return }
        sheet.on = true
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current == nil)
        sheet.on = false
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a1")
    }

    /// Released with the member on the Approvals list (or a request, a flow or a call in front): no banner there, and the
    /// in-app banner on leaving it.
    @Test func aReleaseOnTheApprovalsListShowsOnLeavingIt() async {
        let b = banner()
        guard await releasedAtTheHandoff(b) else { return }
        b.update(entries: [Self.a1], mayShow: false, text: { $0.key })
        #expect(b.current == nil)
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a1")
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
        #expect(b.current == nil && b.dueKeys.isEmpty)
    }

    /// Released, with the app lock up at the next update: no banner under it, and the in-app banner once it is unlocked.
    @Test func aReleaseUnderTheAppLockShowsOnceUnlocked() async {
        let locked = Flag()
        let b = banner(locked: locked)
        guard await releasedAtTheHandoff(b) else { return }
        locked.on = true
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current == nil)
        locked.on = false
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a1")
    }

    /// A system banner delivered for the request: it is no longer due, and an abandoned presentation after it changes nothing.
    @Test func aDeliveredChoiceIsNotDue() async {
        let b = banner()
        b.arrived(kind: Self.signin, ref: "a1", itemID: "i1")
        b.update(entries: [Self.a1], mayShow: false, text: { $0.key })
        #expect(b.dueKeys == ["auth:a1"])
        #expect(await answerNow(b, Note(kind: Self.signin, ref: "a1", connectionID: "c1")) == .usual, "its system banner shows")
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current == nil && b.dueKeys.isEmpty)
        #expect(await abandon(b, "a1") == .remove)
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current == nil)
    }

    /// A notification of a due ask waiting in `willPresent` is in flight: the ask is not offered while it waits, and its
    /// system banner, once handed over, is delivered.
    @Test func aDueAskWithItsNotificationWaitingIsNotOffered() async {
        let b = banner()
        b.arrived(kind: Self.signin, ref: "b1", itemID: "i2")
        b.update(entries: [Self.b1], mayShow: true, text: { $0.key })
        alerting.withLock { _ = $0.insert("i1") }
        b.arrived(kind: Self.signin, ref: "a1", itemID: "i1")
        b.update(entries: [Self.b1, Self.a1], mayShow: true, text: { $0.key })
        #expect(await waitUntil { b.choices.choices["auth:a1"] == .system }, "the notifier's answer: a banner shows")
        #expect(await abandon(b, "a1") == .remove)
        let task = Task { await answer(b, Note(kind: Self.signin, ref: "a1", connectionID: "c1")) }
        guard started(await clock.waitForAsks(1, of: BannerChoices.wait), task, "the wait began") else { return }
        await runOut(b)
        b.update(entries: [Self.b1, Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current == nil, "in flight")
        clock.pass(BannerChoices.wait)
        #expect(await task.value == .usual)
        b.update(entries: [Self.b1, Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current == nil && b.dueKeys.isEmpty, "delivered")
    }

    /// Two released before one update, with no `exp`: both get their in-app banner, the older first (ties by arrival, IOS-PLAN
    /// 0.1.96 §4.12), the newer once that one goes.
    @Test func twoReleasedBeforeOneUpdateGetTheirBannersInTurn() async {
        let b = banner()
        b.arrived(kind: Self.signin, ref: "a1", itemID: "i1")
        b.arrived(kind: Self.signin, ref: "b1", itemID: "i2")
        b.update(entries: [Self.a1, Self.b1], mayShow: false, text: { $0.key })
        #expect(await abandon(b, "a1") == .remove)
        #expect(await abandon(b, "b1") == .remove)
        b.update(entries: [Self.a1, Self.b1], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a1")
        await runOut(b)
        b.update(entries: [Self.a1, Self.b1], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:b1")
    }

    /// The notifier's read for a request arriving under another's banner is held while the request's notification is
    /// abandoned (its wait's system choice released). The read is in flight: the request is not offered meanwhile, even with
    /// nothing showing. Its answer then (the notification shows a banner) is stale and makes no choice, and the in-app
    /// banner shows at the next update.
    @Test func aNotifierReadHeldThroughTheAbandonmentLeavesTheAskDue() async {
        let gate = TestGate()
        let b = heldBanner(gate)
        b.arrived(kind: Self.signin, ref: "b1", itemID: "i2")
        b.update(entries: [Self.b1], mayShow: true, text: { $0.key })
        b.arrived(kind: Self.signin, ref: "a1", itemID: "i1")
        let reads = BannerChoicesHandoffTests.Reads(2)
        let note = Note(kind: Self.signin, ref: "a1", connectionID: "c1")
        let task = Task { await b.choices.answer(note, blocked: { false }, active: { true }, posted: { reads.posted() }) }
        guard started(await clock.waitForAsks(1, of: BannerChoices.wait), task, "the wait began") else { return }
        b.update(entries: [Self.b1, Self.a1], mayShow: true, text: { $0.key })
        clock.pass(BannerChoices.wait)
        #expect(await task.value == .remove)
        await runOut(b)
        b.update(entries: [Self.b1, Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current == nil, "the read is in flight")
        let revision = b.revision
        gate.open()
        #expect(await waitUntil { b.revision > revision }, "the read ended")
        #expect(b.choices.choices["auth:a1"] == nil, "a stale answer makes no choice")
        b.update(entries: [Self.b1, Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a1")
    }

    /// A notifier read begun before a reset (the shell mounted again) does nothing when it answers.
    @Test func aNotifierReadFromBeforeAResetDoesNothing() async {
        let gate = TestGate()
        let b = heldBanner(gate)
        b.arrived(kind: Self.signin, ref: "b1", itemID: "i2")
        b.update(entries: [Self.b1], mayShow: true, text: { $0.key })
        b.arrived(kind: Self.signin, ref: "a1", itemID: "i1")
        b.update(entries: [Self.b1, Self.a1], mayShow: true, text: { $0.key })
        b.reset()
        let revision = b.revision
        gate.open()
        await settle()
        #expect(b.choices.choices["auth:a1"] == nil && b.current == nil && b.revision == revision)
    }
}
