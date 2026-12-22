import Foundation
import Testing
@testable import VettIDNotify

/// The two pushes of PUSH-GATEWAY §6 told apart from each other and from the app's own notifications.
@Suite struct PushPayloadTests {
    @Test func theChallengeHasATopLevelCodeAndNoAlert() {
        let info: [AnyHashable: Any] = ["aps": ["content-available": 1], "c": "Ab_-09xyz"]
        #expect(PushPayload.classify(info) == .challenge("Ab_-09xyz"))
        #expect(PushPayload.classify(["c": "abc"]) == .challenge("abc"), "without aps")
    }

    @Test func aCodeThatIsNotOneIsDropped() {
        for bad in ["", "a b", "a+b", "a/b", "a=", String(repeating: "x", count: 65)] {
            #expect(PushPayload.classify(["aps": ["content-available": 1], "c": bad]) == .invalidChallenge, "\(bad)")
        }
        #expect(PushPayload.classify(["aps": ["content-available": 1], "c": 42]) == .invalidChallenge)
        #expect(PushPayload.classify(["aps": ["content-available": 1], "c": ["x"]]) == .invalidChallenge)
    }

    @Test func aPushWithAnAlertAndACodeIsNotAChallenge() {
        let info: [AnyHashable: Any] = ["aps": ["alert": ["loc-key": "WAKE_FALLBACK"]], "c": "abc"]
        #expect(PushPayload.classify(info) == .wake)
        #expect(PushPayload.classify(["aps": ["alert": "hello"], "c": "abc"]) == .other)
    }

    @Test func theWakeIsTheFallbackKeyWithoutAFeedItem() {
        let wake: [AnyHashable: Any] = ["aps": ["alert": ["loc-key": "WAKE_FALLBACK"], "mutable-content": 1, "sound": "vettid_general.caf"]]
        #expect(PushPayload.classify(wake) == .wake)
        #expect(PushPayload.suppressedInFront(wake))
        // The app's own notification of a feed item is never a wake, whatever else it says.
        var own = wake
        own[PushPayload.itemKey] = "item-1"
        #expect(PushPayload.classify(own) == .other)
        #expect(!PushPayload.suppressedInFront(own))
        // Another alert (the extension's own text, later) is shown.
        #expect(!PushPayload.suppressedInFront(["aps": ["alert": ["title": "Message from Sam"]]]))
        #expect(!PushPayload.suppressedInFront(["aps": ["alert": ["loc-key": "OTHER"]]]))
        #expect(!PushPayload.suppressedInFront([:]))
    }

    @Test func onlyTheWakeIsHiddenInFrontByItsPayloadAndTheExtensionsAreRecognizedByTheirMark() {
        let wake: [AnyHashable: Any] = ["aps": ["alert": ["loc-key": PushPayload.wakeKey]]]
        #expect(PushPayload.suppressedInFront(wake))
        let mine: [AnyHashable: Any] = [PushPayload.extensionKey: true, PushPayload.itemKey: "m1"]
        #expect(!PushPayload.suppressedInFront(mine) && PushPayload.isExtensions(mine))
        #expect(!PushPayload.isExtensions([PushPayload.extensionKey: false]) && !PushPayload.isExtensions([PushPayload.itemKey: "m1"]))
    }

    #if os(iOS)
    @Test func theRequestKeysArethePostersOwn() {
        #expect(PushPayload.kindKey == SystemNotificationPoster.kindKey && PushPayload.refKey == SystemNotificationPoster.refKey)
        #expect(PushPayload.connectionKey == SystemNotificationPoster.connectionKey)
        #expect(PushPayload.laterAskKey == SystemNotificationPoster.laterAskKey)
    }

    @Test func theItemKeyIsThePostersOwn() {
        #expect(PushPayload.itemKey == SystemNotificationPoster.itemKey)
    }
    #endif
}
