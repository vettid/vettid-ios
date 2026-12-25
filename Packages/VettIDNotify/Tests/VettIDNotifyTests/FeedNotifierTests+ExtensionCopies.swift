import Foundation
import Testing
import VettIDData
import VettIDVault
@testable import VettIDNotify

/// The extension's notifications of an item read, archived or deleted while the app is in front (IOS-PLAN §4.12, PUSH-GATEWAY §11.2):
/// found by the extension's mark and the item's key, since the system assigns their identifiers.
extension FeedNotifierTests {
    private func unread(_ id: String, kind: String = "message.received", status: String = "active") -> FeedItem {
        FeedItem(itemID: id, seq: 1, kind: kind, at: "2026-10-09T12:00:00Z", status: status, connectionID: "c1", ref: "m1")
    }

    private func until(_ done: @MainActor () -> Bool) async {
        for _ in 0..<200 where !done() { try? await Task.sleep(for: .milliseconds(10)) }
    }

    /// Read or deleted on another device, for every kind: the extension's copy of that item goes, under whatever identifier; another
    /// item's copy and the app's own notification of another item stay.
    @Test(arguments: ["message.received", "approval.pending", "vote.result"], [true, false])
    func theExtensionsCopyOfAnItemReadOrDeletedGoes(_ kind: String, _ read: Bool) {
        let w = World()
        w.arrive(unread("f2"))
        w.poster.extensionCopies = ["f1": "sys-7c1d", "f2": "sys-02ab"]
        w.notifier.itemsChanged([unread("f1", kind: kind), unread("f2")])
        w.notifier.itemsChanged((read ? [unread("f1", kind: kind, status: "read")] : []) + [unread("f2")])
        #expect(w.poster.extensionCopies == ["f2": "sys-02ab"], "only the item that left loses its copy")
        #expect(w.poster.log.contains("remove:sys-7c1d"))
        #expect(w.poster.shown["f2"] != nil, "the app's own notification of an unread item stays")
    }

    /// An item already read when first listed (read elsewhere before this process saw it), and one the app posted: both copies go.
    @Test func theCopyOfAnItemFirstListedAsReadAndOfAPostedOneGo() {
        let w = World()
        w.arrive(unread("f1"))
        w.poster.extensionCopies = ["f1": "sys-1", "f3": "sys-3", "f4": "sys-4"]
        w.notifier.itemsChanged([unread("f3", status: "read"), unread("f4")])
        #expect(w.poster.extensionCopies == ["f4": "sys-4"])
        #expect(w.poster.shown["f1"] == nil)
    }

    /// The extension's notification arrives while the app's ledger answer is awaited, and the item is read on another device (or the
    /// vault locks) meanwhile: hidden, since the removal of its copies has already passed it by. Left alone, it shows (the extension
    /// notified it, so the app posts none).
    @Test(arguments: [0, 1, 2]) func anItemReadOrLockedDuringTheHideWaitIsHidden(_ what: Int) async {
        let w = World()
        w.lookup = true
        w.delaysLedger = true
        w.notified = ["f1"]
        w.arrive(unread("f1"))
        let hide = Task { await w.notifier.hides(itemID: "f1", kind: "message.received", ref: "m1", connectionID: "c1", wait: .seconds(5)) }
        try? await Task.sleep(for: .milliseconds(50))
        switch what {
        case 0: w.notifier.itemsChanged([unread("f1", status: "read")])
        case 1: w.notifier.cleared()
        default: break
        }
        let started = ContinuousClock.now
        let hidden = await hide.value
        #expect(hidden == (what != 2))
        #expect(ContinuousClock.now - started < .seconds(1), "answered without waiting for the bound")
    }

    /// A `vote.result` read while its votes list is still being read: the hide answers at once, without waiting for the read or the bound.
    @Test func aVoteResultReadDuringItsListReadIsHiddenAtOnce() async {
        let w = World()
        w.votesGated = true
        w.voteWait = .seconds(30)
        w.arrive(unread("v1", kind: "vote.result"))
        await until { w.votesRelease != nil }
        let hide = Task { await w.notifier.hides(itemID: "v1", kind: "vote.result", ref: "m1", connectionID: "c1", wait: .seconds(5)) }
        try? await Task.sleep(for: .milliseconds(50))
        let started = ContinuousClock.now
        w.notifier.itemsChanged([unread("v1", kind: "vote.result", status: "read")])
        #expect(await hide.value)
        #expect(ContinuousClock.now - started < .seconds(1), "answered before the read ended")
        w.releaseVotes()
    }

    /// A removal during one hide's wait does not hide a later notification of the item, once it arrives again.
    @Test func aRemovalDuringAnEarlierWaitDoesNotHideALaterOne() async {
        let w = World()
        w.lookup = true
        w.delaysLedger = true
        w.notified = ["f1"]
        w.arrive(unread("f1"))
        let first = Task { await w.notifier.hides(itemID: "f1", kind: "message.received", ref: "m1", connectionID: "c1", wait: .seconds(5)) }
        try? await Task.sleep(for: .milliseconds(50))
        w.notifier.itemsChanged([])
        w.arrive(unread("f1"))
        w.notifier.itemsChanged([unread("f1")])
        let later = Task { await w.notifier.hides(itemID: "f1", kind: "message.received", ref: "m1", connectionID: "c1", wait: .seconds(5)) }
        #expect(await first.value)
        #expect(await later.value == false, "unread, notified by the extension only: it shows")
    }

    /// Two arrivals of a `vote.result` before the first add is answered, both adds rejected: nothing of the app shows, so the item is
    /// not counted as posted and the extension's notification is not hidden.
    @Test(arguments: [false, true]) func twoRejectedPassiveAddsLeaveTheItemUnposted(_ newerFirst: Bool) async {
        let w = World()
        w.poster.held = true
        w.arrive(unread("v1", kind: "vote.result"))
        await until { w.poster.answers.count == 1 }
        w.arrive(unread("v1", kind: "vote.result"))
        await until { w.poster.answers.count == 2 }
        if newerFirst {
            w.poster.answers[1](false)
            w.poster.answers[0](false)
        } else {
            w.poster.answers[0](false)
            w.poster.answers[1](false)
        }
        #expect(!w.notifier.isPosted("v1"))
        #expect(await w.notifier.hides(itemID: "v1", kind: "vote.result", ref: "m1", connectionID: "c1", wait: .milliseconds(50)) == false)
    }

    /// The first add stood, the update in place behind it was rejected: the first notification shows, so the item stays posted, in
    /// either order of the answers.
    @Test(arguments: [false, true]) func aRejectedUpdateOfAnAddThatStoodKeepsTheItemPosted(_ newerFirst: Bool) async {
        let w = World()
        w.poster.held = true
        w.arrive(unread("v1", kind: "vote.result"))
        await until { w.poster.answers.count == 1 }
        w.arrive(unread("v1", kind: "vote.result"))
        await until { w.poster.answers.count == 2 }
        if newerFirst {
            w.poster.answers[1](false)
            w.poster.answers[0](true)
        } else {
            w.poster.answers[0](true)
            w.poster.answers[1](false)
        }
        #expect(w.notifier.isPosted("v1"))
    }
}
