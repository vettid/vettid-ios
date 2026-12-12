import Foundation
import Testing
@testable import VettIDApprovals
@testable import VettIDData

/// Asks `pending.list` listed after a passed check that the feed's replay does not name (IOS-PLAN 0.1.96 §4.12): the
/// feed's full read failed, or a batch's later ask, whose item names the first. Each is owed its in-app banner by its own
/// key (``ArrivalBanner/waitingList(_:)``), with no item: View opens it by its key.
extension OneBannerLaterAskTests {
    /// The feed's full read after the pass failed: nothing is replayed, and the listed ask's owed banner shows once the
    /// barrier is down. A good retry then replays it (notifications off: named, its posting showing none): no second banner.
    @Test func aFailedFeedReadWithAGoodListThenAGoodRetryGivesExactlyOneBanner() async {
        let b = banner()
        b.replayBarrier(true)
        b.waitingList(["auth:a1"])
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current == nil, "the barrier is up")
        b.replayBarrier(false)
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a1", "owed, with no replayed item")
        #expect(b.current?.arrival.itemID == "")
        await timesOut(b)
        b.waitingList(["auth:a1"])
        b.waitingAsk(kind: Self.signin, ref: "a1", itemID: "i1")
        let revision = b.revision
        b.replaying(kind: Self.signin, ref: "a1", itemID: "i1")
        #expect(await waitUntil { b.revision > revision }, "its posting shows none")
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current == nil && b.dueKeys.isEmpty, "shown in this check")
    }

    /// The pending.list read failed first (the barrier down), then a retried read lists the ask: it is owed at once, and the
    /// replay's posting that follows (notifications on) is answered by its in-app banner.
    @Test func aListAfterTheBarrierCameDownIsOwedAndAnswersTheReplay() async {
        let b = banner()
        b.replayBarrier(true)
        b.replayBarrier(false)
        b.update(entries: [], mayShow: true, loaded: false, text: { $0.key })
        b.waitingList(["auth:a1"])
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a1")
        b.waitingAsk(kind: Self.signin, ref: "a1", itemID: "i1")
        alerting.withLock { _ = $0.insert("i1") }
        b.replaying(kind: Self.signin, ref: "a1", itemID: "i1")
        var replay = Note(kind: Self.signin, ref: "a1", connectionID: "c1")
        replay.replay = true
        #expect(await answerNow(b, replay) != .usual, "no system banner over its in-app one")
    }

    /// Notifications on: the owed banner showed after the failed read, and the retry's replay then gets no system banner.
    @Test func aFailedFeedReadThenARetryWithNotificationsOnGivesNoSecondBanner() async {
        let b = banner()
        b.replayBarrier(true)
        b.waitingList(["auth:a1"])
        b.replayBarrier(false)
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a1")
        await timesOut(b)
        b.waitingAsk(kind: Self.signin, ref: "a1", itemID: "i1")
        alerting.withLock { _ = $0.insert("i1") }
        b.replaying(kind: Self.signin, ref: "a1", itemID: "i1")
        var replay = Note(kind: Self.signin, ref: "a1", connectionID: "c1")
        replay.replay = true
        #expect(await answerNow(b, replay) != .usual, "its in-app banner answered the replay")
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current == nil && b.dueKeys.isEmpty)
    }

    /// A batch's later ask a2 under the check, the first ask a1 still open: the replay names a1 by the batch's item, and a2,
    /// named by nothing, is owed too. Each gets its own banner, a2's with no item.
    @Test func aBatchsLaterAskUnderTheCheckWithTheFirstOpenIsOwed() async {
        let b = banner()
        b.replayBarrier(true)
        b.waitingList(["auth:a1", "auth:a2"])
        b.waitingAsk(kind: Self.signin, ref: "a1", itemID: "batch-1")
        b.replayBarrier(false)
        b.update(entries: [Self.a1, Self.a2], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a1" && b.current?.arrival.itemID == "batch-1")
        #expect(b.dueKeys == ["auth:a2"])
        await timesOut(b)
        b.update(entries: [Self.a1, Self.a2], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a2" && b.current?.arrival.itemID == "")
    }

    /// The batch's first ask ended before the replay: the replay drops the item, and the later ask is owed by the list.
    @Test func aBatchsLaterAskUnderTheCheckWithTheFirstEndedIsOwed() async {
        let b = banner()
        b.replayBarrier(true)
        b.waitingList(["auth:a2"])
        b.replayBarrier(false)
        b.update(entries: [Self.a2], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a2" && b.current?.arrival.itemID == "")
    }

    /// An ask that arrived live during the window, or before the check, was decided at its arrival: the list does not owe it.
    @Test func anAskThatArrivedHereIsNotOwedByTheList() async {
        let b = banner()
        b.arrived(kind: Self.signin, ref: "b1", itemID: "ib")
        b.update(entries: [Self.b1], mayShow: false, text: { $0.key })
        #expect(await answerNow(b, Note(kind: Self.signin, ref: "b1", connectionID: "c2")) == .usual, "its system banner")
        b.replayBarrier(true)
        b.arrived(kind: Self.signin, ref: "a1", itemID: "i1")
        b.update(entries: [Self.a1, Self.b1], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a1", "live, during the window")
        await timesOut(b)
        b.waitingList(["auth:a1", "auth:b1"])
        b.replayBarrier(false)
        b.update(entries: [Self.a1, Self.b1], mayShow: true, text: { $0.key })
        #expect(b.current == nil && b.dueKeys.isEmpty)
    }

    /// The list is reconciled only once it is known with the barrier down; a known list then ends the reconcile.
    @Test func theListIsReconciledOnceKnownWithTheBarrierDown() async {
        let b = banner()
        b.replayBarrier(true)
        b.waitingList(["auth:a1"])
        b.replayBarrier(false)
        b.update(entries: [], mayShow: true, loaded: false, text: { $0.key })
        #expect(b.current == nil && b.dueKeys.isEmpty, "not known yet")
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a1")

        let c = banner()
        c.replayBarrier(true)
        c.waitingList(["auth:a1"])
        c.replayBarrier(false)
        c.update(entries: [], mayShow: true, text: { $0.key })
        c.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(c.current == nil && c.dueKeys.isEmpty, "not listed once the barrier was down: ended")
    }

    /// A new check starts a new list; a wipe forgets it.
    @Test func aNewCheckOrAWipeForgetsTheList() async {
        let b = banner()
        b.replayBarrier(true)
        b.waitingList(["auth:a1"])
        b.replayBarrier(true)
        b.replayBarrier(false)
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current == nil && b.dueKeys.isEmpty, "a new check")

        let c = banner()
        c.replayBarrier(true)
        c.waitingList(["auth:a1"])
        c.forget()
        c.replayBarrier(false)
        c.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(c.current == nil && c.dueKeys.isEmpty, "a wipe")
    }

    /// View on an owed ask with no item opens it by its key alone.
    @Test func viewOnAnOwedAskWithNoItemOpensItByItsKey() async {
        let b = banner()
        b.replayBarrier(true)
        b.waitingList(["auth:a2"])
        b.replayBarrier(false)
        b.update(entries: [Self.a2], mayShow: true, text: { $0.key })
        await arm(b, arms: 1)
        b.view()
        #expect(taps.keyOnly && taps.approvalKey == "auth:a2")
        #expect(b.current == nil)
    }
}
