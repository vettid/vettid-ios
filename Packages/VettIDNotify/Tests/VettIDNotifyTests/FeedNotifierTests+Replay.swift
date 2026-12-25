import Foundation
import Testing
import VettIDData
import VettIDVault
@testable import VettIDNotify

/// A passed check's replay and the posting an owed ask waits for (IOS-PLAN 0.1.96 §4.12).
extension FeedNotifierTests.World {
    /// The extension's ledger's answer (after a while when slow).
    func ledgerAnswer(_ id: String) async -> Bool {
        if delaysLedger || slowLedger.contains(id) { try? await Task.sleep(for: ledgerDelay) }
        return notified.contains(id)
    }
}

extension FeedNotifierTests {
    /// IOS-PLAN 0.1.96 §4.12: a replay returns the posting it made, and nil when it is skipped, the earlier posting staying
    /// the current one.
    @Test func aReplayReturnsOnlyThePostingItMade() {
        let w = World()
        let ask = FeedItem(
            itemID: "a1", seq: 1, kind: "approval.pending", at: "2026-10-09T12:00:00Z", status: "active", connectionID: "c1", ref: "r1"
        )
        w.arrive(ask)
        let old = w.notifier.posting("a1")
        #expect(old != nil)
        w.visible = .notifications
        #expect(w.notifier.replayed(ask) == nil, "skipped")
        #expect(w.notifier.posting("a1") == old, "the earlier posting stays")
        w.visible = nil
        let made = w.notifier.replayed(ask)
        #expect(made != nil && made != old && made == w.notifier.posting("a1"))
    }

    /// Lets the notifier's tasks run.
    private func settle(_ until: @MainActor () -> Bool = { false }) async {
        for _ in 0 ..< 200 where !until() { await Task.yield() }
    }

    /// An item the extension notified is not posted again by an arrival, however late the answer; a replay of a waiting ask is posted all the same.
    @Test func anItemTheExtensionNotifiedIsNotPostedAgain() async {
        let w = World()
        w.lookup = true
        w.notified = ["a1"]
        let ask = FeedItem(
            itemID: "a1", seq: 1, kind: "approval.pending", at: "2026-10-09T12:00:00Z", status: "active", connectionID: "c1", ref: "r1"
        )
        w.arrive(ask)
        w.arrive(FeedItem(itemID: "m1", seq: 2, kind: "message.received", at: "2026-10-09T12:00:00Z", status: "active", connectionID: "c1"))
        await settle { w.poster.shown["m1"] != nil }
        #expect(w.poster.shown["a1"] == nil && w.notifier.posting("a1") == nil)
        #expect(w.poster.shown["m1"] != nil, "an item the ledger lacks posts as before")
        #expect(w.notifier.replayed(ask) != nil && w.poster.shown["a1"] != nil)
    }

    /// An arrival waiting for the ledger is dropped when its item is read meanwhile or the feed is forgotten.
    @Test func anArrivalWaitingForTheLedgerIsDroppedWhenItsItemGoesOrTheFeedIsForgotten() async {
        let w = World()
        w.lookup = true
        w.arrive(FeedItem(itemID: "m1", seq: 2, kind: "message.received", at: "2026-10-09T12:00:00Z", status: "active", connectionID: "c1"))
        w.notifier.itemsChanged([])
        w.arrive(FeedItem(itemID: "m2", seq: 3, kind: "message.received", at: "2026-10-09T12:00:00Z", status: "active", connectionID: "c1"))
        w.notifier.cleared()
        await settle()
        #expect(w.poster.shown.isEmpty)
    }

    private func info(_ id: String?, kind: String? = nil, ref: String? = nil) -> [AnyHashable: Any] {
        var i: [AnyHashable: Any] = [PushPayload.extensionKey: true]
        if let id { i[PushPayload.itemKey] = id }
        if let kind { i[PushPayload.kindKey] = kind }
        if let ref { i[PushPayload.refKey] = ref }
        return i
    }

