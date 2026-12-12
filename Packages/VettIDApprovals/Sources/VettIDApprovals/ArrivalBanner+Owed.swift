import Foundation
import VettIDData

extension ArrivalBanner {
    /// Whether [e] waits for a replay the release check holds (IOS-PLAN 0.1.96 §4.12): its own, or its connection's, whose
    /// batch item may cover it (VAULT-MESSAGING §10.4.1).
    func isHeld(_ e: PendingApproval) -> Bool {
        if held.keys.contains(e.key) { return true }
        guard let c = e.connectionID, held.connections.contains(c) else { return false }
        return ApprovalArrivals.batchKinds.contains { e.key.hasPrefix($0) }
    }

    /// An owed ask queued with no item (``waitingList(_:)``) takes its item once one names it.
    func fillItem(_ key: String?, _ itemID: String) {
        guard let i = due.firstIndex(where: { $0.arrival.key == key && $0.arrival.itemID.isEmpty }) else { return }
        var a = due[i].arrival
        a.itemID = itemID
        due[i] = Shown(arrival: a, text: due[i].text)
    }
}
