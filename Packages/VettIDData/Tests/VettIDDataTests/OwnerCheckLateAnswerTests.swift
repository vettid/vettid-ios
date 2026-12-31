import Foundation
import Testing
@testable import VettIDData
import VettIDCrypto
import VettIDKeys
import VettIDVault

/// An answer read before an event and answered after it (VAULT-MESSAGING §3.6.3, §3.6.5): which state the app shows then, and
/// what a sign-out, a wipe, a lock or an unlock between the request and its answer leaves behind. Mirrors the part of
/// vettid-android `OwnerCheckManagerTest` that came with its ordering of answers.
@MainActor
@Suite struct OwnerCheckLateAnswerTests {
    let now = OwnerCheckManager.instant("2026-10-06T12:00:00Z")!
    typealias Gate = OwnerCheckManagerTests.Gate

    /// The vault's operations, with some `vault.status` reads that read the state when asked and answer when their gate opens
    /// (the reads are numbered from 1).
    final class LateOps: OwnerCheckOps, @unchecked Sendable {
        let inner: FakeOwnerCheckOps
        private let lock = NSLock()
        private var gates: [Int: Gate] = [:]
        private var reads = 0
        private var settingsGate: Gate?
        private var settingsReadsValue = 0

        init(_ inner: FakeOwnerCheckOps) { self.inner = inner }

        /// The [n]th read answers when [gate] opens.
        func hold(_ n: Int, _ gate: Gate) { lock.withLock { gates[n] = gate } }

        func statusAndRecovery() async throws -> (OwnerCheckStatus?, RecoveryStatus?) {
            let gate = lock.withLock {
                reads += 1
                return gates[reads]
            }
            let answer = try await inner.statusAndRecovery()
            if let gate { await gate.wait() }
            return answer
        }

        func check(pin: String, password: String, hold: Bool?, holdOffUntil: String?) async throws -> OwnerCheckPassed {
            try await inner.check(pin: pin, password: password, hold: hold, holdOffUntil: holdOffUntil)
        }

        /// The next `settings.get` answers when [gate] opens; how many were asked.
        func holdSettings(_ gate: Gate) { lock.withLock { settingsGate = gate } }
        var settingsReads: Int { lock.withLock { settingsReadsValue } }

        func settingsGet() async throws -> VaultSettings {
            let gate = lock.withLock {
                settingsReadsValue += 1
                return settingsGate
            }
            let answer = try await inner.settingsGet()
            if let gate { await gate.wait() }
            return answer
        }

        func settingsSet(version: UInt64, set: [(key: String, json: String)]) async throws {
            try await inner.settingsSet(version: version, set: set)
        }
    }

    func manager(_ ops: any OwnerCheckOps, sleep: @escaping LockSleep = { _ in }, gate: Gate? = nil, gateAt: Int = 0) -> OwnerCheckManager {
        let now = now
        let calls = OwnerCheckStaleStatusTests.Calls()
        let m = OwnerCheckManager(ops: {
            calls.n += 1
            if let gate, calls.n == gateAt { await gate.wait() }
            return ops
        }, load: { nil }, persist: { _ in }, now: { now }, sleep: sleep, memberState: { nil })
        m.loadIfNeeded()
        return m
    }

    func event(_ type: String, _ body: String, ts: Date? = nil) -> VaultMessage {
        VaultMessage(inner: Inner(id: Ulid.new(), type: type, ts: ts ?? now, body: Array(body.utf8)))
    }

    func status(_ state: String, failures: Int = 0, deadline: String = "2026-10-06T11:00:00Z", extra: String = "") -> String {
        #"{"state":"\#(state)","deadline":"\#(deadline)","interval_seconds":86400,"failures":\#(failures)\#(extra)}"#
    }

    /// Lets the reads started by an event or a drop begin.
    func settle(_ done: @MainActor () -> Bool) async -> Bool { await eventually(done) }

    // MARK: - 1. After a sign-out or a wipe

