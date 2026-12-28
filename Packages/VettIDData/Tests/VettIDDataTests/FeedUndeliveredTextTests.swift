import Foundation
import Testing
@testable import VettIDData
import VettIDVault

// The approved sentences are clearer on one line each.
// swiftlint:disable line_length

/// VAULT-MESSAGING 0.101.4 §8.3 "The member's notice", §10.9: the owner's texts word for word (Ground Control #7711, #7861,
/// #8099); the name is the item's own `connection_name` (vettid-android #532). Mirrors vettid-android `FeedUndeliveredTextTest`.
@Suite struct FeedUndeliveredTextTests {
    static let lost = "message.not_delivered"
    static let unsure = "message.delivery_unconfirmed"

    static let sam: FeedNames = {
        var c = ConnectionInfo(id: "c1", name: "", state: .active)
        c.firstName = "Sam"
        c.lastName = "Lee"
        return FeedNames(connections: ["c1": c])
    }()

    func item(_ kind: String, _ count: Int? = nil, name: String? = nil, connection: String? = "c1") -> FeedItem {
        var i = FeedItem(itemID: "i", seq: 1, kind: kind, at: "2026-12-27T12:00:00Z", status: "active", connectionID: connection, ref: "x")
        i.connectionName = name
        i.count = count
        return i
    }

    func title(_ i: FeedItem, _ names: FeedNames = FeedNames()) -> String { FeedKinds.title(i, names, details: false) }

    @Test func oneAndSeveralWordForWord() {
        let l = Self.lost, u = Self.unsure
        #expect(title(item(l, name: "Sam Lee")) == "1 message to \u{2068}Sam Lee\u{2069} couldn't be delivered. Send it again if it still matters.")
        #expect(title(item(l, 3, name: "Sam Lee")) == "3 messages to \u{2068}Sam Lee\u{2069} couldn't be delivered. Send it again if it still matters.")
        #expect(title(item(u, name: "Sam Lee")) == "A message to \u{2068}Sam Lee\u{2069} may not have been delivered: it was sent, but VettID couldn't confirm it arrived.")
        #expect(title(item(u, 21, name: "Sam Lee")) == "21 messages to \u{2068}Sam Lee\u{2069} may not have been delivered: they were sent, but VettID couldn't confirm they arrived.")
    }

    @Test func aConnectionThatIsGoneHasTheItemsOwnName() {
        #expect(title(item(Self.lost, name: "Pat Fox")) == "1 message to \u{2068}Pat Fox\u{2069} couldn't be delivered. Send it again if it still matters.")
        #expect(FeedKinds.connectionName(item(Self.unsure, name: "Pat Fox"), FeedNames()) == "\u{2068}Pat Fox\u{2069}")
        // A name cannot reorder or break the sentence.
        #expect(title(item(Self.lost, name: "\u{202E}evil\u{2069}\n")) == "1 message to \u{2068}evil\u{2069} couldn't be delivered. Send it again if it still matters.")
    }

    /// (§8.3) The name is the item's, as it was when the message was dropped: a later name, or one learned later, does not change it.
    @Test func aRenamedConnectionKeepsTheItemsName() {
        for kind in [Self.lost, Self.unsure] {
            let named = item(kind, 2, name: "Pat Fox")
            #expect(title(named) == title(named, Self.sam))
            #expect(title(named, Self.sam).hasPrefix("2 messages to \u{2068}Pat Fox\u{2069} "))
            #expect(title(item(kind)) == title(item(kind), Self.sam))
            #expect(title(item(kind), Self.sam).contains(" to a connection "))
            // The item's details still say who that connection is now.
            #expect(FeedKinds.connectionName(named, Self.sam) == "\u{2068}Sam Lee\u{2069}")
        }
    }

    @Test func withoutANameItIsAConnection() {
        for name in [nil, "", "  ", "\u{202E}"] {
            #expect(title(item(Self.lost, name: name)) == "1 message to a connection couldn't be delivered. Send it again if it still matters.")
            #expect(title(item(Self.unsure, 2, name: name)) == "2 messages to a connection may not have been delivered: they were sent, but VettID couldn't confirm they arrived.")
        }
    }

    /// Only these two kinds carry a name (§10.9): on any other it is not used.
    @Test func anotherKindsNameIsNotUsed() {
        #expect(title(item("message.received", name: "Pat Fox")) == "New message from Removed connection")
    }

    @Test func wholeSentencesThatOpenTheChat() {
        for kind in FeedKinds.undelivered {
            #expect(FeedKinds.isKnown(kind) && FeedKinds.isSentence(kind), "\(kind)")
            #expect(FeedKinds.classify(kind) == .shown && !FeedKinds.isAsk(kind) && !FeedKinds.isHistoryOnly(kind), "\(kind)")
            #expect(FeedKinds.supporting(item(kind, 3), Self.sam) == nil, "the count is in the sentence")
            #expect(FeedKinds.target(item(kind)) == .conversation("c1"))
            #expect(FeedKinds.target(item(kind, connection: nil)) == .sheet)
        }
        #expect(!FeedKinds.isSentence("message.received"))
    }
}

// swiftlint:enable line_length
