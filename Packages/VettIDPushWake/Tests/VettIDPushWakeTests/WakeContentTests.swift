// swiftlint:disable line_length
import Foundation
import Testing
import VettIDData
import VettIDNotify
import VettIDPushSnapshot
import VettIDVault
@testable import VettIDPushWake

/// The Content rules (PUSH-GATEWAY §11.2 steps 3 and 4; mirrors vettid-android `NotificationContent`).
@Suite struct WakeContentTests {
    private func item(
        _ id: String, _ kind: String, connection: String? = "c1", ref: String? = nil, status: String = "active",
        priority: String = "normal", count: Int? = nil
    ) -> FeedItem {
        var i = FeedItem(
            itemID: id, seq: 1, kind: kind, at: "2026-12-22T12:00:00Z", status: status, priority: priority, connectionID: connection,
            ref: ref
        )
        i.count = count
        return i
    }

    private var names: FeedNames {
        FeedNames(
            connections: [
                "c1": {
                    var c = ConnectionInfo(id: "c1", name: "Sam Lee", state: .active)
                    c.firstName = "Sam"
                    c.lastName = "Lee"
                    return c
                }(),
            ],
            devices: ["d1": "iPad"]
        )
    }

    private func open(_ p: NotificationPreviews) -> WakeMode { .open(previews: p, names: names) }

    @Test func namesShowsTheConnectionAndTheKindNeverTheText() {
        let message = item("m1", "message.received", ref: "msg-1")
        let b = WakeContent.items([message], texts: ["c1\u{0}msg-1": "secret words"], mode: open(.names), setting: .names)
        let n = try? #require(b.notifications.first)
        #expect(n?.title.contains("Sam Lee") == true)
        #expect(n?.body == nil)
        #expect(n?.names == true && n?.itemID == "m1")
        #expect(n?.category == .messages)
        // The same as the app's own content for the same item.
        let app = NotificationContent.of(message, category: .messages, previews: .names, names: names)
        #expect(n?.title == app.title && n?.body == app.body)
        #expect(b.notified == [message])
    }

    @Test func namesAndTextAddsTheMessageText() {
        let message = item("m1", "message.received", ref: "msg-1")
        let b = WakeContent.items([message], texts: ["c1\u{0}msg-1": "see you at 7"], mode: open(.namesAndText), setting: .namesAndText)
        #expect(b.notifications.first?.body?.contains("see you at 7") == true)
        #expect(b.notifications.first?.names == true)
        // The text of another message is not this one's.
        let other = WakeContent.items([message], texts: ["c1\u{0}msg-2": "no"], mode: open(.namesAndText), setting: .namesAndText)
        #expect(other.notifications.first?.body != "no")
        // Text shows only for a message item.
        let grant = item("g1", "grant.shared")
        #expect(WakeContent.items([grant], texts: ["c1\u{0}g1": "x"], mode: open(.namesAndText), setting: .namesAndText).notifications.first?.body != "x")
    }

    @Test func nothingIsThePublicFormOfItsCategory() {
        let b = WakeContent.items([item("m1", "message.received")], texts: [:], mode: open(.nothing), setting: .nothing)
        #expect(b.notifications.first?.title == "New activity in VettID")
        #expect(b.notifications.first?.names == false && !PushPayload.carriesNames(b.notifications.first?.userInfo ?? [:]))
        let alarm = WakeContent.items([item("a1", "credential.alarm", connection: nil)], texts: [:], mode: open(.nothing), setting: .nothing)
        #expect(alarm.notifications.first?.title == "VettID needs your attention")
    }

