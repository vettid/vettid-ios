import Foundation
import Testing
@testable import VettIDData
import VettIDDataTesting
import VettIDTesting
@testable import VettIDVault

/// A background wait that begins its body after the transfer's settlement ended (§11.14.10 rule 5): it finds no stored start
/// and an unpaired device, waits for nothing, and tells how the transfer ended if that is known.
extension VaultManagerTransferInTests {
    /// The transfer over (dropped, as a settlement does), then a background wait started for a stored start that the settlement
    /// clears before the wait's body runs: all in one step of the main actor after the drop.
    private func lateWait(lastEnd: TransferEnd?) async throws {
        let device = try #require(m.session?.device)
        await m.dropTransfer(device)
        m.writeUnknownStart()
        m.waitForTransferInBackground()
        try m.record.update(since: m.record.generation) { $0.transferStartedMs = nil }
        m.moveFlags.book.lastEnd = lastEnd
    }

    /// Nothing ended it in a way that is known: nothing is waited for 11 minutes, and nothing is told.
    @Test func aLateBackgroundWaitWithNoEndWaitsForNothingAndTellsNothing() async throws {
        defer { phone.close() }
        _ = try await scanned()
        m.moveFlags.book.transferWaiter?.cancel()
        m.moveFlags.book.transferWaiter = nil
        #expect(await eventually { m.moveFlags.book.waitingIn == 0 }, "the earlier wait ended")
        let before = phone.deadlinePauses.lengths.count
        try await lateWait(lastEnd: nil)
        #expect(m.moveFlags.book.transferWaiter != nil)
        #expect(await eventually { m.moveFlags.book.transferWaiter == nil }, "ended without waiting")
        #expect(phone.deadlinePauses.lengths.count == before, "no wait for the deadline: \(phone.deadlinePauses.lengths)")
        #expect(m.transferEnd == nil, "no \"timed out\"")
    }

    /// The end the settlement reached is told, as when the wait had been in time.
    @Test(arguments: [TransferEnd.declined, .timedOut, .stopped])
    func aLateBackgroundWaitTellsTheEndTheSettlementReached(end: TransferEnd) async throws {
        defer { phone.close() }
        _ = try await scanned()
        m.moveFlags.book.transferWaiter?.cancel()
        m.moveFlags.book.transferWaiter = nil
        #expect(await eventually { m.moveFlags.book.waitingIn == 0 }, "the earlier wait ended")
        let before = phone.deadlinePauses.lengths.count
        try await lateWait(lastEnd: end)
        #expect(await eventually { m.transferEnd == end }, "\(String(describing: m.transferEnd))")
        #expect(phone.deadlinePauses.lengths.count == before, "no wait for the deadline")
        #expect(m.moveFlags.book.lastEnd == nil, "told once")
    }

    /// A new transfer forgets the last end.
    @Test func aNewTransferForgetsTheLastEnd() async throws {
        defer { phone.close() }
        m.moveFlags.book.lastEnd = .declined
        _ = try await scanned()
        #expect(m.moveFlags.book.lastEnd == nil)
    }

    /// End to end: the move screen went away with the onboarding while the real settlement window ran, and the old phone
    /// rejected the transfer in it; a background wait that begins after that is told the rejection, not "timed out".
    @Test func aRejectionInTheRealWindowIsToldToAWaitThatBeginsAfterIt() async throws {
        defer { phone.close() }
        _ = try await scanned()
        phone.clockAhead = 600
        await suspendCollector()
        phone.windowPauses.holding = true
        let screen = Task { try await m.awaitTransferIn() }
        #expect(await deadlineWaiting())
        phone.clockAhead = 700
        phone.deadlinePauses.release()
        #expect(await eventually { !phone.windowPauses.lengths.isEmpty }, "the window runs")
        screen.cancel() // the screen goes with the onboarding: the settlement is the manager's, and goes on
        service.rejectTransferIn()
        #expect(await eventually(within: .seconds(30)) { m.record.value.transferStartedMs == nil && m.moveFlags.book.settling == nil })
        phone.windowPauses.release()
        _ = try? await screen.value
        #expect(m.moveFlags.book.lastEnd == .declined, "\(String(describing: m.moveFlags.book.lastEnd))")
        m.transferEnd = nil
        let before = phone.deadlinePauses.lengths.count
        // A background wait started for a stored start that the settlement clears before its body runs.
        m.writeUnknownStart()
        m.waitForTransferInBackground()
        try m.record.update(since: m.record.generation) { $0.transferStartedMs = nil }
        #expect(await eventually { m.transferEnd == .declined }, "\(String(describing: m.transferEnd))")
        #expect(phone.deadlinePauses.lengths.count == before, "no 11 minutes")
    }

    /// A rejection that reaches the screen's wait before the deadline (not through the settlement window) is also the end
    /// that a background wait beginning after it tells, once.
    @Test func aRejectionBeforeTheDeadlineIsToldToAWaitThatBeginsAfterIt() async throws {
        defer { phone.close() }
        _ = try await scanned()
        let screen = Task { try await m.awaitTransferIn() }
        #expect(await deadlineWaiting())
        service.rejectTransferIn()
        let failure = await vaultFailure { _ = try await screen.value }
        #expect(failure?.kind == .rejected && m.record.value.transferStartedMs == nil)
        #expect(m.moveFlags.book.lastEnd == .declined, "\(String(describing: m.moveFlags.book.lastEnd))")
        m.writeUnknownStart()
        m.waitForTransferInBackground()
        try m.record.update(since: m.record.generation) { $0.transferStartedMs = nil }
        #expect(await eventually { m.transferEnd == .declined }, "\(String(describing: m.transferEnd))")
        #expect(m.moveFlags.book.lastEnd == nil, "told once")
    }
}
