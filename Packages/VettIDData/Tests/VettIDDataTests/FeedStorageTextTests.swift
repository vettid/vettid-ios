import Foundation
import Testing
@testable import VettIDData
import VettIDVault

// The approved sentences are clearer on one line.
// swiftlint:disable line_length

/// VAULT-MESSAGING 0.101.4 §7.5 "The member is told", §10.9: the storage limit's six feed items. The texts are the owner's,
/// word for word (2026-12-27); the name is the connection's "First Last", bidi-isolated, as the other items name it ("A
/// connection" at the start of a sentence, "a connection" inside it, when it is not known). Mirrors vettid-android
/// `FeedStorageTextTest`.
@Suite struct FeedStorageTextTests {
    static let sam: FeedNames = {
        var c = ConnectionInfo(id: "c1", name: "", state: .active)
        c.firstName = "Sam"
        c.lastName = "Lee"
        return FeedNames(connections: ["c1": c])
    }()

    static let unnamed = FeedNames(connections: ["c1": ConnectionInfo(id: "c1", name: "", state: .active)])

    static func item(_ kind: String, _ ref: String?, _ c: String? = nil, priority: String = "normal") -> FeedItem {
        FeedItem(itemID: "i", seq: 1, kind: kind, at: "2026-12-27T12:00:00Z", status: "active", priority: priority, connectionID: c, ref: ref)
    }

    func title(_ i: FeedItem, _ names: FeedNames = FeedNames(), details: Bool = true) -> String { FeedKinds.title(i, names, details: details) }

    static let vaultKinds = [
        "storage.warning": "Your vault is almost full. To make room, delete old conversations or remove connections you no longer use.",
        "storage.full": "Your vault is full. New messages can't be received until you delete old conversations or remove connections you no longer use.",
        "storage.connection_refused": "A new connection could not be added because your vault is full. Delete old conversations or remove connections you no longer use.",
    ]

    @Test func theVaultsItemsWordForWordWhateverTheNames() {
        for (kind, text) in Self.vaultKinds {
            #expect(title(Self.item(kind, "vault")) == text, "\(kind)")
            #expect(title(Self.item(kind, "vault"), Self.sam, details: false) == text, "\(kind)")
            #expect(FeedKinds.supporting(Self.item(kind, "vault"), Self.sam) == nil, "\(kind)")
            #expect(FeedKinds.isKnown(kind) && FeedKinds.isSentence(kind) && FeedKinds.classify(kind) == .shown, "\(kind)")
            #expect(!FeedKinds.isHistoryOnly(kind) && !FeedKinds.isAsk(kind), "\(kind)")
            #expect(FeedKinds.target(Self.item(kind, "vault")) == .connections, "\(kind)")
        }
    }

    @Test func conversationWarningWordForWord() {
        let i = Self.item("storage.conversation_warning", "c1", "c1")
        #expect(title(i, Self.sam) == "\u{2068}Sam Lee\u{2069}'s conversation is almost at its limit. Delete it or some of its messages to make room.")
        #expect(title(i, Self.unnamed) == "A connection's conversation is almost at its limit. Delete it or some of its messages to make room.")
        // The connection is gone: not in the list.
        #expect(title(i) == "A connection's conversation is almost at its limit. Delete it or some of its messages to make room.")
        #expect(FeedKinds.target(i) == .conversation("c1"))
        #expect(FeedKinds.target(Self.item("storage.conversation_warning", "c1")) == .sheet)
    }

    @Test func conversationFullWordForWord() {
        let i = Self.item("storage.conversation_full", "c1", "c1")
        #expect(title(i, Self.sam) == "\u{2068}Sam Lee\u{2069}'s conversation has reached its limit. New messages from \u{2068}Sam Lee\u{2069} can't be received until you delete it or some of its messages. If that isn't enough, remove \u{2068}Sam Lee\u{2069}, or wait a few days.")
        #expect(title(i, Self.unnamed) == "A connection's conversation has reached its limit. New messages from a connection can't be received until you delete it or some of its messages. If that isn't enough, remove a connection, or wait a few days.")
        #expect(FeedKinds.target(i) == .conversation("c1"))
        #expect(FeedKinds.target(Self.item("storage.conversation_full", "c1")) == .sheet)
    }

    @Test func suspendedStorageWordForWord() {
        let i = Self.item("connection.suspended_storage", "storage", "c1", priority: "high")
        #expect(title(i, Self.sam) == "The connection with \u{2068}Sam Lee\u{2069} is paused: your vault had no room to store their new key. Make room, remove \u{2068}Sam Lee\u{2069}, then connect again.")
        #expect(title(i, Self.unnamed) == "The connection with a connection is paused: your vault had no room to store their new key. Make room, remove a connection, then connect again.")
        #expect(FeedKinds.important(i))
        #expect(FeedKinds.target(i) == .connection("c1"))
        #expect(FeedKinds.target(Self.item("connection.suspended_storage", "storage", priority: "high")) == .sheet)
    }

    @Test func theNameCannotReorderTheSentence() {
        var evil = ConnectionInfo(id: "c1", name: "", state: .active)
        evil.firstName = "\u{202E}evil"
        evil.lastName = "x"
        let t = title(Self.item("storage.conversation_warning", "c1", "c1"), FeedNames(connections: ["c1": evil]))
        #expect(t.hasPrefix("\u{2068}"))
        #expect(t.hasSuffix("\u{2069}'s conversation is almost at its limit. Delete it or some of its messages to make room."))
    }

    /// A whole sentence stands alone: none of the six gets a second line, with or without its connection's name.
    @Test func noStorageItemHasASecondLine() {
        for kind in FeedKinds.storage {
            for names in [Self.sam, Self.unnamed, FeedNames()] { #expect(FeedKinds.supporting(Self.item(kind, "c1", "c1"), names) == nil, "\(kind)") }
        }
    }

    @Test func unknownKindsAreUnchangedAndNotStorage() {
        #expect(title(Self.item("storage.other", nil)) == "Activity: storage.other")
        #expect(!FeedKinds.isSentence("storage.other") && !FeedKinds.isKnown("storage.other"))
        #expect(FeedKinds.classify("storage.other") == .unknown)
        #expect(FeedKinds.target(Self.item("storage.other", "vault")) == .sheet)
        #expect(FeedKinds.target(Self.item("connection.added", nil, "c1")) == .connection("c1"))
        #expect(FeedKinds.storage.count == 6)
    }
}

// swiftlint:enable line_length
