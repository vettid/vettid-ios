import Foundation
import Testing
import VettIDData
@testable import VettIDNotify

@Test func packageBuilds() {
    #expect(VettIDNotify.name == "VettIDNotify")
}

/// Release L (VAULT-MESSAGING §3.6.8): the idle lock's notification, with the time computed. Mirrors vettid-android
/// `FeedNotifierTest` `anIdleLockSaysTheVaultLockedItself` and `durationsAreSaidAsOnTheScreens`.
@Suite struct LockedNotificationTests {
    @Test func anIdleLockSaysTheVaultLockedItself() {
        let plain = LockedNotification.of(idle: nil)
        #expect(plain.title == "Your vault is locked" && plain.body == "You won’t be notified until you unlock it")
        let n = LockedNotification.of(idle: IdleLocked(afterSeconds: 604_800))
        #expect(n.title == "Your vault locked itself")
        #expect(n.body == "You hadn't checked in for 7 days, so your vault locked. Unlock it with your PIN and your credential "
            + "password to carry on. New messages wait for up to 14 days.")
        #expect(n.publicTitle == "VettID needs your attention")
        // Staging (24): 7 days run as 7 hours; and a time not known.
        #expect(LockedNotification.of(idle: IdleLocked(afterSeconds: 25_200)).body.hasPrefix("You hadn't checked in for 7 hours,"))
        #expect(LockedNotification.of(idle: IdleLocked(afterSeconds: nil)).body
            == "You hadn't checked in, so your vault locked. Unlock it with your PIN and your credential password to carry on. "
            + "New messages wait for up to 14 days.")
        #expect(LockedNotification.of(idle: IdleLocked(afterSeconds: 86_400)).body.hasPrefix("You hadn't checked in for 1 day,"))
    }
}

#if os(iOS)
/// A request's notification in `userInfo` (IOS-PLAN 0.1.95 §4.12).
@Suite struct RequestUserInfoTests {
    /// A request's `userInfo` round trip (IOS-PLAN 0.1.95 §4.12): the item, the kind, the `ref`, the connection, the replay
    /// mark and a batch's later ask's count; a notification of no request reads as none.
    @Test func aRequestsUserInfoReadsBack() {
        var n = LocalNotification(id: "f1", category: .requests, title: "t", publicTitle: "p", itemID: "f1")
        #expect(SystemNotificationPoster.request(SystemNotificationPoster.userInfo(n)) == nil)
        for replay in [false, true] {
            n.request = RequestMark(kind: "approval.pending", ref: "r1", connectionID: nil, replay: replay)
            let info = SystemNotificationPoster.userInfo(n)
            #expect(SystemNotificationPoster.itemID(info) == "f1")
            #expect(SystemNotificationPoster.request(info) == n.request)
        }
        n.request = RequestMark(kind: "connection.authenticate.requested", ref: "a1", connectionID: "c1", laterAsk: 3)
        #expect(SystemNotificationPoster.request(SystemNotificationPoster.userInfo(n))?.laterAsk == 3)
    }
}

/// The mark of a notification that carries names or message text (IOS-PLAN §6.9, 0.1.98): the removal at a lock finds them by it.
@Suite struct NamesMarkTests {
    @Test func aNotificationThatNamesCarriesTheMark() {
        var n = LocalNotification(id: "f1", category: .messages, title: "t", publicTitle: "p", itemID: "f1", names: true)
        #expect(PushPayload.carriesNames(SystemNotificationPoster.userInfo(n)))
        n.names = false
        #expect(!PushPayload.carriesNames(SystemNotificationPoster.userInfo(n)))
        #expect(!PushPayload.carriesNames([:]))
        #expect(!PushPayload.carriesNames([PushPayload.namesKey: "yes"]))
    }

    /// The leftover sweep finds the extension's notifications by the same mark as the app's own item notifications.
    @Test func theSweepFindsTheMarkedAndTheItemNotifications() {
        let delivered: [(String, [AnyHashable: Any])] = [
            ("f1", [SystemNotificationPoster.itemKey: "f1"]), ("other", [:]), ("x", ["something": "else"]),
            ("ext", [PushPayload.namesKey: true]), ("pub", [PushPayload.namesKey: false]),
        ]
        #expect(SystemNotificationPoster.itemIDs(delivered) == ["f1", "ext"])
    }
}
#endif
