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
}
