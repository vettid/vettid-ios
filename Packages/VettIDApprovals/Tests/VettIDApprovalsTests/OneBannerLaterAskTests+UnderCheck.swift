import Foundation
import Testing
@testable import VettIDApprovals
@testable import VettIDData

/// An ask that came while the daily check held the feed back (IOS-PLAN 0.1.96 §4.12): it never arrived here, and a passed
/// check's replay names it (``ArrivalBanner/waitingAsk(kind:ref:itemID:)``). "An ask the replay delivers a banner for is no
/// longer owed; one it does not (notifications off, the read failed, for example) gets its owed in-app banner."
extension OneBannerLaterAskTests {
    /// Notifications off: the replay posts nothing for it, and its owed in-app banner shows once the barrier is down.
    @Test func anAskUnderTheCheckWithNotificationsOffGetsItsOwedBanner() async {
        let b = banner()
        b.replayBarrier(true)
        b.waitingAsk(kind: Self.signin, ref: "a1", itemID: "i1")
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current == nil, "the barrier is up")
        b.replayBarrier(false)
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a1", "owed: no banner of either kind was delivered")
        #expect(b.current?.arrival.itemID == "i1")
    }

    /// Notifications on: the replay's system banner is the one banner, and no in-app banner follows.
    @Test func anAskUnderTheCheckWithNotificationsOnGetsOnlyTheReplaysBanner() async {
        let gate = TestGate()
        let b = heldBanner(gate)
        defer { gate.open() }
        b.replayBarrier(true)
        b.waitingAsk(kind: Self.signin, ref: "a1", itemID: "i1")
        alerting.withLock { _ = $0.insert("i1") }
        b.replaying(kind: Self.signin, ref: "a1", itemID: "i1")
        b.replayBarrier(false)
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current == nil, "its posting is waited for")
        var replay = Note(kind: Self.signin, ref: "a1", connectionID: "c1")
        replay.replay = true
        #expect(await answerNow(b, replay) == .usual, "the replay's system banner")
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current == nil && b.dueKeys.isEmpty, "delivered: no second banner")
    }

    /// The list read after the pass does not have the ask yet: it stays named until the barrier is down, then a known list
    /// without it (answered elsewhere, expired) ends it.
    @Test func anAskUnderTheCheckWaitsForTheListAndGoesWhenNotListed() async {
        let b = banner()
        b.replayBarrier(true)
        b.waitingAsk(kind: Self.signin, ref: "a1", itemID: "i1")
        b.update(entries: [], mayShow: true, text: { $0.key })
        b.replayBarrier(false)
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a1", "listed after the first read")
        b.dismiss()

        let c = banner()
        c.replayBarrier(true)
        c.waitingAsk(kind: Self.signin, ref: "a1", itemID: "i1")
        c.replayBarrier(false)
        c.update(entries: [], mayShow: true, text: { $0.key })
        c.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(c.current == nil && c.dueKeys.isEmpty, "not listed once the barrier was down: gone")
    }

    /// Its own request screen opened in front before the barrier came down: delivered, so no banner.
    @Test func anAskUnderTheCheckWhoseScreenWasOpenedIsNotOwed() async {
        let b = banner()
        b.replayBarrier(true)
        b.waitingAsk(kind: Self.signin, ref: "a1", itemID: "i1")
        b.update(entries: [Self.a1], mayShow: false, text: { $0.key })
        var gates = ArrivalGates()
        gates.active = true
        gates.inFront = true
        b.opened("auth:a1", gates: gates)
        b.replayBarrier(false)
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current == nil && b.dueKeys.isEmpty)
    }

    /// Its in-app banner shown in this check (notifications off), then a retried read replays it again: no second banner.
    @Test func anAskUnderTheCheckShownOnceIsNotOwedAgainInTheSameCheck() async throws {
        let b = banner()
        b.replayBarrier(true)
        b.waitingAsk(kind: Self.signin, ref: "a1", itemID: "i1")
        b.replayBarrier(false)
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a1")
        try await timesOut(b)
        b.waitingAsk(kind: Self.signin, ref: "a1", itemID: "i1")
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current == nil && b.dueKeys.isEmpty, "shown in this check")
    }

    /// An ask that arrived before the check fell due and got its in-app banner then is not owed again by the replay.
    @Test func anAskWhoseBannerShowedBeforeTheCheckIsNotOwedByTheReplay() async throws {
        let b = banner()
        b.arrived(kind: Self.signin, ref: "a1", itemID: "i1")
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a1")
        try await timesOut(b)
        b.replayBarrier(true)
        b.waitingAsk(kind: Self.signin, ref: "a1", itemID: "i1")
        b.replayBarrier(false)
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current == nil && b.dueKeys.isEmpty, "its banner was decided at its arrival")
    }

    /// Delivered for good (IOS-PLAN 0.1.96 §4.12): once its in-app banner showed, the feed sending its item again (a batch's
    /// later ask growing it, say) brings no second banner, nor does a later check's replay.
    @Test func anAskUnderTheCheckShownOnceIsNotOwedAgainLater() async throws {
        let b = banner()
        b.replayBarrier(true)
        b.waitingAsk(kind: Self.signin, ref: "a1", itemID: "i1")
        b.replayBarrier(false)
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a1")
        try await timesOut(b)
        b.arrived(kind: Self.signin, ref: "a1", itemID: "i1")
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current == nil && b.dueKeys.isEmpty, "the feed's item again")
        b.replayBarrier(true)
        b.waitingAsk(kind: Self.signin, ref: "a1", itemID: "i1")
        b.replayBarrier(false)
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current == nil && b.dueKeys.isEmpty, "a later check")
    }

    /// The app lock or the background (a reset) between the replay and the list keeps what the replay named.
    @Test func aResetKeepsTheAsksTheReplayNamed() async {
        let b = banner()
        b.replayBarrier(true)
        b.waitingAsk(kind: Self.signin, ref: "a1", itemID: "i1")
        b.reset()
        b.replayBarrier(false)
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a1")
    }

    /// Notifications allowed with the banner style None: the replay posts it, the notifier's read says no banner shows, and
    /// the owed in-app banner shows.
    @Test func anAskUnderTheCheckWithBannerStyleNoneGetsItsOwedBanner() async {
        let b = banner()
        b.replayBarrier(true)
        b.waitingAsk(kind: Self.signin, ref: "a1", itemID: "i1")
        let revision = b.revision
        b.replaying(kind: Self.signin, ref: "a1", itemID: "i1")
        b.replayBarrier(false)
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(await waitUntil { b.revision > revision + 1 }, "the read ended")
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a1")
    }

    /// The banner showing runs its time out, with nothing else due.
    func timesOut(_ b: ArrivalBanner) async throws {
        try await clock.waitForAsks(1, of: ArrivalBanner.shortDuration)
        clock.pass(ArrivalBanner.shortDuration)
        #expect(await waitUntil { b.current == nil })
    }

    /// A wipe forgets what the replay named.
    @Test func aWipeForgetsTheAsksTheReplayNamed() async {
        let b = banner()
        b.replayBarrier(true)
        b.waitingAsk(kind: Self.signin, ref: "a1", itemID: "i1")
        b.forget()
        b.replayBarrier(false)
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current == nil && b.dueKeys.isEmpty)
    }
}
