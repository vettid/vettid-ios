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

    /// An item the extension notified is not posted again by an arrival, or an update; a replay of a waiting ask is posted all the same.
    @Test func anItemTheExtensionNotifiedIsNotPostedAgain() {
        let w = World()
        w.notified = ["a1"]
        let ask = FeedItem(
            itemID: "a1", seq: 1, kind: "approval.pending", at: "2026-10-09T12:00:00Z", status: "active", connectionID: "c1", ref: "r1"
        )
        w.arrive(ask)
        #expect(w.poster.shown["a1"] == nil && w.notifier.posting("a1") == nil)
        w.arrive(FeedItem(itemID: "m1", seq: 2, kind: "message.received", at: "2026-10-09T12:00:00Z", status: "active", connectionID: "c1"))
        #expect(w.poster.shown["m1"] != nil, "an item the ledger lacks posts as before")
        #expect(w.notifier.replayed(ask) != nil && w.poster.shown["a1"] != nil)
    }
}