    /// A failed check whose answer comes after a wipe: its follow-up read (of the next session) marks nothing, spends nothing
    /// and the screen is told of no bad PIN.
    @Test func aFailedChecksAnswerAfterAWipeHasNoEffect() async throws {
        let fake = FakeOwnerCheckOps()
        fake.status = status("held", failures: 10)
        fake.checkError = ("bad_pin", 0)
        let m = manager(LateOps(fake), sleep: OwnerCheckManagerTests.waitForStatus)
        fake.onCheck = { _ in
            await m.clear()
            await MainActor.run { m.estimate = 5 }
        }
        #expect(try await m.check(pin: "975310", password: "pw") == .failed(.other, code: nil))
        #expect(!m.lockedByOwnerCheck && m.estimate == 5 && m.ownerCheck == nil)
        // The same for a check that got no answer: it spends no try of the next session.
        fake.checkError = nil
        fake.checkUnanswered = true
        fake.onCheck = { _ in
            await m.clear()
            await MainActor.run { m.estimate = 5 }
        }
        #expect(try await m.check(pin: "975310", password: "pw") == .failed(.other, code: nil))
        #expect(m.estimate == 5)
    }

    /// The read after a wrong PIN is still out when the member signs out: nothing of it spends a try of the next session.
    @Test func aFollowUpReadStillOutAtASignOutSpendsNothing() async throws {
        let fake = FakeOwnerCheckOps()
        fake.status = status("held", failures: 2)
        fake.checkError = ("bad_pin", 0)
        let late = LateOps(fake)
        let readGate = Gate()
        late.hold(1, readGate)
        let waitGate = Gate()
        let m = manager(late, sleep: { _ in await waitGate.wait() })
        let check = Task { try await m.check(pin: "975310", password: "pw") }
        #expect(await eventually { fake.statusCalls == 1 })
        m.clear()
        m.estimate = 5
        waitGate.open()
        #expect(try await check.value == .failed(.other, code: nil))
        #expect(m.estimate == 5)
        readGate.open()
    }

    /// A cancelled recovery's check answered after a wipe does not put the check screen first.
    @Test func aCancelledRecoverysAnswerAfterAWipeIsDropped() async throws {
        let fake = FakeOwnerCheckOps()
        fake.checkError = ("bad_password", 0)
        fake.status = status("held", failures: 1)
        let m = manager(LateOps(fake))
        fake.onCheck = { _ in await m.clear() }
        await m.afterCancelledRecovery(pin: "975310", password: "pw")
        #expect(!m.checkAfterCancel && m.unlockCheckOutcome == nil)
    }

    /// An unlock's check answered after a wipe leaves neither its outcome nor its PIN for the next session.
    @Test func anUnlocksAnswerAfterAWipeKeepsNothing() async throws {
        let fake = FakeOwnerCheckOps()
        fake.checkError = ("bad_password", 0)
        fake.status = status("held", failures: 1)
        let m = manager(LateOps(fake))
        fake.onCheck = { _ in await m.clear() }
        await m.afterUnlock(pin: "975310", password: "pw")
        #expect(m.unlockCheckOutcome == nil && m.takeUnlockPin() == nil)
    }

    /// The idle lock's setting read or set while the member signs out is not the next session's.
    @Test func theIdleLocksSettingAfterAWipeIsDropped() async throws {
        let fake = FakeOwnerCheckOps()
        fake.settings = [OwnerCheckManager.keyIdle: "86400"]
        let gate = Gate()
        let m = manager(LateOps(fake), gate: gate, gateAt: 1)
        let read = Task { try await m.refreshIdleLockSetting() }
        await Task.yield()
        m.clear()
        gate.open()
        try await read.value
        #expect(m.idleLockSetting == nil)

        let second = Gate()
        let n = manager(LateOps(fake), gate: second, gateAt: 2)
        try await n.refreshIdleLockSetting()
        #expect(n.idleLockSetting != nil)
        let set = Task { try await n.setIdleLockAfter(seconds: 3_600) }
        await Task.yield()
        n.clear()
        second.open()
        try await set.value
        #expect(n.idleLockSetting == nil)
    }

