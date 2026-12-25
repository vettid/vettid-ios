import Foundation
import Testing
import VettIDData
import VettIDVault
@testable import VettIDNotify

/// A `vote.result` while the app is in front: the extension's notification of the item and the app's own (PUSH-GATEWAY §11.2).
extension FeedNotifierTests {
    private func entry(_ id: String, kind: String) -> FeedItem {
        FeedItem(itemID: id, seq: 1, kind: kind, at: "2026-10-09T12:00:00Z", status: "active", connectionID: "c1", ref: "p1")
    }

    private func result(_ id: String = "v1") -> FeedItem {
        FeedItem(itemID: id, seq: 1, kind: "vote.result", at: "2026-10-09T12:00:00Z", status: "active", connectionID: "c1", ref: "p1")
    }

    /// The extension's delivered notification of [id], under an identifier the system assigned.
    private func extensionCopy(_ w: World, _ id: String = "v1") {
        w.poster.extensionCopies[id] = "apns-\(id)"
    }

    private func settle(_ until: @MainActor () -> Bool) async {
        for _ in 0..<200 where !until() { try? await Task.sleep(for: .milliseconds(10)) }
    }

    /// An add the center rejects must not leave the item with no notification: the extension's copy is not hidden past the bound
    /// while the app's passive add is unanswered, and shows once the add is rejected.
    @Test func aRejectedPassiveAddDoesNotHideTheExtensionsCopy() async {
        let w = World()
        w.poster.held = true
        w.arrive(result())
        await settle { !w.poster.answers.isEmpty }
        #expect(w.poster.answers.count == 1)
        let hide = Task { await w.notifier.hides(itemID: "v1", kind: "vote.result", ref: "p1", connectionID: "c1", wait: .seconds(5)) }
        try? await Task.sleep(for: .milliseconds(100))
        w.poster.answers[0](false)
        #expect(await hide.value == false, "the app's add was rejected: the extension's copy shows")
        // Unanswered up to the bound: shown too.
        let w2 = World()
        w2.poster.held = true
        w2.arrive(result())
        await settle { !w2.poster.answers.isEmpty }
        let bounded = await w2.notifier.hides(itemID: "v1", kind: "vote.result", ref: "p1", connectionID: "c1", wait: .milliseconds(100))
        #expect(bounded == false)
        // An accepted passive add during the wait: hidden.
        let w3 = World()
        w3.poster.held = true
        w3.arrive(result())
        await settle { !w3.poster.answers.isEmpty }
        let accepted = Task { await w3.notifier.hides(itemID: "v1", kind: "vote.result", ref: "p1", connectionID: "c1", wait: .seconds(5)) }
        try? await Task.sleep(for: .milliseconds(100))
        w3.poster.answers[0](true)
        #expect(await accepted.value == true)
    }

    /// A read longer than the hide bound lets the extension's copy show; once the app's own notification is accepted, that copy goes.
    @Test func theExtensionsCopyGoesOnceTheAppsOwnIsAccepted() async {
        let w = World()
        w.votesSlow = .milliseconds(300)
        extensionCopy(w)
        w.arrive(result())
        let hidden = await w.notifier.hides(itemID: "v1", kind: "vote.result", ref: "p1", connectionID: "c1", wait: .milliseconds(50))
        #expect(!hidden, "the bound passed before the read ended")
        await settle { w.poster.shown["v1"] != nil }
        #expect(w.poster.shown["v1"] != nil)
        #expect(w.poster.extensionCopies["v1"] == nil, "the extension's copy was removed")
        #expect(w.poster.log.contains("remove:apns-v1"))
        // A rejected add leaves the extension's copy.
        let r = World()
        r.poster.takes = false
        extensionCopy(r)
        r.arrive(result())
        await settle { r.poster.shown["v1"] != nil }
        #expect(r.poster.extensionCopies["v1"] != nil)
    }

