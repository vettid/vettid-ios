#if os(iOS)
import Foundation
import Testing
import UserNotifications
@testable import VettIDNotify

/// The poster's bookkeeping over a fake center whose adds land when the test says.
@MainActor
@Suite struct SystemNotificationPosterOrderTests {
    @MainActor
    final class FakeCenter: NotificationCenterOps {
        var landings: [(String, @Sendable (Bool) -> Void)] = []
        var removedPending: [String] = []
        var removedDelivered: [String] = []
        var shown: [String] = []

        func add(_ request: UNNotificationRequest, landed: @escaping @Sendable (Bool) -> Void) {
            landings.append((request.identifier, landed))
        }

        func removePending(_ ids: [String]) { removedPending += ids }

        func removeDelivered(_ ids: [String]) { removedDelivered += ids }

        var extras: [(String, [AnyHashable: Any])] = []

        func delivered() async -> [(String, [AnyHashable: Any])] {
            shown.map { ($0, [SystemNotificationPoster.itemKey: $0]) } + extras
        }

        /// The first add still under way lands.
        func land() async {
            let (id, landed) = landings.removeFirst()
            shown.append(id)
            landed(true)
            for _ in 0..<5 { await Task.yield() }
        }
    }

    private func note(_ id: String) -> LocalNotification {
        LocalNotification(id: id, category: .messages, title: "t", publicTitle: "p", itemID: id)
    }

    @Test func postRemoveLandRemovesItOnceItLands() async {
        let c = FakeCenter()
        let p = SystemNotificationPoster(center: c)
        p.post(note("f1"))
        p.remove(["f1"])
        c.removedDelivered = []
        c.removedPending = []
        await c.land()
        #expect(c.removedDelivered == ["f1"] && c.removedPending == ["f1"])
    }

    @Test func postSweepLandRemovesItOnceItLands() async {
        let c = FakeCenter()
        let p = SystemNotificationPoster(center: c)
        p.post(note("f1"))
        p.removeLeftovers()
        for _ in 0..<5 { await Task.yield() }
        #expect(c.removedDelivered.isEmpty, "the sweep leaves an add under way to the add")
        await c.land()
        #expect(c.removedDelivered == ["f1"] && c.removedPending == ["f1"])
    }

    @Test func postRemovePostAgainThenTheFirstLandsKeepsTheSecond() async {
        let c = FakeCenter()
        let p = SystemNotificationPoster(center: c)
        p.post(note("f1"))
        p.remove(["f1"])
        p.post(note("f1"))
        c.removedDelivered = []
        c.removedPending = []
        await c.land()
        #expect(c.removedDelivered.isEmpty && c.removedPending.isEmpty, "the first add's landing leaves the second")
        await c.land()
        #expect(c.removedDelivered.isEmpty)
    }

    @Test func aSweepKeepsWhatWasPostedAfterItBegan() async {
        let c = FakeCenter()
        let p = SystemNotificationPoster(center: c)
        c.shown = ["old"]
        p.removeLeftovers()
        p.post(note("new"))
        await c.land()
        for _ in 0..<5 { await Task.yield() }
        #expect(c.removedDelivered.contains("old") && !c.removedDelivered.contains("new"))
    }
}

extension SystemNotificationPosterOrderTests {
    /// The extension's copy of an item is found by its mark and the item's key, whatever its identifier; the app's own notification of
    /// the item and other items' copies stay.
    @Test func theExtensionsCopyIsFoundByItsMarkAndTheItemKey() async {
        let c = FakeCenter()
        let p = SystemNotificationPoster(center: c)
        c.shown = ["v1"]
        c.extras = [
            ("apns-assigned-1", [PushPayload.extensionKey: true, PushPayload.itemKey: "v1"]),
            ("apns-assigned-2", [PushPayload.extensionKey: true, PushPayload.itemKey: "v2"]),
            ("unmarked", [PushPayload.itemKey: "v1"]),
        ]
        p.removeExtensionCopies(ofItems: ["v1"])
        for _ in 0..<5 { await Task.yield() }
        #expect(c.removedDelivered == ["apns-assigned-1"])
    }
}
#endif
