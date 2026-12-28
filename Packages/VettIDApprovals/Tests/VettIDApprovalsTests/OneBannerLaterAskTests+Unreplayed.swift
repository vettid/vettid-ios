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
    @Test func aFailedFeedReadWithAGoodListThenAGoodRetryGivesExactlyOneBanner() async throws {
        let b = banner()
        b.replayBarrier(true)
        b.waitingList(["auth:a1"])
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current == nil, "the barrier is up")
        b.replayBarrier(false)
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a1", "owed, with no replayed item")
        #expect(b.current?.arrival.itemID == "")
        try await timesOut(b)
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
    @Test func aFailedFeedReadThenARetryWithNotificationsOnGivesNoSecondBanner() async throws {
        let b = banner()
        b.replayBarrier(true)
        b.waitingList(["auth:a1"])
        b.replayBarrier(false)
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a1")
        try await timesOut(b)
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
    @Test func aBatchsLaterAskUnderTheCheckWithTheFirstOpenIsOwed() async throws {
        let b = banner()
        b.replayBarrier(true)
        b.waitingList(["auth:a1", "auth:a2"])
        b.waitingAsk(kind: Self.signin, ref: "a1", itemID: "batch-1")
        b.replayBarrier(false)
        b.update(entries: [Self.a1, Self.a2], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a1" && b.current?.arrival.itemID == "batch-1")
        #expect(b.dueKeys == ["auth:a2"])
        try await timesOut(b)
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
    @Test func anAskThatArrivedHereIsNotOwedByTheList() async throws {
        let b = banner()
        b.arrived(kind: Self.signin, ref: "b1", itemID: "ib")
        b.update(entries: [Self.b1], mayShow: false, text: { $0.key })
        #expect(await answerNow(b, Note(kind: Self.signin, ref: "b1", connectionID: "c2")) == .usual, "its system banner")
        b.replayBarrier(true)
        b.arrived(kind: Self.signin, ref: "a1", itemID: "i1")
        b.update(entries: [Self.a1, Self.b1], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a1", "live, during the window")
        try await timesOut(b)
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

    /// A hold and a new check keep the list until a known list reconciles it or that check's own list replaces it; a wipe
    /// forgets it.
    @Test func theListSurvivesANewCheckUntilReplacedAndAWipeForgetsIt() async {
        let b = banner()
        b.replayBarrier(true)
        b.waitingList(["auth:a1"])
        b.feedCleared()
        b.replayBarrier(true)
        b.replayBarrier(false)
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a1", "kept across the hold and the new check")

        let r = banner()
        r.replayBarrier(true)
        r.waitingList(["auth:a1"])
        r.replayBarrier(true)
        r.waitingList(["auth:a2"])
        r.replayBarrier(false)
        r.update(entries: [Self.a1, Self.a2], mayShow: true, text: { $0.key })
        #expect(r.current?.arrival.key == "auth:a2" && r.dueKeys.isEmpty, "the new check's list replaced it")

        let c = banner()
        c.replayBarrier(true)
        c.waitingList(["auth:a1"])
        c.forget()
        c.replayBarrier(false)
        c.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(c.current == nil && c.dueKeys.isEmpty, "a wipe")
    }

    /// An ask that arrived here and waits to be taken (held while the scene is inactive) is not taken by the list.
    @Test func anAskWaitingAsAnArrivalIsNotOwedByTheList() async {
        let b = banner()
        b.replayBarrier(true)
        b.arrived(kind: Self.signin, ref: "a1", itemID: "i1")
        b.update(entries: [Self.a1], mayShow: false, onlyInactive: true, active: false, text: { $0.key })
        b.waitingList(["auth:a1"])
        b.replayBarrier(false)
        b.update(entries: [Self.a1], mayShow: false, onlyInactive: true, active: false, text: { $0.key })
        #expect(b.dueKeys.isEmpty, "still waiting as an arrival")
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a1" && b.current?.arrival.itemID == "i1", "its own arrival")
    }

    /// Owed asks with the same expiry show oldest arrival first, whatever the list's order.
    @Test func owedAsksOnATieShowOldestArrivalFirst() async {
        let b = banner()
        b.replayBarrier(true)
        b.waitingList(["auth:a3", "auth:a1"])
        b.replayBarrier(false)
        b.update(entries: [Self.a3, Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a1")
        #expect(b.dueKeys == ["auth:a3"])
    }

    /// A queued owed ask with no item takes its item once the replay names it.
    @Test func aQueuedKeyOnlyAskTakesItsItemWhenNamed() async throws {
        let b = banner()
        b.replayBarrier(true)
        b.waitingList(["auth:a1", "auth:a2"])
        b.replayBarrier(false)
        b.update(entries: [Self.a1, Self.a2], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a1" && b.dueKeys == ["auth:a2"])
        b.waitingAsk(kind: Self.signin, ref: "a2", itemID: "i2")
        try await timesOut(b)
        b.update(entries: [Self.a1, Self.a2], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a2" && b.current?.arrival.itemID == "i2")
    }

    /// A replay's system banner counts only for the ask it names: a batch's later ask under the check gets its own in-app
    /// banner, an extra one rather than a lost one.
    @Test func aReplaysSystemBannerCountsOnlyForTheAskItNames() async {
        let gate = TestGate()
        let b = heldBanner(gate)
        defer { gate.open() }
        b.replayBarrier(true)
        b.waitingList(["auth:a1", "auth:a2"])
        b.waitingAsk(kind: Self.signin, ref: "a1", itemID: "batch-1")
        alerting.withLock { _ = $0.insert("batch-1") }
        b.replaying(kind: Self.signin, ref: "a1", itemID: "batch-1")
        b.update(entries: [Self.a1, Self.a2], mayShow: true, text: { $0.key })
        var replay = Note(kind: Self.signin, ref: "a1", connectionID: "c1")
        replay.replay = true
        #expect(await answerNow(b, replay) == .usual, "the replay's system banner, for a1")
        b.replayBarrier(false)
        b.update(entries: [Self.a1, Self.a2], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a2" && b.dueKeys.isEmpty, "a2's own banner")
    }

    /// A replay of a batch's item carries its count, matched to the later ask queued under a cover: the replay's system
    /// banner counts for the ask it names only, so the later ask still shows its owed banner when the cover lifts.
    @Test func aReplaysCountDoesNotCreditAQueuedLaterAsk() async {
        let b = banner()
        await firstAsk(b, inApp: false)
        b.itemsChanged(Self.batch(2))
        b.update(entries: [Self.a1, Self.a2], mayShow: false, text: { $0.key })
        #expect(b.dueKeys == ["auth:a2"], "queued under the cover")
        let replay = Note(kind: Self.signin, ref: "a1", connectionID: "c1", replay: true, itemID: "batch-1", laterAsk: 2)
        #expect(await answerNow(b, replay) == .usual, "the replay's system banner, for a1")
        b.update(entries: [Self.a1, Self.a2], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a2", "still owed")
    }

    /// A held item's count rises from one to two with the shell in front: the later ask is a fresh arrival, but its
    /// connection's replay is held, so it stays owed and shows once the replay is released.
    @Test func aFreshArrivalOfAHeldConnectionStaysOwedUntilReleased() async {
        let b = banner()
        b.itemsChanged(Self.batch(nil))
        b.heldReplays(HeldReplays(keys: ["auth:a1"], connections: ["c1"]))
        b.itemsChanged(Self.batch(2))
        b.update(entries: [Self.a1, Self.a2], mayShow: true, text: { $0.key })
        #expect(b.current == nil && b.dueKeys.contains("auth:a2"), "held: owed, not shown")
        b.heldReplays(HeldReplays())
        b.update(entries: [Self.a1, Self.a2], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a2", "released: its owed banner")
    }

    /// One held item with two open asks of its connection: both wait, its item may cover either. Released, the replay names
    /// its own ask; the other, dropped from the hold, is owed. A wipe forgets what is held.
    @Test func aHeldItemHoldsItsConnectionsAsksUntilReleased() async throws {
        let b = banner()
        b.replayBarrier(true)
        b.waitingList(["auth:a1", "auth:a2", "auth:b1"])
        b.heldReplays(HeldReplays(keys: ["auth:a1"], connections: ["c1"]))
        b.replayBarrier(false)
        b.update(entries: [Self.a1, Self.a2, Self.b1], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:b1" && b.dueKeys.isEmpty, "c1's asks wait; c2's does not")
        try await timesOut(b)
        b.heldReplays(HeldReplays())
        b.waitingAsk(kind: Self.signin, ref: "a1", itemID: "i1")
        b.update(entries: [Self.a1, Self.a2, Self.b1], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a1" && b.current?.arrival.itemID == "i1", "released and named")
        #expect(b.dueKeys == ["auth:a2"], "the sibling, owed")

        let c = banner()
        c.replayBarrier(true)
        c.waitingList(["auth:a1"])
        c.heldReplays(HeldReplays(keys: ["auth:a1"], connections: ["c1"]))
        c.forget()
        c.waitingList(["auth:a1"])
        c.replayBarrier(false)
        c.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(c.current?.arrival.key == "auth:a1", "a wipe forgot the hold")
    }

    /// Owed asks queued under a cover wait at display too when a second check's replay of their connection is held, until
    /// its delayed release.
    @Test func aQueueUnderCoverWaitsForASecondChecksHeldReplay() async {
        let b = banner()
        b.replayBarrier(true)
        b.waitingList(["auth:a2"])
        b.replayBarrier(false)
        b.update(entries: [Self.a2], mayShow: false, text: { $0.key })
        #expect(b.dueKeys == ["auth:a2"], "queued under the cover")
        b.replayBarrier(true)
        b.waitingList(["auth:a1", "auth:a2"])
        b.heldReplays(HeldReplays(keys: ["auth:a1"], connections: ["c1"]))
        b.replayBarrier(false)
        b.update(entries: [Self.a1, Self.a2], mayShow: true, text: { $0.key })
        #expect(b.current == nil && b.dueKeys == ["auth:a2"], "held at display")
        b.heldReplays(HeldReplays())
        b.update(entries: [Self.a1, Self.a2], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a2", "released")
    }

    /// Ties order by the vault's arrival time across the whole ledger, whatever update recorded each ask.
    @Test func aTieAcrossUpdatesShowsOldestArrivalFirst() async {
        let b = banner()
        b.replayBarrier(true)
        b.waitingList(["auth:a3"])
        b.replayBarrier(false)
        b.update(entries: [Self.a3], mayShow: false, text: { $0.key })
        #expect(b.dueKeys == ["auth:a3"])
        b.replayBarrier(true)
        b.waitingList(["auth:a1"])
        b.replayBarrier(false)
        b.update(entries: [Self.a1, Self.a3], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a1", "older, though recorded later")
    }

    /// View on an owed ask with no item opens it by its key alone.
    @Test func viewOnAnOwedAskWithNoItemOpensItByItsKey() async throws {
        let b = banner()
        b.replayBarrier(true)
        b.waitingList(["auth:a2"])
        b.replayBarrier(false)
        b.update(entries: [Self.a2], mayShow: true, text: { $0.key })
        try await arm(b, arms: 1)
        b.view()
        #expect(taps.keyOnly && taps.approvalKey == "auth:a2")
        #expect(b.current == nil)
    }
}