    /// The hold turned on while the member signs out is not put on the next session's view.
    @Test func theHoldTurnedOnAfterAWipeIsNotPutOnTheNextView() async throws {
        let fake = FakeOwnerCheckOps()
        fake.status = #"{"state":"ok","deadline":"2026-10-07T11:00:00Z","interval_seconds":86400,"hold":false}"#
        let late = LateOps(fake)
        let m = manager(late)
        try await m.refreshOwnerCheck()
        let gate = Gate()
        late.holdSettings(gate)
        let on = Task { try await m.turnHoldOn() }
        #expect(await eventually { late.settingsReads == 1 })
        m.clear()
        try await m.refreshOwnerCheck()
        // The read that follows the setting finds no status: only the guard keeps the old session's hold off the view.
        fake.status = nil
        gate.open()
        try await on.value
        #expect(m.ownerCheck?.hold == false)
    }

    // MARK: - 3. An answer read before a `vault.held`

    private let held = #"{"deadline":"2026-10-06T11:00:00Z","waiting":{"messages":2},"idle_lock_at":"2026-10-06T13:00:00Z"}"#

    /// An open answer read before a `vault.held` does not end the hold, though its deadline is past on the phone's clock (a hold
    /// begins at the deadline): it is dropped and read again.
    @Test func anOpenAnswerReadBeforeAVaultHeldIsDroppedAndReadAgain() async throws {
        let fake = FakeOwnerCheckOps()
        fake.status = status("ok")
        let late = LateOps(fake)
        let gate = Gate()
        late.hold(1, gate)
        let m = manager(late)
        let read = Task { try await m.readStatus() }
        #expect(await eventually { fake.statusCalls == 1 })
        m.onEvent(event("vault.held", held))
        fake.status = status("held", extra: #","waiting":{"messages":2}"#)
        gate.open()
        let r = try await read.value
        #expect(!r.fresh && m.ownerCheck?.state == .held)
        #expect(await eventually { fake.statusCalls == 2 && m.readsHandled == 2 })
        #expect(m.ownerCheck?.state == .held)
    }

    /// A `due` answer read before a `vault.held` leaves it held, with what that notice said.
    @Test func aDueAnswerReadBeforeAVaultHeldLeavesItHeldWithTheNotice() async throws {
        let fake = FakeOwnerCheckOps()
        fake.status = status(
            "due", deadline: "2026-10-06T10:00:00Z",
            extra: #","hold":true,"waiting":{"messages":9},"idle_lock_at":"2026-10-06T10:30:00Z""#
        )
        let late = LateOps(fake)
        let gate = Gate()
        late.hold(1, gate)
        late.hold(2, Gate())
        let m = manager(late)
        let read = Task { try await m.readStatus() }
        #expect(await eventually { fake.statusCalls == 1 })
        m.onEvent(event("vault.held", held))
        gate.open()
        let r = try await read.value
        #expect(r.fresh)
        let v = try #require(m.ownerCheck)
        #expect(v.state == .held)
        #expect(v.waiting == WaitingCounts(messages: 2, requests: 0, calls: 0, other: 0))
        #expect(v.deadline == OwnerCheckManager.instant("2026-10-06T11:00:00Z"))
        #expect(v.idleLockAt == OwnerCheckManager.instant("2026-10-06T13:00:00Z"))
    }

    /// A refusal makes an older open answer stale, also while held is shown already.
    @Test func aRefusalMakesAnOlderOpenAnswerStaleAlsoWhileHeldIsShown() async throws {
        let fake = FakeOwnerCheckOps()
        fake.status = status("held", extra: #","waiting":{"messages":2}"#)
        let late = LateOps(fake)
        let m = manager(late)
        try await m.refreshOwnerCheck()
        fake.status = status("ok")
        let gate = Gate()
        late.hold(2, gate)
        late.hold(3, Gate())
        let read = Task { try await m.readStatus() }
        #expect(await eventually { fake.statusCalls == 2 })
        m.onRequired()
        gate.open()
        let r = try await read.value
        #expect(!r.fresh && m.ownerCheck?.state == .held)
    }

    /// A refusal carries no counts and no deadline: nothing of it is merged into an answer read before it.
    @Test func aRefusalIsNotMergedIntoAHeldAnswer() async throws {
        let fake = FakeOwnerCheckOps()
        fake.status = status("held", extra: #","waiting":{"messages":2}"#)
        let late = LateOps(fake)
        let m = manager(late)
        try await m.refreshOwnerCheck()
        fake.status = status("held", deadline: "2026-10-06T10:00:00Z", extra: #","waiting":{"messages":7}"#)
        let gate = Gate()
        late.hold(2, gate)
        late.hold(3, Gate())
        let read = Task { try await m.readStatus() }
        #expect(await eventually { fake.statusCalls == 2 })
        m.onRequired()
        gate.open()
        _ = try await read.value
        #expect(m.ownerCheck?.waiting?.messages == 7)
        #expect(m.ownerCheck?.deadline == OwnerCheckManager.instant("2026-10-06T10:00:00Z"))
    }

    // MARK: - 4. Tries

    /// An answer read before a spent try is dropped and read again: it must not give the try back.
    @Test func anAnswerReadBeforeASpentTryIsDropped() async throws {
        let fake = FakeOwnerCheckOps()
        fake.status = status("ok", failures: 2)
        let late = LateOps(fake)
        let m = manager(late)
        try await m.refreshOwnerCheck()
        #expect(m.estimate == 8)
        fake.status = status("ok", failures: 1)
        let gate = Gate()
        late.hold(2, gate)
        let again = Gate()
        late.hold(3, again)
        let read = Task { try await m.readStatus() }
        #expect(await eventually { fake.statusCalls == 2 })
        m.countedEnded(type: "pin.change")
        fake.status = status("ok", failures: 3)
        gate.open()
        let r = try await read.value
        #expect(!r.fresh && m.estimate == 7)
        again.open()
        #expect(await eventually { m.estimate == 7 && m.ownerCheck?.failures == 3 })
    }

    /// A failed check is a spent try too: a read sent before it, answering before its own follow-up, is dropped.
    @Test func anAnswerReadBeforeAFailedCheckIsDropped() async throws {
        let fake = FakeOwnerCheckOps()
        fake.status = status("ok", failures: 2)
        let late = LateOps(fake)
        let m = manager(late, sleep: OwnerCheckManagerTests.waitForStatus)
        try await m.refreshOwnerCheck()
        fake.status = status("ok", failures: 1)
        let old = Gate()
        late.hold(2, old)
        let followUp = Gate()
        late.hold(3, followUp)
        let read = Task { try await m.readStatus() }
        #expect(await eventually { fake.statusCalls == 2 })
        fake.checkError = ("bad_pin", 0)
        fake.status = status("ok", failures: 3)
        let check = Task { try await m.check(pin: "975310", password: "pw") }
        #expect(await eventually { fake.statusCalls == 3 })
        old.open()
        let r = try await read.value
        #expect(!r.fresh && m.estimate == 7, "the failure spent its try at once")
        followUp.open()
        #expect(try await check.value == .badPin(checksLeft: 7, estimated: false))
    }

    /// A check that passes gives back no try spent while it was out.
    @Test func aPassGivesBackNoTrySpentWhileItWasOut() async throws {
        let fake = FakeOwnerCheckOps()
        let m = manager(LateOps(fake))
        fake.onCheck = { _ in await m.countedEnded(type: "pin.change") }
        #expect(try await m.check(pin: "975310", password: "pw") == .passed)
        #expect(m.estimate == OwnerCheckView.maxFailures - 1)
    }

    /// Another device's pass gives no try back, in the estimate or on screen, and the status is read after it.
    @Test func anotherDevicesPassGivesNoTryBackAndTheStatusIsRead() async throws {
        let fake = FakeOwnerCheckOps()
        fake.status = status("ok", failures: 5, deadline: "2026-10-07T11:00:00Z")
        let m = manager(LateOps(fake))
        try await m.refreshOwnerCheck()
        #expect(m.estimate == 5)
        fake.status = status("ok", failures: 0, deadline: "2026-10-07T13:00:00Z")
        m.onEvent(event("sync.event", #"{"kind":"owner_check","deadline":"2026-10-07T13:00:00Z"}"#))
        #expect(m.estimate == 5 && m.ownerCheck?.failures == 5)
        #expect(await eventually { fake.statusCalls == 2 && m.estimate == 10 })
    }

    /// A count for a name change is one read just then: a dropped answer is read once more inside the call; one that is dropped
    /// again gives none.
    @Test func aDroppedAnswerIsReadOnceMoreForANameChange() async throws {
        let fake = FakeOwnerCheckOps()
        fake.status = status("ok", failures: 4)
        let late = LateOps(fake)
        let m = manager(late)
        #expect(await m.freshChecksLeft() == 6)
        let gate = Gate()
        late.hold(2, gate)
        let count = Task { await m.freshChecksLeft() }
        #expect(await eventually { fake.statusCalls == 2 })
        m.countedEnded(type: "pin.change")
        fake.status = status("ok", failures: 5)
        gate.open()
        #expect(await count.value == 5)
        #expect(fake.statusCalls == 3)
    }

    @Test func anAnswerDroppedTwiceGivesNoCountForANameChange() async throws {
        let fake = FakeOwnerCheckOps()
        fake.status = status("ok", failures: 4)
        let late = LateOps(fake)
        let m = manager(late)
        let (first, second) = (Gate(), Gate())
        late.hold(1, first)
        late.hold(2, second)
        let count = Task { await m.freshChecksLeft() }
        #expect(await eventually { fake.statusCalls == 1 })
        m.countedEnded(type: "pin.change")
        first.open()
        #expect(await eventually { fake.statusCalls == 2 })
        m.countedEnded(type: "pin.change")
        second.open()
        #expect(await count.value == nil)
    }

    // MARK: - 5. A probe

    /// A probe whose answer is dropped finds the vault open: it answered, however slow the next read is.
    @Test func aProbeWhoseAnswerIsDroppedFindsTheVaultOpen() async throws {
        let fake = FakeOwnerCheckOps()
        fake.status = status("held", failures: 2)
        let late = LateOps(fake)
        let gate = Gate()
        late.hold(1, gate)
        let slow = Gate()
        late.hold(2, slow)
        let m = manager(late, sleep: OwnerCheckManagerTests.waitForStatus)
        let probe = Task { await m.probeVault(lockCauseKnown: true) }
        #expect(await eventually { fake.statusCalls == 1 })
        m.onEvent(event("sync.event", #"{"kind":"owner_check","deadline":"2026-10-07T13:00:00Z"}"#))
        gate.open()
        #expect(await probe.value == .open)
        slow.open()
    }

    /// An answer dropped because of a lock or an unlock in between proves nothing.
    @Test func aProbeAcrossALockOrAnUnlockIsStale() async throws {
        for step in ["lock", "unlock"] {
            let fake = FakeOwnerCheckOps()
            fake.status = status("held", failures: 2)
            let late = LateOps(fake)
            let gate = Gate()
            late.hold(1, gate)
            let m = manager(late, sleep: OwnerCheckManagerTests.waitForStatus)
            let probe = Task { await m.probeVault(lockCauseKnown: true) }
            #expect(await eventually { fake.statusCalls == 1 })
            if step == "lock" {
                m.onEvent(event("vault.locking", #"{"reason":"owner"}"#))
            } else {
                m.onOpened()
            }
            gate.open()
            #expect(await probe.value == .noAnswer, "\(step)")
        }
    }
}
