import Foundation

/// The storage limit's six feed items (VAULT-MESSAGING 0.101.4 §7.5 "The member is told", §10.9), approved by the owner
/// on 2026-12-27, word for word. Where a sentence names the connection twice, the first name starts the sentence ("A
/// connection" when the name is not known) and the others are inside it ("a connection"). Mirrors vettid-android #530.
extension DataStrings {
    static var feedStorageWarning: String {
        String(
            localized: "data_feed_storage_warning",
            defaultValue: "Your vault is almost full. To make room, delete old conversations or remove connections you no longer use.",
            bundle: .module
        )
    }

    static var feedStorageFull: String {
        String(
            localized: "data_feed_storage_full",
            defaultValue: """
            Your vault is full. New messages can't be received until you delete old conversations or remove connections you \
            no longer use.
            """,
            bundle: .module
        )
    }

    static func feedStorageConversationWarning(_ start: String) -> String {
        String(
            localized: "data_feed_storage_conversation_warning",
            defaultValue: "\(start)'s conversation is almost at its limit. Delete it or some of its messages to make room.",
            bundle: .module
        )
    }

    static func feedStorageConversationFull(_ start: String, _ inside: String) -> String {
        String(
            localized: "data_feed_storage_conversation_full",
            defaultValue: """
            \(start)'s conversation has reached its limit. New messages from \(inside) can't be received until you delete \
            it or some of its messages. If that isn't enough, remove \(inside), or wait a few days.
            """,
            bundle: .module
        )
    }

    static var feedStorageConnectionRefused: String {
        String(
            localized: "data_feed_storage_connection_refused",
            defaultValue: """
            A new connection could not be added because your vault is full. Delete old conversations or remove connections \
            you no longer use.
            """,
            bundle: .module
        )
    }

    static func feedConnectionSuspendedStorage(_ inside: String) -> String {
        String(
            localized: "data_feed_connection_suspended_storage",
            defaultValue: """
            The connection with \(inside) is paused: your vault had no room to store their new key. Make room, remove \
            \(inside), then connect again.
            """,
            bundle: .module
        )
    }
}