    /// With the app in front, the extension's notification is hidden only for an item this process posted or whose screen is in
    /// front; any other shows with the usual options, and a notice that names no item always does.
    @Test func anExtensionNotificationIsHiddenOnlyForAnItemTheAppPostedOrWhoseScreenIsInFront() {
        let w = World()
        let message = FeedItem(
            itemID: "m1", seq: 1, kind: "message.received", at: "2026-10-09T12:00:00Z", status: "active", connectionID: "c1", ref: "x"
        )
        #expect(!w.notifier.hides(info("m1")), "the app has not posted it")
        #expect(!w.notifier.hides(info(nil)), "a notice with no item")
        w.arrive(message)
        #expect(w.notifier.hides(info("m1")), "the app posted it")
        #expect(!w.notifier.hides(info("m2")))
        w.visible = .notifications
        #expect(w.notifier.hides(info("m2")), "the list is in front")
        let ask = FeedItem(
            itemID: "g1", seq: 2, kind: "grant.request", at: "2026-10-09T12:00:00Z", status: "active", connectionID: "c1", ref: "r1"
        )
        w.visible = .target(FeedKinds.target(ask))
        #expect(w.notifier.hides(info("g1", kind: "grant.request", ref: "r1")), "its own screen is in front")
        #expect(!w.notifier.hides(info("g2", kind: "grant.request", ref: "r2")), "another request's screen is not")
        // A message: the conversation in front hides the extension's notification for it, another conversation does not.
        let inFront = FeedItem(
            itemID: "m9", seq: 3, kind: "message.received", at: "2026-10-09T12:00:00Z", status: "active", connectionID: "c1", ref: "x1"
        )
        w.visible = .target(FeedKinds.target(inFront))
        func marks(_ id: String, _ connection: String) -> [AnyHashable: Any] {
            var i = info(id, kind: "message.received", ref: "x1")
            i[PushPayload.connectionKey] = connection
            return i
        }
        #expect(w.notifier.hides(marks("m9", "c1")), "the conversation in front")
        #expect(!w.notifier.hides(marks("m8", "c2")), "another conversation")
        // The kind and the connection are enough: a mark with no ref still finds the conversation.
        var noRef = marks("m9", "c1")
        noRef[PushPayload.refKey] = nil
        w.visible = .target(FeedKinds.target(FeedItem(
            itemID: "m9", seq: 3, kind: "message.received", at: "", status: "active", connectionID: "c1"
        )))
        #expect(w.notifier.hides(noRef), "no ref")
        w.visible = nil
        #expect(!w.notifier.hides(info("g1", kind: "grant.request", ref: "r1")))
    }

    private func item(_ id: String, kind: String = "message.received", ref: String? = nil, count: Int? = nil) -> FeedItem {
        var i = FeedItem(
            itemID: id, seq: 1, kind: kind, at: "2026-10-09T12:00:00Z", status: "active", connectionID: "c1", ref: ref
        )
        i.count = count
        return i
    }

    private func hidesAfterWait(_ w: World, _ id: String, wait: Duration = .seconds(5)) async -> Bool {
        await w.notifier.hides(itemID: id, kind: nil, ref: nil, connectionID: nil, wait: wait)
    }

    /// An arrival still waiting for the extension's ledger is waited for: when the ledger says the extension did not notify the item
    /// the app posts it, and the extension's notification of the same item does not show next to it.
    @Test func anExtensionNotificationIsHiddenWhenTheLedgerLetsTheAppPostTheItem() async {
        let w = World()
        w.lookup = true
        w.delaysLedger = true
        #expect(await hidesAfterWait(w, "m1") == false, "no arrival of it")
        w.arrive(item("m1"))
        #expect(!w.notifier.hides(info("m1")), "not decided yet")
        #expect(await hidesAfterWait(w, "m1"), "the app posted it")
        #expect(w.poster.shown["m1"] != nil)
        #expect(await hidesAfterWait(w, "m2") == false, "another item")
    }

    /// The ledger says the extension notified the item: the app posts nothing, so the extension's notification must show.
    @Test func anExtensionNotificationShowsWhenTheLedgerSaysItNotifiedTheItem() async {
        let w = World()
        w.lookup = true
        w.delaysLedger = true
        w.notified = ["m1"]
        w.arrive(item("m1"))
        #expect(await hidesAfterWait(w, "m1") == false, "the app posts nothing")
        #expect(w.poster.shown["m1"] == nil)
    }

    /// The wait is bounded: an answer that is not in in time leaves the extension's notification showing.
    @Test func theWaitForTheLedgerRunsOut() async {
        let w = World()
        w.lookup = true
        w.delaysLedger = true
        w.arrive(item("m1"))
        let started = ContinuousClock.now
        #expect(await hidesAfterWait(w, "m1", wait: .milliseconds(20)) == false, "undecided: it shows")
        #expect(ContinuousClock.now - started < .milliseconds(150), "returned before the ledger answered")
        await settle { w.poster.shown.count == 1 }
    }

