import Foundation
import Testing
import VettIDData
import VettIDVault
@testable import VettIDNotify

// The approved sentences are clearer on one line each.
// swiftlint:disable line_length

/// VAULT-MESSAGING 0.101.4 §8.3: messages not delivered notify on Messages, the whole sentence as the text. Mirrors
/// vettid-android `UndeliveredNotificationTest`.
@Suite struct UndeliveredNotificationTests {
    static let texts: [String: String] = [
        "message.not_delivered": "2 messages to \u{2068}Pat Fox\u{2069} couldn't be delivered. Send it again if it still matters.",
        "message.delivery_unconfirmed": "2 messages to \u{2068}Pat Fox\u{2069} may not have been delivered: they were sent, but VettID couldn't confirm they arrived.",
    ]

    func item(_ kind: String) -> FeedItem {
        var i = FeedItem(itemID: "i", seq: 1, kind: kind, at: "2026-12-27T12:00:00Z", status: "active", connectionID: "c1", ref: "x")
        i.connectionName = "Pat Fox"
        i.count = 2
        return i
    }

    @Test func theSentenceIsTheTextOnTheMessagesCategory() throws {
        for (kind, text) in Self.texts {
            let category = try #require(NotificationMapping.category(item(kind)))
            #expect(category == .messages)
            for p in [NotificationPreviews.names, .namesAndText] {
                let n = NotificationContent.of(item(kind), category: category, previews: p, names: FeedNames())
                #expect(n.title == "New activity in VettID")
                #expect(n.body == text)
                #expect(n.names, "cancelled at a lock")
                #expect(n.publicTitle == "New activity in VettID")
            }
            let n = NotificationContent.of(item(kind), category: category, previews: .nothing, names: FeedNames())
            #expect(n.title == "New activity in VettID")
            #expect(n.body == nil)
        }
    }
}

// swiftlint:enable line_length
