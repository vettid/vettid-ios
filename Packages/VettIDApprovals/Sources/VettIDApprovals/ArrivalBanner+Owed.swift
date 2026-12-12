import Foundation
import VettIDData

/// A batch the replay of a passed check named (VAULT-MESSAGING §10.4.1): its connection and the span of its asks'
/// `received_at` (``FeedManager/batchSpan(of:)``).
struct ReplayedBatch: Equatable, Sendable {
    var connectionID: String
    var span: Range<Date>
}

extension ArrivalBanner {
    /// A replay's banner delivered for a batch's item counts for every ask of that batch (IOS-PLAN 0.1.96 §4.12; chosen; not
    /// in the spec): an ask of the same connection and kind received within the batch's span. Where the span is not known,
    /// nothing is credited: an extra in-app banner rather than a lost one.
    func credited(_ e: PendingApproval) -> Bool {
        batches.contains { key, b in
            key != e.key && choices.isDelivered(key) && b.connectionID == e.connectionID
                && Self.kind(of: key) == Self.kind(of: e.key) && b.span.contains(e.receivedAt)
        }
    }

    /// An owed ask queued with no item (``waitingList(_:)``) takes its item once one names it.
    func fillItem(_ key: String?, _ itemID: String) {
        guard let i = due.firstIndex(where: { $0.arrival.key == key && $0.arrival.itemID.isEmpty }) else { return }
        var a = due[i].arrival
        a.itemID = itemID
        due[i] = Shown(arrival: a, text: due[i].text)
    }

    /// The kind part of an approvals key (`auth:` of `auth:a1`).
    private static func kind(of key: String) -> Substring { key.prefix { $0 != ":" } }
}