    @Test func theNarrowerOfTheSettingAndTheOpenPartsFlagsWins() throws {
        func part(names: Bool, text: Bool) -> PushOpenPart {
            let n = names ? #","names":{"connections":[{"id":"c1","first":"Sam","last":"Lee","display":"Sam"}],"devices":[]}"# : ""
            let json = #"{"version":1,"identity":"i","generation":1,"unlockID":"u","expiresAt":0,"previewNames":\#(names),"previewText":\#(text)\#(n)}"#
            // swiftlint:disable:next force_try
            return try! JSONDecoder().decode(PushOpenPart.self, from: Data(json.utf8))
        }
        func previews(_ setting: PushPreviews, _ p: PushOpenPart) -> NotificationPreviews? {
            if case .open(let shown, _) = WakeContent.mode(setting: setting, open: p, coverPassed: false) { return shown }
            return nil
        }
        #expect(previews(.namesAndText, part(names: true, text: false)) == .names)
        #expect(previews(.names, part(names: true, text: true)) == .names)
        #expect(previews(.namesAndText, part(names: true, text: true)) == .namesAndText)
        #expect(previews(.namesAndText, part(names: false, text: false)) == .nothing)
        #expect(previews(.nothing, part(names: true, text: true)) == .nothing)
        // The names are the part's: none without the flag.
        if case .open(_, let n) = WakeContent.mode(setting: .names, open: part(names: false, text: false), coverPassed: false) {
            #expect(n.connections.isEmpty)
        }
        #expect(WakeContent.mode(setting: .names, open: part(names: true, text: true), coverPassed: true) == .covered)
        #expect(WakeContent.mode(setting: .names, open: nil, coverPassed: false) == .closed)
    }

    @Test func thePublicFormOnceTheCoverHasPassedHasNoNames() {
        let b = WakeContent.items(
            [item("m1", "message.received"), item("r1", "connection.request")], texts: [:], mode: .covered, setting: .namesAndText
        )
        #expect(b.notifications.count == 1)
        #expect(b.notifications.first?.names == false)
        let single = WakeContent.items([item("s1", "owner_check.failed", connection: nil)], texts: [:], mode: .covered, setting: .names)
        #expect(single.notifications.first?.title == "VettID needs your attention")
    }

    @Test func withNoOpenPartOnlyASecurityAlarmShowsAndNoNameDoes() {
        let items = [item("m1", "message.received"), item("a1", "credential.alarm", connection: nil)]
        let b = WakeContent.items(items, texts: [:], mode: .closed, setting: .names)
        #expect(b.notifications.count == 1 && b.notifications.first?.category == .security)
        #expect(b.notifications.first?.names == false)
        #expect(b.notified.map(\.itemID) == ["a1"])
        #expect(WakeContent.items([item("m1", "message.received")], texts: [:], mode: .closed, setting: .names).notifications.isEmpty)
        let nothing = WakeContent.items(items, texts: [:], mode: .closed, setting: .nothing)
        #expect(nothing.notifications.first?.title == "VettID needs your attention")
    }

    @Test func oneSummaryForSeveralNewItems() {
        let three = (1 ... 3).map { item("m\($0)", "message.received", ref: "x\($0)") }
        let b = WakeContent.items(three, texts: ["c1\u{0}x1": "text"], mode: open(.namesAndText), setting: .namesAndText)
        #expect(b.notifications.count == 1)
        #expect(b.notifications.first?.title.hasPrefix("3 new messages from ") == true)
        #expect(b.notifications.first?.title.contains("Sam Lee") == true)
        #expect(b.notifications.first?.body == nil)
        #expect(b.notifications.first?.names == true && b.notifications.first?.itemID == nil)
        #expect(b.notified.count == 3)
        // Messages of several connections: the count only.
        let mixedPeople = [item("m1", "message.received"), item("m2", "message.received", connection: "c2")]
        let counted = WakeContent.items(mixedPeople, texts: [:], mode: open(.names), setting: .names)
        #expect(counted.notifications.first?.title == "2 new messages" && counted.notifications.first?.names == false)
        // A mix: the count, in the category of highest priority.
        let mixed = [item("m1", "message.received"), item("a1", "credential.alarm", connection: nil), item("g1", "grant.shared")]
        let m = WakeContent.items(mixed, texts: [:], mode: open(.names), setting: .names)
        #expect(m.notifications.first?.title == "3 new notifications" && m.notifications.first?.category == .security)
        // Several in the public form: one public notification.
        let pub = WakeContent.items(three, texts: [:], mode: open(.nothing), setting: .nothing)
        #expect(pub.notifications.count == 1 && pub.notifications.first?.title == "New activity in VettID")
    }

