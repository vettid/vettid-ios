import Foundation
import Testing
@testable import VettIDData
import VettIDDataTesting
import VettIDTesting
@testable import VettIDVault

/// A background wait that begins its body after the transfer's settlement ended (§11.14.10 rule 5): it finds no stored start,
/// an unpaired device and nothing pinned, waits for nothing, and tells how the transfer ended if that is known and nobody
/// told it.
extension VaultManagerTransferInTests {
    /// The transfer over (dropped, as a settlement does), then a background wait started for a stored start that the settlement
    /// clears before the wait's body runs: all in one step of the main actor after the drop. [end] is kept for the start the
    /// wait was started for, moved by [offset].
    private func lateWait(_ end: TransferEnd?, offset: Int64 = 0) async throws {
        await m.dropTransfer(try #require(m.session?.device))
        m.writeUnknownStart()
        let started = try #require(m.record.value.transferStartedMs)
        m.waitForTransferInBackground()
        try m.record.update(since: m.record.generation) { $0.transferStartedMs = nil }
        m.moveFlags.book.lastEnd = end.map { EndedTransfer(end: $0, start: started + offset) }
    }

    /// A wait for [started] again, as the settlement ends before its body runs.
    private func lateWaitAgain(for started: Int64) throws {
        try m.record.update(since: m.record.generation) { $0.transferStartedMs = started }
        m.waitForTransferInBackground()
        try m.record.update(since: m.record.generation) { $0.transferStartedMs = nil }
    }

    private func scannedAndIdle() async throws {
        _ = try await scanned()
        m.moveFlags.book.transferWaiter?.cancel()
        m.moveFlags.book.transferWaiter = nil
        #expect(await eventually { m.moveFlags.book.waitingIn == 0 }, "the earlier wait ended")
    }

    /// Nothing ended it in a way that is known: nothing is waited for 11 minutes, and nothing is told.
    @Test func aLateBackgroundWaitWithNoEndWaitsForNothingAndTellsNothing() async throws {
        defer { phone.close() }
        try await scannedAndIdle()
        let before = phone.deadlinePauses.lengths.count
        try await lateWait(nil)
        #expect(m.moveFlags.book.transferWaiter != nil)
        #expect(await eventually { m.moveFlags.book.transferWaiter == nil }, "ended without waiting")
        #expect(phone.deadlinePauses.lengths.count == before, "no wait for the deadline: \(phone.deadlinePauses.lengths)")
        #expect(m.transferEnd == nil, "no \"timed out\"")
    }

    /// The end the settlement reached is told, as when the wait had been in time.
    @Test(arguments: [TransferEnd.declined, .timedOut, .stopped])
    func aLateBackgroundWaitTellsTheEndTheSettlementReached(end: TransferEnd) async throws {
        defer { phone.close() }
        try await scannedAndIdle()
        let before = phone.deadlinePauses.lengths.count
        try await lateWait(end)
        #expect(await eventually { m.transferEnd == end }, "\(String(describing: m.transferEnd))")
        #expect(phone.deadlinePauses.lengths.count == before, "no wait for the deadline")
        #expect(m.moveFlags.book.lastEnd == nil, "told once")
    }

    /// The end of another transfer (another start) is not this wait's: nothing is told, and it is forgotten.
    @Test func aLateBackgroundWaitDoesNotTellAnotherTransfersEnd() async throws {
        defer { phone.close() }
        try await scannedAndIdle()
        try await lateWait(.declined, offset: 1)
        #expect(await eventually { m.moveFlags.book.transferWaiter == nil }, "ended")
        #expect(m.transferEnd == nil && m.moveFlags.book.lastEnd == nil)
    }

    /// A new transfer forgets the last end.
    @Test func aNewTransferForgetsTheLastEnd() async throws {
        defer { phone.close() }
        m.moveFlags.book.lastEnd = EndedTransfer(end: .declined, start: 1)
        _ = try await scanned()
        #expect(m.moveFlags.book.lastEnd == nil)
    }

    /// A late wait that was cancelled told nothing: the end is left for the next wait for that start.
    @Test func aCancelledLateWaitLeavesTheEndForTheNext() async throws {
        defer { phone.close() }
        try await scannedAndIdle()
        try await lateWait(.declined)
        let kept = try #require(m.moveFlags.book.lastEnd)
        let waiter = try #require(m.moveFlags.book.transferWaiter)
        waiter.cancel()
        await waiter.value
        #expect(m.moveFlags.book.lastEnd == kept && m.transferEnd == nil, "left: \(String(describing: m.moveFlags.book.lastEnd))")
        m.moveFlags.book.transferWaiter = nil
        try lateWaitAgain(for: kept.start)
        #expect(await eventually { m.transferEnd == .declined }, "\(String(describing: m.transferEnd))")
        #expect(m.moveFlags.book.lastEnd == nil)
    }

    /// End to end: the move screen went away with the onboarding while the real settlement window ran; the window ends in a
    /// rejection or with nothing, and a background wait that begins after it tells that end.
    @Test(arguments: [true, false])
    func aRealWindowsEndIsToldToAWaitThatBeginsAfterIt(rejected: Bool) async throws {
        defer { phone.close() }
        _ = try await scanned()
        let started = try #require(m.record.value.transferStartedMs)
        phone.clockAhead = 600
        await suspendCollector()
        phone.windowPauses.holding = true
        let screen = Task { try await m.awaitTransferIn() }
        #expect(await deadlineWaiting())
        phone.clockAhead = 700
        phone.deadlinePauses.release()
        #expect(await eventually { !phone.windowPauses.lengths.isEmpty }, "the window runs")
        screen.cancel() // the screen goes with the onboarding: the settlement is the manager's, and goes on
        if rejected { service.rejectTransferIn() }
        phone.windowPauses.release()
        #expect(await eventually(within: .seconds(30)) { m.record.value.transferStartedMs == nil && m.moveFlags.book.settling == nil })
        _ = try? await screen.value
        let end: TransferEnd = rejected ? .declined : .timedOut
        #expect(m.moveFlags.book.lastEnd == EndedTransfer(end: end, start: started), "\(String(describing: m.moveFlags.book.lastEnd))")
        m.transferEnd = nil
        let before = phone.deadlinePauses.lengths.count
        try lateWaitAgain(for: started)
        #expect(await eventually { m.transferEnd == end }, "\(String(describing: m.transferEnd))")
        #expect(phone.deadlinePauses.lengths.count == before, "no 11 minutes")
    }

    /// A rejection that reaches a wait before the deadline (not through the settlement window) is kept for a late wait too.
    @Test func aRejectionBeforeTheDeadlineIsKeptForALateWait() async throws {
        defer { phone.close() }
        _ = try await scanned()
        let started = try #require(m.record.value.transferStartedMs)
        let waiting = Task { try await m.awaitTransferInWaiting() }
        #expect(await deadlineWaiting())
        service.rejectTransferIn()
        let failure = await vaultFailure { _ = try await waiting.value }
        #expect(failure?.kind == .rejected && m.record.value.transferStartedMs == nil)
        #expect(m.moveFlags.book.lastEnd == EndedTransfer(end: .declined, start: started))
        try lateWaitAgain(for: started)
        #expect(await eventually { m.transferEnd == .declined }, "\(String(describing: m.transferEnd))")
        #expect(m.moveFlags.book.lastEnd == nil, "told once")
    }

    /// The screen's wait that was told the rejection has told it: a later wait tells nothing.
    @Test func aRejectionTheScreenToldIsNotToldAgain() async throws {
        defer { phone.close() }
        _ = try await scanned()
        let started = try #require(m.record.value.transferStartedMs)
        let screen = Task { try await m.awaitTransferIn() }
        #expect(await deadlineWaiting())
        service.rejectTransferIn()
        let failure = await vaultFailure { _ = try await screen.value }
        #expect(failure?.kind == .rejected && m.moveFlags.book.lastEnd == nil, "\(String(describing: m.moveFlags.book.lastEnd))")
        try lateWaitAgain(for: started)
        #expect(await eventually { m.moveFlags.book.transferWaiter == nil }, "ended")
        #expect(m.transferEnd == nil, "not told again")
    }

    /// The in-time background wait that told the rejection has told it: nothing is kept.
    @Test func aRejectionTheBackgroundToldIsNotKept() async throws {
        defer { phone.close() }
        _ = try await scanned()
        m.waitForTransferInBackground()
        service.rejectTransferIn()
        #expect(await eventually { m.transferEnd == .declined }, "\(String(describing: m.transferEnd))")
        #expect(m.moveFlags.book.lastEnd == nil)
    }

    /// A wipe or a sign-out forgets the kept end, and so does the adoption of a pin without a start.
    @Test func aWipeAndAnAdoptionForgetTheKeptEnd() async throws {
        defer { phone.close() }
        _ = try await scanned()
        let d = try #require(m.session?.device)
        try m.record.update(since: m.record.generation) { $0.transferStartedMs = nil }
        m.moveFlags.book.transferWaiter?.cancel()
        m.moveFlags.book.transferWaiter = nil
        m.moveFlags.book.lastEnd = EndedTransfer(end: .declined, start: 1)
        #expect(await m.adoptPinWithoutStart(d))
        #expect(m.moveFlags.book.lastEnd == nil, "adopted")
        m.moveFlags.book.transferWaiter?.cancel()
        m.moveFlags.book.lastEnd = EndedTransfer(end: .declined, start: 1)
        await m.forgetEveryDevice()
        #expect(m.moveFlags.book.lastEnd == nil, "forgotten")
    }

    // MARK: - Ends that are not kept, and ends that are told

    /// A wipe during a settlement clears the kept end, and the settlement's own end is not noted after it.
    @Test(arguments: [false, true])
    func aWipeDuringASettlementLeavesNoNotedEnd(real: Bool) async throws {
        defer { phone.close() }
        _ = try await scanned()
        phone.clockAhead = 600
        await suspendCollector()
        phone.windowPauses.holding = true
        let screen = Task { try await m.awaitTransferInWaiting() }
        #expect(await deadlineWaiting())
        phone.clockAhead = 700
        phone.deadlinePauses.release()
        #expect(await eventually { !phone.windowPauses.lengths.isEmpty }, "the window runs")
        if real {
            await m.wipeThisPhone()
        } else {
            // What a wipe does first (``VaultManager/detachForWipe()``).
            m.moveFlags.book.sessionEnds += 1
            m.moveFlags.book.lastEnd = nil
        }
        phone.windowPauses.release()
        #expect(await eventually(within: .seconds(30)) { m.moveFlags.book.settling == nil })
        _ = try? await screen.value
        #expect(m.moveFlags.book.lastEnd == nil, "\(String(describing: m.moveFlags.book.lastEnd))")
    }

    /// A malformed `device.paired` is the end "stopped" for its start, kept for a background wait that begins after it.
    @Test func aMalformedAnswerIsKeptAsStoppedForALateWait() async throws {
        defer { phone.close() }
        service.transferWithoutUserGuid = true
        _ = try await m.transferIn(code: try code())
        let started = try #require(m.record.value.transferStartedMs)
        m.moveFlags.book.transferWaiter?.cancel()
        m.moveFlags.book.transferWaiter = nil
        service.approveTransferIn()
        let error = await vaultFailure { _ = try await m.awaitTransferInWaiting() }
        #expect(error?.code == VaultManager.codeTransferSessionEnded, "\(String(describing: error))")
        #expect(m.moveFlags.book.lastEnd == EndedTransfer(end: .stopped, start: started))
        try lateWaitAgain(for: started)
        #expect(await eventually { m.transferEnd == .stopped }, "\(String(describing: m.transferEnd))")
    }

    /// The transfer ends in the moments between the wait's first check and the settlement at its deadline: no window runs and
    /// nothing is told as "timed out" (the wait is over, nothing is waited for).
    @Test func aTransferThatEndedBeforeTheDeadlinesSettlementIsNotTimedOut() async throws {
        defer { phone.close() }
        _ = try await scanned()
        m.moveFlags.book.transferWaiter?.cancel()
        m.moveFlags.book.transferWaiter = nil
        #expect(await eventually { m.moveFlags.book.waitingIn == 0 }, "the earlier wait ended")
        let before = phone.deadlinePauses.lengths.count
        let waiting = Task { try await m.awaitTransferInWaiting(background: true) }
        #expect(await deadlineWaiting(before + 1))
        await m.dropTransfer(try #require(m.session?.device))
        phone.clockAhead = 700
        phone.deadlinePauses.release()
        let failure = await vaultFailure { _ = try await waiting.value }
        #expect(failure?.code == VaultManager.codeTransferNothingWaiting, "\(String(describing: failure))")
        #expect(m.moveFlags.book.lastEnd?.end != .timedOut && phone.windowPauses.lengths.isEmpty, "no window")
    }

    /// A rejection that arrives while the screen hands its wait over (the background's request is deferred behind it, and
    /// the start is cleared before the screen's wait ends) is still told by the background's wait.
    @Test func aRejectionDuringTheHandOverIsToldToTheBackgroundWait() async throws {
        defer { phone.close() }
        _ = try await scanned()
        let started = try #require(m.record.value.transferStartedMs)
        m.moveFlags.book.transferWaiter?.cancel()
        m.moveFlags.book.transferWaiter = nil
        m.moveFlags.book.screenWaits += 1
        m.waitForTransferInBackground() // deferred behind the screen's wait
        #expect(m.moveFlags.book.transferWaiter == nil && m.moveFlags.book.backgroundAfterScreen == false)
        await m.dropTransfer(try #require(m.session?.device)) // the rejection's drop clears the start
        m.moveFlags.book.lastEnd = EndedTransfer(end: .declined, start: started)
        m.moveFlags.book.screenWaits -= 1
        m.startBackgroundAfterScreen()
        #expect(await eventually { m.transferEnd == .declined }, "\(String(describing: m.transferEnd))")
        #expect(m.moveFlags.book.lastEnd == nil && m.moveFlags.book.backgroundAfterScreenStart == nil)
    }

    /// A rejection that ended the screen's wait (the start cleared, its end kept) while the screen is still going (its reread):
    /// a background wait asked for then is deferred for the kept end's start, and tells it once the screen's wait is over.
    @Test func aRejectionBeforeTheScreenLeavesIsToldToTheBackgroundWait() async throws {
        defer { phone.close() }
        _ = try await scanned()
        m.moveFlags.book.transferWaiter?.cancel()
        m.moveFlags.book.transferWaiter = nil
        m.moveFlags.book.screenWaits += 1 // the screen's wait is still going
        let waiting = Task { try await m.awaitTransferInWaiting() }
        #expect(await deadlineWaiting())
        service.rejectTransferIn()
        let failure = await vaultFailure { _ = try await waiting.value }
        #expect(failure?.kind == .rejected && m.record.value.transferStartedMs == nil)
        #expect(m.moveFlags.book.lastEnd?.end == .declined)
        m.waitForTransferInBackground() // the screen leaves now: nothing stored, the kept end's start is used
        #expect(m.moveFlags.book.transferWaiter == nil && m.moveFlags.book.backgroundAfterScreen == false)
        m.moveFlags.book.screenWaits -= 1
        m.startBackgroundAfterScreen()
        #expect(await eventually { m.transferEnd == .declined }, "\(String(describing: m.transferEnd))")
    }

    /// A newer start stored by the time the screen's wait ends wins over the start captured when the request was deferred.
    @Test func aNewerStoredStartWinsOverTheDeferredOne() async throws {
        defer { phone.close() }
        _ = try await scanned()
        let x = try #require(m.record.value.transferStartedMs)
        m.moveFlags.book.transferWaiter?.cancel()
        m.moveFlags.book.transferWaiter = nil
        m.moveFlags.book.screenWaits += 1
        m.waitForTransferInBackground()
        #expect(m.moveFlags.book.backgroundAfterScreenStart == x)
        await m.dropTransfer(try #require(m.session?.device))
        try m.record.update(since: m.record.generation) { $0.transferStartedMs = x + 1 }
        m.moveFlags.book.lastEnd = EndedTransfer(end: .declined, start: x + 1)
        m.moveFlags.book.screenWaits -= 1
        m.startBackgroundAfterScreen()
        try m.record.update(since: m.record.generation) { $0.transferStartedMs = nil } // over before its body runs
        #expect(await eventually { m.transferEnd == .declined }, "\(String(describing: m.transferEnd))")
    }

    /// A rejection that reaches the wait after a wipe cleared the kept end does not note it again.
    @Test func aRejectionAfterAWipeIsNotNoted() async throws {
        defer { phone.close() }
        _ = try await scanned()
        let waiting = Task { try await m.awaitTransferInWaiting() }
        #expect(await deadlineWaiting())
        m.moveFlags.book.sessionEnds += 1 // what a wipe does first
        service.rejectTransferIn()
        _ = await vaultFailure { _ = try await waiting.value }
        #expect(m.moveFlags.book.lastEnd == nil, "\(String(describing: m.moveFlags.book.lastEnd))")
    }

    // MARK: - A wipe and the deferred background wait

    /// What a phone that has just been erased holds: no session, no file.
    private func expectNothingOpened(_ comment: String) throws {
        #expect(m.session == nil, "no session: \(comment)")
        #expect(try FileManager.default.contentsOfDirectory(atPath: phone.directory.path).isEmpty, "no file: \(comment)")
    }

    /// A background wait deferred behind the screen's, then a wipe that completes before the screen's wait ends: the wait is
    /// forgotten and never starts, so no session is opened on the erased phone (no keys, no device file, no mailbox).
    @Test func aWipeWhileTheBackgroundWaitIsDeferredStartsNoSession() async throws {
        defer { phone.close() }
        _ = try await scanned()
        m.moveFlags.book.transferWaiter?.cancel()
        m.moveFlags.book.transferWaiter = nil
        m.moveFlags.book.screenWaits += 1
        m.waitForTransferInBackground()
        #expect(m.moveFlags.book.backgroundAfterScreen == false)
        await m.wipeThisPhone()
        #expect(m.moveFlags.book.backgroundAfterScreen == nil && m.moveFlags.book.backgroundAfterScreenStart == nil, "forgotten")
        m.moveFlags.book.screenWaits -= 1
        m.startBackgroundAfterScreen()
        #expect(m.moveFlags.book.transferWaiter == nil, "no wait started")
        try? await Task.sleep(for: .milliseconds(200))
        try expectNothingOpened("after a completed wipe")
    }

    /// The request that is still held, but whose session count moved (a wipe's own count, with nothing else cleared), does
    /// not start either.
    @Test func aDeferredWaitFromBeforeAWipeDoesNotStart() async throws {
        defer { phone.close() }
        _ = try await scanned()
        m.moveFlags.book.transferWaiter?.cancel()
        m.moveFlags.book.transferWaiter = nil
        m.moveFlags.book.screenWaits += 1
        m.waitForTransferInBackground()
        #expect(m.moveFlags.book.backgroundAfterScreen == false)
        m.moveFlags.book.sessionEnds += 1 // what a wipe does, nothing else
        m.moveFlags.book.screenWaits -= 1
        m.startBackgroundAfterScreen()
        #expect(m.moveFlags.book.transferWaiter == nil, "no wait started")
        #expect(m.moveFlags.book.backgroundAfterScreen == nil, "the request is spent")
    }

    /// A wipe whose marker cannot be written never reaches its erase: the deferred wait is cleared by its first step, and
    /// does not start once the screen's wait ends, nor after "Try again" has finished the wipe.
    @Test func aWipeWhoseMarkerCannotBeWrittenClearsTheDeferredWait() async throws {
        defer { phone.close() }
        _ = try await scanned()
        m.moveFlags.book.transferWaiter?.cancel()
        m.moveFlags.book.transferWaiter = nil
        m.moveFlags.book.screenWaits += 1
        m.waitForTransferInBackground()
        // A directory where the marker goes: it cannot be created.
        try FileManager.default.createDirectory(at: phone.wipeTargets.marker, withIntermediateDirectories: true)
        try await m.eraseThisPhone()
        #expect(m.phase == .unreachable(.eraseFailed, longUnreachable: false))
        #expect(m.moveFlags.book.backgroundAfterScreen == nil && m.moveFlags.book.backgroundAfterScreenStart == nil, "forgotten")
        try FileManager.default.removeItem(at: phone.wipeTargets.marker)
        try await m.refresh() // "Try again": the wipe finishes
        m.moveFlags.book.screenWaits -= 1
        m.startBackgroundAfterScreen()
        #expect(m.moveFlags.book.transferWaiter == nil, "no wait started")
        try? await Task.sleep(for: .milliseconds(200))
        try expectNothingOpened("after the wipe that could not mark")
    }

    // MARK: - The hand-over through the real path

    /// The screen's ``VaultManager/awaitTransferIn()`` handed over (cancelled) while the background's wait is asked for: it is
    /// deferred, the screen's own cancellation and its defers start it, and the rejection that follows is told once, by it.
    @Test func aRejectionAfterTheRealHandOverIsToldByTheBackgroundWait() async throws {
        defer { phone.close() }
        _ = try await scanned()
        let screen = Task { try await m.awaitTransferIn() }
        #expect(await eventually { m.moveFlags.book.screenWaits == 1 })
        #expect(await deadlineWaiting())
        m.waitForTransferInBackground() // the screen leaves: deferred behind its wait
        #expect(m.moveFlags.book.transferWaiter == nil && m.moveFlags.book.backgroundAfterScreen == false)
        screen.cancel()
        service.rejectTransferIn()
        _ = try? await screen.value
        #expect(m.moveFlags.book.screenWaits == 0)
        #expect(await eventually { m.transferEnd == .declined }, "\(String(describing: m.transferEnd))")
        #expect(await eventually { m.moveFlags.book.transferWaiter == nil })
        #expect(m.moveFlags.book.lastEnd == nil && m.moveFlags.book.backgroundAfterScreenStart == nil)
    }

    /// The screen's own wait ends with the rejection (it tells it by throwing it): the deferred background wait then starts
    /// for nothing, and the end is not told again.
    @Test func aRejectionTheRealScreenWaitToldIsNotToldAgainByTheDeferredWait() async throws {
        defer { phone.close() }
        _ = try await scanned()
        let screen = Task { try await m.awaitTransferIn() }
        #expect(await eventually { m.moveFlags.book.screenWaits == 1 })
        #expect(await deadlineWaiting())
        m.waitForTransferInBackground()
        #expect(m.moveFlags.book.backgroundAfterScreen == false)
        service.rejectTransferIn()
        let failure = await vaultFailure { _ = try await screen.value }
        #expect(failure?.kind == .rejected, "\(String(describing: failure))")
        #expect(m.moveFlags.book.screenWaits == 0 && m.moveFlags.book.lastEnd == nil)
        try? await Task.sleep(for: .milliseconds(200))
        #expect(m.transferEnd == nil, "\(String(describing: m.transferEnd))")
        #expect(m.moveFlags.book.transferWaiter == nil, "no second wait")
    }

    /// The screen's wait ended with the transfer gone and nothing kept to tell: the deferred wait opens no session.
    @Test func aDeferredWaitWithNothingToWaitForOrTellOpensNoSession() async throws {
        defer { phone.close() }
        _ = try await scanned()
        m.moveFlags.book.transferWaiter?.cancel()
        m.moveFlags.book.transferWaiter = nil
        m.moveFlags.book.screenWaits += 1
        m.waitForTransferInBackground()
        await m.dropTransfer(try #require(m.session?.device))
        #expect(m.record.value.transferStartedMs == nil && m.moveFlags.book.lastEnd == nil)
        m.moveFlags.book.screenWaits -= 1
        m.moveFlags.book.transferSession = nil
        let requests = service.requestsSeen.count
        m.startBackgroundAfterScreen()
        #expect(m.moveFlags.book.transferWaiter == nil, "no wait started")
        try? await Task.sleep(for: .milliseconds(200))
        #expect(service.requestsSeen.count == requests)
    }

    // MARK: - What the check lets through

    /// Over: no start, unpaired, nothing pinned, no settlement.
    @Test func theCheckRefusesATransferThatIsOver() async throws {
        defer { phone.close() }
        _ = try await scanned()
        let s = try #require(m.session)
        await m.dropTransfer(s.device)
        #expect(throws: VaultFailure.self) { try m.refuseIfOver(s, background: true) }
        try m.refuseIfOver(s, background: false) // the screen's wait is not asked
    }

    /// A settlement under way is joined, not left.
    @Test func theCheckLetsASettlementThroughAndTheWaitRuns() async throws {
        defer { phone.close() }
        _ = try await scanned()
        let s = try #require(m.session)
        await m.dropTransfer(s.device)
        m.moveFlags.book.settling = Task<TransferSettled, Never> { .dropped }
        try m.refuseIfOver(s, background: true)
        m.moveFlags.book.settling = nil
    }

    /// A pinned device without a start is adopted, not left.
    @Test func theCheckLetsAPinnedDeviceWithoutAStartThrough() async throws {
        defer { phone.close() }
        _ = try await scanned()
        let s = try #require(m.session)
        try m.record.update(since: m.record.generation) { $0.transferStartedMs = nil }
        #expect(m.transferWaitsHere(s.device))
        try m.refuseIfOver(s, background: true)
    }

    /// A paired device is settled, not left.
    @Test func theCheckLetsAPairedDeviceThrough() async throws {
        defer { phone.close() }
        _ = try await scanned()
        let s = try #require(m.session)
        service.approveTransferIn()
        #expect(await eventually(within: .seconds(30)) { s.device.deviceID != nil })
        try m.record.update(since: m.record.generation) { $0.transferStartedMs = nil }
        try m.refuseIfOver(s, background: true)
    }
}
