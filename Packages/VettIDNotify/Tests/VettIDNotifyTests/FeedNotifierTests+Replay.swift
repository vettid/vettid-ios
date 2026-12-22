import Foundation
import Testing
import VettIDData
import VettIDVault
@testable import VettIDNotify

/// A passed check's replay and the posting an owed ask waits for (IOS-PLAN 0.1.96 §4.12).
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
    private func settle(_ until: () -> Bool = { false }) async {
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
        #expect(!w.notifier.hides(info("g1")), "no kind to judge the screen by")
        w.visible = nil
        #expect(!w.notifier.hides(info("g1", kind: "grant.request", ref: "r1")))
    }
}