    @Test func itemsThatDoNotNotifyAreLeftOut() {
        let skipped = [
            item("l1", "message.received", priority: "low"), item("r1", "message.received", status: "read"),
            item("d1", "message.received", status: "deleted"), item("g1", "guide"),
        ]
        #expect(WakeContent.items(skipped, texts: [:], mode: open(.names), setting: .names) == WakeBuild())
    }

    @Test func theSoundTheLevelAndTheThreadAreSetByCategory() {
        func n(_ c: NotifyCategory) -> WakeNotification { WakeNotification(identifier: "i", category: c, title: "t") }
        #expect(n(.messages).sound == "vettid_message.caf" && n(.missedCalls).sound == "vettid_message.caf")
        for c in [NotifyCategory.requests, .security, .ownerCheck] { #expect(n(c).sound == "vettid_urgent.caf") }
        #expect(n(.activity).sound == nil && n(.activity).level == .passive)
        #expect(n(.security).level == .timeSensitive && n(.ownerCheck).level == .timeSensitive)
        #expect(n(.messages).level == .active && n(.requests).level == .active)
        #expect(n(.messages).threadIdentifier == "vettid.messages" && n(.security).threadIdentifier == "vettid.security")
    }

    @Test func aNotificationThatNamesCarriesTheMarksAndNoOtherDoes() {
        let named = WakeNotification(identifier: "i", category: .messages, title: "t", names: true, itemID: "m1")
        #expect(PushPayload.carriesNames(named.userInfo) && named.userInfo[PushPayload.itemKey] as? String == "m1")
        let plain = WakeNotification(identifier: "i", category: .messages, title: "t", names: false, itemID: "m1")
        #expect(!PushPayload.carriesNames(plain.userInfo) && plain.itemID == nil && plain.userInfo[PushPayload.itemKey] == nil)
        #expect(!"\(named)".contains("t") || "\(named)" == "WakeNotification(messages)")
    }

    /// A summary carries its category, so that the app finds it when it is the wake's main content; a single item's does not.
    @Test func aSummaryCarriesItsCategory() {
        let two = [item("m1", "message.received", ref: "x1"), item("m2", "message.received", ref: "x2")]
        let named = WakeContent.items(two, texts: [:], mode: open(.names), setting: .names)
        #expect(named.notifications.first?.userInfo[PushPayload.summaryKey] as? String == "messages")
        let pub = WakeContent.items(two, texts: [:], mode: open(.nothing), setting: .nothing)
        #expect(pub.notifications.first?.userInfo[PushPayload.summaryKey] as? String == "messages", "the public form too")
        let one = WakeContent.items([item("m1", "message.received", ref: "x1")], texts: [:], mode: open(.names), setting: .names)
        #expect(one.notifications.first?.userInfo[PushPayload.summaryKey] == nil)
    }

    @Test func everyNotificationIsMarkedAsTheExtensionsSoThatTheAppHidesItInFront() {
        for names in [true, false] {
            let n = WakeNotification(identifier: "i", category: .messages, title: "t", names: names, itemID: "m1")
            #expect(PushPayload.isExtensions(n.userInfo))
        }
        #expect(PushPayload.isExtensions(WakeContent.lockNotice(idle: false, setting: .names).userInfo))
        #expect(PushPayload.isExtensions(WakeContent.checkDue(nil, setting: .names).userInfo))
    }

    @Test func aRequestsNotificationCarriesTheRequestMarksOfTheAppsOwn() {
        var ask = item("g1", "grant.request", ref: "r1")
        ask.count = nil
        let b = WakeContent.items([ask], texts: [:], mode: open(.names), setting: .names)
        let info = b.notifications.first?.userInfo ?? [:]
        #expect(info[PushPayload.kindKey] as? String == "grant.request" && info[PushPayload.refKey] as? String == "r1")
        #expect(info[PushPayload.connectionKey] as? String == "c1" && info[PushPayload.itemKey] as? String == "g1")
        #expect(info[PushPayload.laterAskKey] == nil)
        // A batch's later ask carries its count; a message carries only the item's marks.
        var later = item("g2", "grant.request", ref: "r2")
        later.count = 3
        #expect(WakeContent.items([later], texts: [:], mode: open(.names), setting: .names).notifications.first?.userInfo[PushPayload.laterAskKey] as? Int == 3)
        let message = WakeContent.items([item("m1", "message.received", ref: "x")], texts: [:], mode: open(.names), setting: .names)
        #expect(message.notifications.first?.userInfo[PushPayload.laterAskKey] == nil, "a message is no ask: no later-ask count")
        // The public form carries none.
        let pub = WakeContent.items([ask], texts: [:], mode: open(.nothing), setting: .nothing)
        #expect(pub.notifications.first?.userInfo[PushPayload.kindKey] == nil)
    }

    @Test func everyItemThatNamesCarriesItsKindRefAndConnectionSoThatTheAppCanJudgeItsScreen() {
        let message = WakeContent.items([item("m1", "message.received", ref: "x1")], texts: [:], mode: open(.names), setting: .names)
        let info = message.notifications.first?.userInfo ?? [:]
        #expect(info[PushPayload.kindKey] as? String == "message.received" && info[PushPayload.refKey] as? String == "x1")
        #expect(info[PushPayload.connectionKey] as? String == "c1" && info[PushPayload.itemKey] as? String == "m1")
        // Public forms carry no id of an item.
        let pub = WakeContent.items([item("m1", "message.received", ref: "x1")], texts: [:], mode: open(.nothing), setting: .nothing)
        let none = pub.notifications.first?.userInfo ?? [:]
        #expect(none[PushPayload.kindKey] == nil && none[PushPayload.itemKey] == nil && none[PushPayload.connectionKey] == nil)
    }

    @Test func theCheckDueNoticeSaysCountsOnly() {
        let w = WakeContent.Waiting(messages: 3, requests: 1, calls: 0, other: 0)
        let n = WakeContent.checkDue(w, setting: .names)
        #expect(n.title == "Daily check due" && n.body == "3 messages and 1 request waiting" && !n.names && n.category == .ownerCheck)
        #expect(WakeContent.checkDue(WakeContent.Waiting(messages: 1, requests: 0, calls: 0, other: 0), setting: .names).body == "1 message waiting")
        #expect(WakeContent.checkDue(WakeContent.Waiting(messages: 0, requests: 0, calls: 0, other: 0), setting: .names).body == "Do the daily check to keep using your vault")
        #expect(WakeContent.checkDue(nil, setting: .names).body == "Something may be waiting")
        #expect(WakeContent.checkDue(w, setting: .nothing).title == "VettID needs your attention")
    }

    @Test func theLockNoticeIsTheVaultLockedOrTheIdleLock() {
        #expect(WakeContent.lockNotice(idle: false, setting: .names).title == "Your vault is locked")
        #expect(WakeContent.lockNotice(idle: true, setting: .names).title == "Your vault locked itself")
        #expect(WakeContent.lockNotice(idle: false, setting: .nothing).title == "VettID needs your attention")
        #expect(WakeContent.lockNotice(idle: false, setting: .names).category == .security && !WakeContent.lockNotice(idle: false, setting: .names).names)
    }
}

// swiftlint:enable line_length