    /// An arrival dropped meanwhile (the feed forgotten) ends the wait at once, and the extension's notification is hidden: nothing
    /// names the item after a lock.
    @Test func theWaitEndsWhenTheArrivalIsDropped() async {
        let w = World()
        w.lookup = true
        w.delaysLedger = true
        w.ledgerDelay = .seconds(30)
        w.arrive(item("m1"))
        let waiting = Task { await hidesAfterWait(w, "m1", wait: .seconds(30)) }
        for _ in 0..<200 where w.notifier.hiding.isEmpty { try? await Task.sleep(for: .milliseconds(10)) }
        let started = ContinuousClock.now
        w.notifier.cleared()
        #expect(await waiting.value == true)
        #expect(ContinuousClock.now - started < .seconds(5), "returned before the ledger answered")
    }

    /// An item read, archived or deleted removes the extension's notification of it (its identifier is not the app's), and its
    /// category's summary once no unread item of the category is left.
    @Test func anItemReadRemovesTheExtensionsNotificationAndItsSummaryWhenNoneOfTheCategoryIsLeft() {
        let w = World()
        let a = item("m1", ref: "x1"), b = item("m2", ref: "x2"), req = item("g1", kind: "grant.request", ref: "r1")
        w.notifier.itemsChanged([a, b, req])
        // One of two messages is read here: its own notification goes, the summary of the messages stays.
        var read = a
        read.status = "read"
        w.notifier.itemsChanged([read, b, req])
        #expect(w.poster.log == ["gone:vettid.item.m1"])
        // The same list again removes nothing more.
        w.notifier.itemsChanged([read, b, req])
        #expect(w.poster.log == ["gone:vettid.item.m1"])
        // The other is deleted on another device (gone from the list): the summary goes too, and the request's notification.
        w.notifier.itemsChanged([read, req])
        #expect(w.poster.log.dropFirst() == ["gone:vettid.item.m2", "gone:vettid.summary.messages"])
        // An item already read when this process first sees it was read elsewhere: the extension may have shown it.
        let later = World()
        var old = item("m9", ref: "x9")
        old.status = "read"
        later.notifier.itemsChanged([old])
        #expect(later.poster.log == ["gone:vettid.item.m9", "gone:vettid.summary.messages"])
    }

    /// While the ledger's answer is awaited the banner's ask is not answered "none shows": it waits, and gets what was decided.
    @Test func aBannersAskWaitsForTheLedgerAnswerOfItsItem() async {
        let w = World()
        w.lookup = true
        w.delaysLedger = true
        w.arrive(item("a1", kind: "approval.pending", ref: "r1"))
        async let posted = w.notifier.takeAlerted("a1")
        #expect(await posted, "the item posted after the answer: alerting")
        w.notified = ["a2"]
        w.arrive(item("a2", kind: "approval.pending", ref: "r2"))
        async let skipped = w.notifier.takeAlerted("a2")
        #expect(await skipped == false, "the extension notified it: the app shows none")
    }

    /// The newest arrival of an item is the one posted, in arrival order; a replay replaces the waiting arrival.
    @Test func anItemArrivingAgainWhileTheLedgerIsAwaitedKeepsItsNewestAndTheArrivalOrder() async {
        let w = World()
        w.lookup = true
        w.arrive(item("m1"))
        w.arrive(item("a1", kind: "grant.request", ref: "r1", count: nil))
        w.arrive(item("a1", kind: "grant.request", ref: "r1", count: 3))
        w.arrive(item("m1"))
        await settle { w.poster.shown.count == 2 }
        #expect(w.poster.log == ["post:a1", "post:m1"], "one post each, in the order of their latest arrival")
        #expect(w.poster.shown["a1"]?.request?.laterAsk == 3, "the newer count")
        let w2 = World()
        w2.lookup = true
        let ask = item("a1", kind: "approval.pending", ref: "r1")
        w2.arrive(ask)
        let made = w2.notifier.replayed(ask)
        await settle()
        #expect(made != nil && w2.poster.log == ["post:a1"], "the replay is the one posting")
    }
}
