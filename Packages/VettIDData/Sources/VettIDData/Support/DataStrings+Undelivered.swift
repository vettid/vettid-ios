import Foundation

// VAULT-MESSAGING 0.101.4 §8.3 "The member's notice", §10.9: the owner-approved texts of messages not delivered or not
// confirmed (Ground Control #7711, #7861, #8099), word for word, under vettid-android's string names. The name is the
// connection's, in a bidi isolate, or "a connection".
extension DataStrings {
    static func feedNotDeliveredOne(_ name: String) -> String {
        String(
            localized: "data_feed_not_delivered_one",
            defaultValue: "1 message to \(name) couldn't be delivered. Send it again if it still matters.",
            bundle: .module
        )
    }

    static func feedNotDeliveredMany(_ count: Int, _ name: String) -> String {
        String(
            localized: "data_feed_not_delivered_many",
            defaultValue: "\(count) messages to \(name) couldn't be delivered. Send it again if it still matters.",
            bundle: .module
        )
    }

    static func feedDeliveryUnconfirmedOne(_ name: String) -> String {
        String(
            localized: "data_feed_delivery_unconfirmed_one",
            defaultValue: "A message to \(name) may not have been delivered: it was sent, but VettID couldn't confirm it arrived.",
            bundle: .module
        )
    }

    static func feedDeliveryUnconfirmedMany(_ count: Int, _ name: String) -> String {
        String(
            localized: "data_feed_delivery_unconfirmed_many",
            defaultValue: """
                \(count) messages to \(name) may not have been delivered: they were sent, \
                but VettID couldn't confirm they arrived.
                """,
            bundle: .module
        )
    }
}
