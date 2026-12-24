import Foundation
import Testing
import VettIDData
import VettIDVault
@testable import VettIDNotify

/// An arrival answered behind one that leaves the queue is decided when that one leaves.
extension FeedNotifierTests {
    private func settle(_ until: @MainActor () -> Bool = { false }) async {
        for _ in 0 ..< 200 where !until() { await Task.yield() }
    }

    private func message(_ id: String) -> FeedItem {
        FeedItem(itemID: id, seq: 1, kind: "message.received", at: "2026-10-09T12:00:00Z", status: "active", connectionID: "c1", ref: "x")
    }

    /// B is answered ("not notified") while A, ahead of it, is not; A is then removed, and B must be posted and its hide ask resolved.
    private func answeredBehind(_ w: World, remove: @MainActor () -> Void) async {
        w.lookup = true
        w.slowLedger = ["a"]
        w.arrive(message("a"))
        w.arrive(message("b"))
        await settle()
        #expect(w.poster.shown.isEmpty, "B waits behind A")
        let hide = Task { await w.notifier.hides(itemID: "b", kind: nil, ref: nil, connectionID: nil, wait: .seconds(5)) }
        await settle()
        let started = ContinuousClock.now
        remove()
        #expect(await hide.value, "B's hide ask resolved: the app posted it")
        #expect(ContinuousClock.now - started < .seconds(2), "not by timing out")
        #expect(w.poster.shown["b"] != nil, "a ledger miss: the app posts it")
    }

    @Test func anItemAnsweredBehindOneReadMeanwhileIsDecidedWhenThatOneGoes() async {
        let w = World()
        await answeredBehind(w) { w.notifier.itemsChanged([message("b")]) }
    }

    @Test func anItemAnsweredBehindOneReplayedMeanwhileIsDecidedWhenThatOneIsDropped() async {
        let w = World()
        await answeredBehind(w) { _ = w.notifier.replayed(message("a")) }
    }

    /// A failed add leaves nothing of this process showing: the extension's notification of the item is not hidden.
    @Test func aFailedAddDoesNotHideTheExtensionsNotification() {
        let w = World()
        w.poster.takes = false
        w.arrive(message("m1"))
        #expect(!w.notifier.isPosted("m1"))
        #expect(!w.notifier.hides([PushPayload.itemKey: "m1"]))
        let ok = World()
        ok.arrive(message("m1"))
        #expect(ok.notifier.hides([PushPayload.itemKey: "m1"]))
    }

    /// An arrival that arrives again goes to the back of the queue: the one answered behind its earlier arrival is decided then.
    @Test func anItemAnsweredBehindOneThatArrivesAgainIsDecidedAtOnce() async {
        let w = World()
        w.lookup = true
        w.slowLedger = ["a"]
        w.arrive(message("a"))
        w.arrive(message("b"))
        await settle()
        #expect(w.poster.shown.isEmpty, "B waits behind A")
        w.arrive(message("a"))
        #expect(w.poster.shown["b"] != nil, "B is posted when A moves behind it")
        #expect(w.poster.shown["a"] == nil)
    }

    /// The extension's notification is hidden only once the app's own add stands: while it is under way the hide ask waits.
    @Test func aHideAskWaitsForTheAddUnderWayAndHidesOnlyIfItStood() async {
        for stands in [true, false] {
            let w = World()
            w.poster.held = true
            w.arrive(message("m1"))
            var finished = false
            let hide = Task {
                let r = await w.notifier.hides(itemID: "m1", kind: nil, ref: nil, connectionID: nil, wait: .seconds(5))
                finished = true
                return r
            }
            await settle { finished }
            #expect(!finished, "the add is not answered yet")
            let started = ContinuousClock.now
            w.poster.answers[0](stands)
            #expect(await hide.value == stands)
            #expect(ContinuousClock.now - started < .seconds(2), "not by timing out")
        }
    }

    /// At the bound an add still unanswered does not hide the extension's notification, so a late-rejected add leaves a banner.
    @Test func aHideAskWaitingForAnAddGivesUpAtTheBound() async {
        let w = World()
        w.poster.held = true
        w.arrive(message("m1"))
        let started = ContinuousClock.now
        let hidden = await w.notifier.hides(itemID: "m1", kind: nil, ref: nil, connectionID: nil, wait: .milliseconds(150))
        #expect(ContinuousClock.now - started < .seconds(2))
        #expect(!hidden, "the add may still be rejected: the extension's notification shows")
        // At the bound the screen in front still hides it.
        w.visible = .notifications
        let inFront = await w.notifier.hides(itemID: "m1", kind: nil, ref: nil, connectionID: nil, wait: .milliseconds(150))
        #expect(inFront, "the screen in front shows the item")
    }
}
