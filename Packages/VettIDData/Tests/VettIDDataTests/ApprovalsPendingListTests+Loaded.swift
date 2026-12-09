import Foundation
import Testing
@testable import VettIDData
import VettIDDataTesting

/// Whether the open list is known (``ApprovalsRepository/listLoaded``): not until a read answered `pending.list` (or the
/// vault has none), and no longer once the approvals are dropped (a lock, a hold, a wipe).
extension ApprovalsPendingListTests {
    @Test func theListIsLoadedOnlyOnceReadSinceTheLastDrop() async throws {
        let m = manager()
        #expect(!m.listLoaded, "not read yet")
        ops.pendingError = FakeApprovalOps.error("retry")
        try? await m.refreshApprovals()
        #expect(!m.listLoaded, "pending.list failed")
        ops.pendingError = nil
        try await m.refreshApprovals()
        #expect(m.listLoaded)
        m.forgetOpenVault()
        #expect(!m.listLoaded, "dropped")
        try await m.refreshApprovals()
        #expect(m.listLoaded)
    }

    /// A read whose operations are refused before `pending.list` is read reports a failed read with its stamp, so that a
    /// replay barrier waiting on it comes down (IOS-PLAN 0.1.96 §4.12).
    @Test func aReadThatThrowsBeforePendingListIsReportedFailed() async {
        let connOps = connOps, now = now
        let c = ConnectionsManager(ops: { connOps }, now: { now })
        let m = ApprovalsManager(connections: c, ops: { throw VaultFailure(.network) }, now: { now })
        var reads: [ApprovalsManager.OpenAsksRead] = []
        m.onOpenAsksRead = { reads.append($0) }
        let stamp = m.readsBegun + 1
        await #expect(throws: VaultFailure.self) { try await m.refreshApprovals() }
        #expect(reads == [.failed(stamp: stamp)])
    }

    /// A read that merged reports that alone.
    @Test func aMergedReadIsReportedOnce() async throws {
        let m = manager()
        var reads: [ApprovalsManager.OpenAsksRead] = []
        m.onOpenAsksRead = { reads.append($0) }
        try await m.refreshApprovals()
        #expect(reads.count == 1 && reads.first.map { if case .merged = $0 { true } else { false } } == true, "\(reads)")
    }
}
