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
        if what != 2 { w.ledgerDelay = .seconds(30) }
        w.notifier.itemsChanged([unread("f1")])
        w.arrive(unread("f1"))
        let hide = Task { await hideF1(w, wait: what == 2 ? .seconds(5) : .seconds(30)) }
        await until { !w.notifier.hiding.isEmpty }
        switch what {
        case 0: w.notifier.itemsChanged([unread("f1", status: "read")])
        case 1: w.notifier.cleared()
        default: break
        }
        let started = ContinuousClock.now
        let hidden = await hide.value
        #expect(hidden == (what != 2))
        #expect(what == 2 || ContinuousClock.now - started < .seconds(5), "answered without waiting for the ledger or the bound")
    }

    /// A `vote.result` read while its votes list is still being read: the hide answers at once, without waiting for the read or the bound.
    @Test func aVoteResultReadDuringItsListReadIsHiddenAtOnce() async {
        let w = World()
        w.votesGated = true
        w.voteWait = .seconds(30)
        w.arrive(unread("v1", kind: "vote.result"))
        await until { w.votesRelease != nil }
        let hide = Task { await w.notifier.hides(itemID: "v1", kind: "vote.result", ref: "m1", connectionID: "c1", wait: .seconds(30)) }
        await until { !w.notifier.hiding.isEmpty }
        let started = ContinuousClock.now
        w.notifier.itemsChanged([unread("v1", kind: "vote.result", status: "read")])
        #expect(await hide.value)
        #expect(ContinuousClock.now - started < .seconds(5), "answered before the read ended")
        w.releaseVotes()
    }

    /// A lock while a `vote.result`'s votes list is still being read: the hide answers at once, hidden.
    @Test func aLockDuringAVoteResultsListReadHidesAtOnce() async {
        let w = World()
        w.votesGated = true
        w.voteWait = .seconds(30)
        w.arrive(unread("v1", kind: "vote.result"))
        await until { w.votesRelease != nil }
        let hide = Task { await w.notifier.hides(itemID: "v1", kind: "vote.result", ref: "m1", connectionID: "c1", wait: .seconds(30)) }
        await until { !w.notifier.hiding.isEmpty }
        let started = ContinuousClock.now
        w.notifier.cleared()
        #expect(await hide.value)
        #expect(ContinuousClock.now - started < .seconds(5), "answered before the read ended")
        w.releaseVotes()
    }

    /// The app leaves the front while a `vote.result`'s votes list is still being read: nothing is posted after the read, so the hide
    /// answers at once, with the usual options.
    @Test func aVoteResultsHideAnswersAtOnceWhenTheAppLeavesTheFront() async {
        let w = World()
        w.votesGated = true
        w.voteWait = .seconds(30)
        w.arrive(unread("v1", kind: "vote.result"))
        await until { w.votesRelease != nil }
        let hide = Task { await w.notifier.hides(itemID: "v1", kind: "vote.result", ref: "m1", connectionID: "c1", wait: .seconds(30)) }
        await until { !w.notifier.hiding.isEmpty }
        let started = ContinuousClock.now
        w.active = false
        w.notifier.backgrounded()
        #expect(await hide.value == false)
        #expect(ContinuousClock.now - started < .seconds(5), "answered before the read ended")
        w.releaseVotes()
    }

    /// The app only inactive for a moment (Control Center) during the read: the hide still waits for it, since the app posts after it
    /// once active again; the extension's notification is hidden, so one banner shows.
    @Test func aVoteResultsHideStillWaitsWhileTheAppIsOnlyInactive() async {
        let w = World()
        w.votesSlow = .milliseconds(300)
        w.arrive(unread("v1", kind: "vote.result"))
        w.active = false
        let hide = Task { await w.notifier.hides(itemID: "v1", kind: "vote.result", ref: "m1", connectionID: "c1", wait: .seconds(5)) }
        await until { !w.notifier.hiding.isEmpty }
        w.active = true
        #expect(await hide.value, "the app posted it after the read")
        #expect(w.poster.shown["v1"] != nil)
    }

    /// The app leaves the front and the vault locks within one hide wait, before the hide resumes: hidden, as for the lock alone
    /// (the background alone gives the usual options).
    @Test func theBackgroundThenALockWithinOneWaitHides() async {
        let w = World()
        w.lookup = true
        w.delaysLedger = true
        w.ledgerDelay = .seconds(30)
        w.notified = ["f1"]
        w.notifier.itemsChanged([unread("f1")])
        w.arrive(unread("f1"))
        let hide = Task { await hideF1(w, wait: .seconds(30)) }
        await until { !w.notifier.hiding.isEmpty }
        let started = ContinuousClock.now
        w.active = false
        w.notifier.backgrounded()
        w.notifier.cleared()
        #expect(await hide.value)
        #expect(ContinuousClock.now - started < .seconds(5))
    }

    private func hideF1(_ w: World, wait: Duration = .seconds(5)) async -> Bool {
        await w.notifier.hides(itemID: "f1", kind: "message.received", ref: "m1", connectionID: "c1", wait: wait)
    }

    /// A lock during one hide's wait does not hide a later notification of the item, after the unlock: and the items listed before
    /// the lock (the feed publishes an empty list first) are not taken as deleted.
    @Test func aLockDuringAnEarlierWaitDoesNotHideALaterOne() async {
        let w = World()
        w.lookup = true
        w.delaysLedger = true
        w.notified = ["f1"]
        w.notifier.itemsChanged([unread("f1")])
        w.arrive(unread("f1"))
        let first = Task { await hideF1(w) }
        await until { !w.notifier.hiding.isEmpty }
        // The lock, as the feed tells it.
        w.notifier.itemsChanged([])
        w.notifier.cleared()
        #expect(await first.value)
        // Unlocked: the extension's notification of the still unread item, before the first list, shows.
        #expect(w.notifier.hides([PushPayload.itemKey: "f1"]) == false)
        // As the feed does: the item is listed before its arrival is told.
        w.notifier.itemsChanged([unread("f1")])
        w.arrive(unread("f1"))
        #expect(await hideF1(w) == false, "unread, notified by the extension only: it shows")
    }

    /// The app leaves the front during the wait: the extension's notification of an unread item gets the usual options (in the
    /// background a push must show), answered at once.
    @Test func goingToTheBackgroundDuringTheWaitShowsTheExtensionsNotification() async {
        let w = World()
        w.lookup = true
        w.delaysLedger = true
        w.ledgerDelay = .seconds(30)
        w.notified = ["f1"]
        w.notifier.itemsChanged([unread("f1")])
        w.arrive(unread("f1"))
        let hide = Task { await hideF1(w, wait: .seconds(30)) }
        await until { !w.notifier.hiding.isEmpty }
        let started = ContinuousClock.now
        w.notifier.backgrounded()
        #expect(await hide.value == false)
        #expect(ContinuousClock.now - started < .seconds(5), "answered at once")
    }

    /// At most the latest 256 items that left the list are kept for late copies.
    @Test func theDeletedItemsKeptAreCapped() {
        let w = World()
        let ids = (0..<300).map { String(format: "d%03d", $0) }
        w.notifier.itemsChanged(ids.map { unread($0) })
        w.notifier.itemsChanged([])
        #expect(w.notifier.deleted.count == 256)
        #expect(!w.notifier.leftUnread("d000") && w.notifier.leftUnread("d299") && w.notifier.leftUnread("d044"))
        #expect(!w.notifier.leftUnread("d043"))
    }

    /// Two arrivals of a `vote.result` before the first add is answered. The poster answers the overtaken first add as not taken
    /// whatever the center did, and the update in place is rejected: the first may show or not. The item stays posted, so a read
    /// removes it, but the extension's notification is not hidden for it.
    @Test(arguments: [false, true]) func aRejectedUpdateOfAnUnansweredAddKeepsTheItemForRemoval(_ newerFirst: Bool) async {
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
        #expect(await w.notifier.hides(itemID: "v1", kind: "vote.result", ref: "m1", connectionID: "c1", wait: .milliseconds(50)) == false)
        w.notifier.itemsChanged([unread("v1", kind: "vote.result", status: "read")])
        #expect(w.poster.log.contains("remove:v1"), "read on another device: the app's notification, if it shows, goes")
    }

    /// The update in place after it is accepted: the item is counted to hide the extension's notification again.
    @Test func anAcceptedUpdateAfterThatHidesTheExtensionsCopyAgain() async {
        let w = World()
        w.poster.held = true
        w.arrive(unread("v1", kind: "vote.result"))
        await until { w.poster.answers.count == 1 }
        w.arrive(unread("v1", kind: "vote.result"))
        await until { w.poster.answers.count == 2 }
        w.poster.answers[0](false)
        w.poster.answers[1](false)
        w.arrive(unread("v1", kind: "vote.result"))
        await until { w.poster.answers.count == 3 }
        w.poster.answers[2](true)
        #expect(await w.notifier.hides(itemID: "v1", kind: "vote.result", ref: "m1", connectionID: "c1", wait: .milliseconds(50)))
    }

    /// An extension copy that arrives after its item is already listed as read (its push was late) is hidden; one of an unread item
    /// the app did not post shows.
    @Test func aLateCopyOfAnItemAlreadyReadIsHidden() async {
        let w = World()
        w.notifier.itemsChanged([unread("f1", status: "read"), unread("f2")])
        #expect(await w.notifier.hides(itemID: "f1", kind: "message.received", ref: "m1", connectionID: "c1"))
        #expect(w.notifier.hides([PushPayload.itemKey: "f1"]))
        #expect(await w.notifier.hides(itemID: "f2", kind: "message.received", ref: "m1", connectionID: "c1") == false)
        // Deleted on another device: gone from the list, a late copy is hidden too, until the item is listed again.
        w.notifier.itemsChanged([unread("f1", status: "read")])
        #expect(w.notifier.hides([PushPayload.itemKey: "f2"]))
        w.notifier.itemsChanged([unread("f1", status: "read"), unread("f2")])
        #expect(!w.notifier.hides([PushPayload.itemKey: "f2"]))
    }

    /// The first add was taken before the second arrival, then the update in place is rejected: the first notification shows, so the
    /// extension's copy stays hidden.
    @Test func aRejectedUpdateOfAnAddThatStoodStillHides() async {
        let w = World()
        w.poster.held = true
        w.arrive(unread("v1", kind: "vote.result"))
        await until { w.poster.answers.count == 1 }
        w.poster.answers[0](true)
        w.arrive(unread("v1", kind: "vote.result"))
        await until { w.poster.answers.count == 2 }
        w.poster.answers[1](false)
        #expect(await w.notifier.hides(itemID: "v1", kind: "vote.result", ref: "m1", connectionID: "c1", wait: .milliseconds(50)))
    }

    /// The extension's summary that is a wake's main content (the system's identifier): it goes once no unread item of its category
    /// is left, and stays while one is; a summary of another category stays.
    @Test func theExtensionsSummaryGoesOnceItsCategoryHasNoUnreadItem() {
        let w = World()
        w.poster.extensionSummaries = [.messages: "sys-sum-1", .requests: "sys-sum-2"]
        w.notifier.itemsChanged([unread("f1"), unread("f2"), unread("g1", kind: "approval.pending")])
        w.notifier.itemsChanged([unread("f1", status: "read"), unread("f2"), unread("g1", kind: "approval.pending")])
        #expect(w.poster.extensionSummaries[.messages] == "sys-sum-1", "a message is still unread")
        w.notifier.itemsChanged([unread("f1", status: "read"), unread("g1", kind: "approval.pending")])
        #expect(w.poster.extensionSummaries == [.requests: "sys-sum-2"], "no unread message left: its summary goes; another stays")
        #expect(w.poster.log.contains("remove:sys-sum-1"))
    }
}
