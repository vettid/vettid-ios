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

    private func extensionCopy(_ w: World, _ id: String = "v1") {
        w.poster.shown[PushPayload.extensionItemIdentifier(id)] = LocalNotification(
            id: PushPayload.extensionItemIdentifier(id), category: .activity, title: "t", publicTitle: "p", itemID: id
        )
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
        #expect(w.poster.shown[PushPayload.extensionItemIdentifier("v1")] == nil, "the extension's copy was removed")
        #expect(w.poster.log.contains("remove:vettid.item.v1"))
        // A rejected add leaves the extension's copy.
        let r = World()
        r.poster.takes = false
        extensionCopy(r)
        r.arrive(result())
        await settle { r.poster.shown["v1"] != nil }
        #expect(r.poster.shown[PushPayload.extensionItemIdentifier("v1")] != nil)
    }

    /// An item read or deleted while its votes list is read is not posted.
    @Test(arguments: [true, false]) func anItemRemovedDuringTheReadIsNotPosted(_ read: Bool) async {
        let w = World()
        w.votesSlow = .milliseconds(200)
        w.arrive(result())
        try? await Task.sleep(for: .milliseconds(30))
        w.notifier.itemsChanged(read ? [FeedItem(
            itemID: "v1", seq: 1, kind: "vote.result", at: "2026-10-09T12:00:00Z", status: "read", connectionID: "c1", ref: "p1"
        )] : [])
        try? await Task.sleep(for: .milliseconds(500))
        #expect(w.poster.shown["v1"] == nil)
        #expect(!w.poster.log.contains("post:v1"))
        // A later arrival of the same item posts again.
        w.votesSlow = nil
        w.arrive(result())
        await settle { w.poster.shown["v1"] != nil }
        #expect(w.poster.shown["v1"] != nil)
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
