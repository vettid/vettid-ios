import Foundation
import Testing
import VettIDData
import VettIDVault
@testable import VettIDNotify

/// A batch's later ask (VAULT-MESSAGING §10.4.1) in its notification (IOS-PLAN 0.1.95 §4.12).
@MainActor
@Suite struct FeedNotifierLaterAskTests {
    typealias World = FeedNotifierTests.World

    private func item(_ id: String, kind: String, count: Int? = nil, ref: String) -> FeedItem {
        var i = FeedItem(itemID: id, seq: 1, kind: kind, at: "2026-10-09T12:00:00Z", status: "active", connectionID: "c1", ref: ref)
        i.count = count
        return i
    }

    /// IOS-PLAN 0.1.95 §4.12: a batch's later ask is judged by its own ask, so its notification carries the count its change
    /// brought; a first ask's carries none. Updated in place while the first ask's is posted; new once that went (the app
    /// went to the background before phase P).
    @Test func aBatchsLaterAsksNotificationCarriesItsCount() {
        let ask = "connection.authenticate.requested"
        let w = World()
        w.arrive(item("b1", kind: ask, ref: "a1"))
        #expect(w.poster.shown["b1"]?.request?.laterAsk == nil)
        w.arrive(item("b1", kind: ask, count: 2, ref: "a1"))
        #expect(w.poster.shown["b1"]?.update == true && w.poster.shown["b1"]?.request?.laterAsk == 2)
        w.notifier.backgrounded()
        w.arrive(item("b1", kind: ask, count: 3, ref: "a1"))
        #expect(w.poster.shown["b1"]?.update == false && w.poster.shown["b1"]?.request?.laterAsk == 3)
        w.arrive(item("g1", kind: "grant.request", count: 2, ref: "g1"))
        #expect(w.poster.shown["g1"]?.request?.laterAsk == 2, "any kind of batch")
        w.arrive(item("d1", kind: "approval.pending", count: 2, ref: "d1"))
        #expect(w.poster.shown["d1"]?.request?.laterAsk == nil, "not a batch's kind")
    }

    /// A later ask's update in place shows no banner: the first ask's alerting add, still under way, no longer tells the
    /// in-app banner that the item's notification shows one (IOS-PLAN 0.1.95 §4.12: the later ask's banner then replaces the
    /// one showing).
    @Test func anUpdateInPlaceIsNotAlertingThoughAnEarlierAddIsUnderWay() async {
        let ask = "connection.authenticate.requested"
        let w = World()
        w.poster.held = true
        w.arrive(item("b1", kind: ask, ref: "a1"))
        w.arrive(item("b1", kind: ask, count: 2, ref: "a1"))
        #expect(w.poster.shown["b1"]?.update == true)
        async let answer = w.notifier.takeAlerted("b1")
        for _ in 0..<20 { await Task.yield() }
        w.poster.answers[0](true)
        #expect(await answer == false)
    }

    /// Whether a request's notification is still posted, read as its wait ends (IOS-PLAN 0.1.95 §4.12): not once its item was
    /// read, the feed cleared, or the app removed it.
    @Test func aNotificationIsPostedUntilItsItemIsReadOrItIsRemoved() {
        let ask = "connection.authenticate.requested"
        let w = World()
        #expect(!w.notifier.isPosted("b1"))
        let unread = item("b1", kind: ask, ref: "a1")
        w.arrive(unread)
        #expect(w.notifier.isPosted("b1"))
        var read = unread
        read.status = "read"
        w.notifier.itemsChanged([read])
        #expect(!w.notifier.isPosted("b1"), "read")
        w.arrive(unread)
        w.notifier.remove("b1")
        #expect(!w.notifier.isPosted("b1"), "removed")
        w.arrive(unread)
        w.notifier.cleared()
        #expect(!w.notifier.isPosted("b1"), "cleared")
    }

    /// A notification replaced in place while an answer for the one it replaced is outstanding: that answer's removal leaves
    /// the new one posted; one for the current posting removes it.
    @Test func aRemovalForAReplacedPostingLeavesTheNewOne() {
        let ask = "connection.authenticate.requested"
        let w = World()
        w.arrive(item("b1", kind: ask, ref: "a1"))
        let old = w.notifier.posting("b1")
        #expect(w.poster.shown["b1"]?.posting == old, "the posting goes with the notification")
        w.arrive(item("b1", kind: ask, count: 2, ref: "a1"))
        let new = w.notifier.posting("b1")
        #expect(old != nil && new != nil && old != new)
        #expect(w.poster.shown["b1"]?.posting == new)
        w.notifier.remove("b1", posting: old ?? 0)
        #expect(w.notifier.isPosted("b1") && w.poster.shown["b1"] != nil, "the new posting stays")
        w.notifier.remove("b1", posting: new ?? 0)
        #expect(!w.notifier.isPosted("b1"))
    }

    /// Each posting keeps the instant this notifier made it (IOS-PLAN 0.1.96 §4.12: an owed request's 3 s run from it, not
    /// from the delivery date): known for the current posting only.
    @Test func eachPostingKeepsItsOwnInstant() {
        let ask = "connection.authenticate.requested"
        let w = World()
        let before = Date()
        w.arrive(item("b1", kind: ask, ref: "a1"))
        let old = w.notifier.posting("b1") ?? 0
        let at = w.notifier.postedAt("b1", posting: old)
        #expect(at.map { $0 >= before && $0 <= Date() } == true)
        w.arrive(item("b1", kind: ask, count: 2, ref: "a1"))
        let new = w.notifier.posting("b1") ?? 0
        #expect(w.notifier.postedAt("b1", posting: old) == nil, "a replaced posting")
        #expect(w.notifier.postedAt("b1", posting: new) != nil)
        w.notifier.remove("b1")
        #expect(w.notifier.postedAt("b1", posting: new) == nil, "removed")
    }
}

#if os(iOS)
/// A notification's posting goes in its `userInfo` and is read back from it.
@Suite struct NotificationPostingInfoTests {
    @Test func thePostingTravelsInUserInfo() {
        var n = LocalNotification(id: "f1", category: .requests, title: "t", publicTitle: "p", itemID: "f1")
        #expect(SystemNotificationPoster.posting(SystemNotificationPoster.userInfo(n)) == nil)
        n.posting = 7
        #expect(SystemNotificationPoster.posting(SystemNotificationPoster.userInfo(n)) == 7)
    }
}
#endif