    /// Holds a `vote.result`'s read until the item is removed by [remove], then lets it end; returns once the read and its posting ended.
    private func removedDuringRead(_ remove: (World) -> Void) async -> World {
        let w = World()
        w.votesGated = true
        w.voteWait = .seconds(30)
        w.arrive(result())
        await settle { w.votesRelease != nil }
        remove(w)
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            w.notifier.readEndedHook = { [unowned w] _ in
                w.notifier.readEndedHook = nil
                c.resume()
            }
            w.releaseVotes()
        }
        return w
    }

    /// An item read or deleted while its votes list is read is not posted.
    @Test(arguments: [true, false]) func anItemRemovedDuringTheReadIsNotPosted(_ read: Bool) async {
        let w = await removedDuringRead { w in
            w.notifier.itemsChanged(read ? [FeedItem(
                itemID: "v1", seq: 1, kind: "vote.result", at: "2026-10-09T12:00:00Z", status: "read", connectionID: "c1", ref: "p1"
            )] : [])
        }
        #expect(w.poster.shown["v1"] == nil)
        #expect(!w.poster.log.contains("post:v1"))
        // A later arrival of the same item posts again.
        w.votesGated = false
        w.arrive(result())
        await settle { w.poster.shown["v1"] != nil }
        #expect(w.poster.shown["v1"] != nil)
    }

    /// The feed forgotten (the vault locked, or the app left the front) while the list is read: nothing is posted after it.
    @Test func aFeedForgottenDuringTheReadPostsNothing() async {
        let w = await removedDuringRead { $0.notifier.cleared() }
        #expect(w.poster.shown["v1"] == nil)
        #expect(!w.poster.log.contains("post:v1"))
    }

    /// Two passive adds of one item: the older one's answer does not touch the newer posting.
    @Test func anOlderPassiveAddsAnswerLeavesTheNewerPosting() async {
        let w = World()
        w.poster.held = true
        w.arrive(result())
        await settle { w.poster.answers.count == 1 }
        w.arrive(result())
        await settle { w.poster.answers.count == 2 }
        w.poster.answers[0](false)
        #expect(w.notifier.isPosted("v1"), "the older add's rejection is not the newer posting's")
        let held = await w.notifier.hides(itemID: "v1", kind: "vote.result", ref: "p1", connectionID: "c1", wait: .milliseconds(100))
        #expect(!held, "the newer add is still unanswered: not counted as posted at the bound")
    }

    /// A rejected update in place leaves the item posted: the notification it was to update still stands.
    @Test func aRejectedUpdateInPlaceKeepsTheItemPosted() async {
        let w = World()
        w.arrive(result())
        await settle { w.poster.shown["v1"] != nil }
        w.poster.takes = false
        w.arrive(result())
        await settle { w.poster.log.filter { $0 == "post:v1" }.count == 2 }
        #expect(w.notifier.isPosted("v1"))
        w.notifier.itemsChanged([])
        #expect(w.poster.shown["v1"] == nil, "the item's read still removes the app's own")
    }

    /// A passive update in place of a request (a batch's later ask) is not waited for: its own willPresent may hold its add for 2 s.
    @Test func aPassiveRequestUpdateIsNotWaitedFor() async {
        let w = World()
        w.poster.held = true
        w.arrive(entry("r1", kind: "connection.authenticate.requested"))
        w.arrive(entry("r1", kind: "connection.authenticate.requested"))
        #expect(w.poster.answers.count == 2)
        let started = ContinuousClock.now
        let hidden = await w.notifier.hides(itemID: "r1", kind: nil, ref: nil, connectionID: nil, wait: .seconds(5))
        #expect(hidden && ContinuousClock.now - started < .seconds(2), "not held up by the update's unanswered add")
    }

    /// An older passive add's rejection does not take away the alerting posting that replaced it.
    @Test func aStalePassiveAnswerDoesNotTouchALaterAlertingPosting() async {
        let w = World()
        w.poster.held = true
        w.arrive(result())
        await settle { !w.poster.answers.isEmpty }
        _ = w.notifier.replayed(entry("v1", kind: "connection.authenticate.requested"))
        #expect(w.poster.answers.count == 2)
        w.poster.answers[0](false)
        #expect(w.notifier.isPosted("v1"), "the alerting posting stays")
    }
}
