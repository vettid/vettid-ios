import Foundation
import Testing
import VettIDData
import VettIDVault
@testable import VettIDNotify

// The approved sentences are clearer on one line.
// swiftlint:disable line_length

/// VAULT-MESSAGING 0.101.4 §7.5: the storage limit's items notify on Vault activity; the owner's whole sentence is the
/// notification's text (a title shows one line), under "New activity in VettID". With "Nothing" only the plain title shows.
/// Mirrors vettid-android `StorageNotificationTest`.
@Suite struct StorageNotificationTests {
    static let names: FeedNames = {
        var sam = ConnectionInfo(id: "c1", name: "", state: .active)
        sam.firstName = "Sam"
        sam.lastName = "Lee"
        return FeedNames(connections: ["c1": sam])
    }()

    static let item = FeedItem(
        itemID: "i", seq: 1, kind: "storage.conversation_full", at: "2026-12-27T12:00:00Z", status: "active", priority: "normal",
        connectionID: "c1", ref: "c1"
    )

    static let full = "\u{2068}Sam Lee\u{2069}'s conversation has reached its limit. New messages from \u{2068}Sam Lee\u{2069} can't be received until you delete it or some of its messages. If that isn't enough, remove \u{2068}Sam Lee\u{2069}, or wait a few days."

    @Test(arguments: [NotificationPreviews.names, .namesAndText])
    func theWholeSentenceIsTheText(_ previews: NotificationPreviews) {
        let n = NotificationContent.of(Self.item, category: .activity, previews: previews, names: Self.names)
        #expect(n.title == "New activity in VettID")
        #expect(n.body == Self.full)
        #expect(n.names)
        #expect(n.publicTitle == "New activity in VettID")
    }

    @Test func aVaultItemCarriesItsSentenceWithoutAName() {
        var vault = Self.item
        vault.kind = "storage.full"
        vault.connectionID = nil
        vault.ref = "vault"
        let n = NotificationContent.of(vault, category: .activity, previews: .names, names: Self.names)
        #expect(n.body == "Your vault is full. New messages can't be received until you delete old conversations or remove connections you no longer use.")
    }

    @Test func nothingShowsOnlyThePlainTitle() {
        let n = NotificationContent.of(Self.item, category: .activity, previews: .nothing, names: Self.names)
        #expect(n.title == "New activity in VettID")
        #expect(n.body == nil)
    }

    @Test func otherKindsKeepTheirTitle() {
        var added = Self.item
        added.kind = "connection.added"
        let n = NotificationContent.of(added, category: .activity, previews: .names, names: Self.names)
        #expect(n.title == "You are now connected with \u{2068}Sam Lee\u{2069}")
        #expect(n.body == nil)
    }
}

// swiftlint:enable line_length
