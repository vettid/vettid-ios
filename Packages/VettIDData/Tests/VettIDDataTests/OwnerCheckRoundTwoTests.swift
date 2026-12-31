import Foundation
import Testing
@testable import VettIDData
import VettIDCrypto
import VettIDKeys
import VettIDVault

/// More orders of late answers (VAULT-MESSAGING §3.6.3, §3.6.5): what a sign-out between a request and its answer leaves, a
/// notice that comes with the hold off, tries spent while a check or a read is out, and a refusal from before a pass.
@MainActor
@Suite struct OwnerCheckRoundTwoTests {
    let now = OwnerCheckManager.instant("2026-10-06T12:00:00Z")!
    typealias Gate = OwnerCheckManagerTests.Gate
    typealias LateOps = OwnerCheckLateAnswerTests.LateOps

    func manager(_ ops: any OwnerCheckOps, sleep: @escaping LockSleep = { _ in }) -> OwnerCheckManager {
        let now = now
        let m = OwnerCheckManager(ops: { ops }, load: { nil }, persist: { _ in }, now: { now }, sleep: sleep, memberState: { nil })
        m.loadIfNeeded()
        return m
    }

    func event(_ type: String, _ body: String, ts: Date? = nil) -> VaultMessage {
        VaultMessage(inner: Inner(id: Ulid.new(), type: type, ts: ts ?? now, body: Array(body.utf8)))
    }

    func status(_ state: String, failures: Int = 0, deadline: String = "2026-10-06T11:00:00Z", extra: String = "") -> String {
        #"{"state":"\#(state)","deadline":"\#(deadline)","interval_seconds":86400,"failures":\#(failures)\#(extra)}"#
    }

    private let held = #"{"deadline":"2026-10-06T11:00:00Z","waiting":{"messages":2},"idle_lock_at":"2026-10-06T13:00:00Z"}"#

    // MARK: - 1. The session a request goes to

    /// A check whose wait for the push-learning ends after a sign-out is not sent to the session that stands now.
    @Test func aCheckIsNotSentAfterASignOutDuringItsWait() async throws {
        let fake = FakeOwnerCheckOps()
        let m = manager(LateOps(fake))
        let gate = Gate()
        m.beforeLearning = {
            await gate.wait()
            return .none
        }
        let check = Task { try await m.check(pin: "975310", password: "pw") }
        await Task.yield()
        m.clear()
        gate.open()
        #expect(try await check.value == .failed(.other, code: nil))
        #expect(fake.checks.isEmpty)
    }

    /// Opens the session after [held] opens, when set, as a session that is being opened does; counts the openings.
    final class SlowSession {
        var openings = 0
        var held: Gate?
    }

    func manager(opening fake: FakeOwnerCheckOps, _ slow: SlowSession) -> OwnerCheckManager {
        let now = now
        let m = OwnerCheckManager(
            ops: {
                slow.openings += 1
                if let g = slow.held { await g.wait() }
                return fake
            },
            load: { nil }, persist: { _ in }, now: { now }, sleep: { _ in }, memberState: { nil }
        )
        m.loadIfNeeded()
        return m
    }

    /// A check whose session is still being opened at a sign-out is not sent to the session that opens.
    @Test func aCheckIsNotSentToASessionOpenedAfterASignOut() async throws {
        let fake = FakeOwnerCheckOps()
        let slow = SlowSession()
        let gate = Gate()
        slow.held = gate
        let m = manager(opening: fake, slow)
        let check = Task { try await m.check(pin: "975310", password: "pw") }
        #expect(await eventually { slow.openings == 1 })
        m.clear()
        gate.open()
        #expect(try await check.value == .failed(.other, code: nil))
        #expect(fake.checks.isEmpty)
    }

    /// The idle lock's setting whose session is still being opened at a sign-out is written to no session.
    @Test func theIdleLocksSettingIsNotWrittenToASessionOpenedAfterASignOut() async throws {
        let fake = FakeOwnerCheckOps()
        fake.settings = [OwnerCheckManager.keyIdle: "86400"]
        let slow = SlowSession()
        let m = manager(opening: fake, slow)
        try await m.refreshIdleLockSetting()
        let gate = Gate()
        slow.held = gate
        // the setting is known: the next opening is the write's
        let set = Task { try await m.setIdleLockAfter(seconds: 3_600) }
        #expect(await eventually { slow.openings == 2 })
        m.clear()
        gate.open()
        try await set.value
        #expect(fake.sets.isEmpty)
    }

    /// A read nobody waits for, started before a sign-out, sends nothing after it.
    @Test func aQuietReadStartedBeforeASignOutSendsNothing() async throws {
        let fake = FakeOwnerCheckOps()
        fake.status = status("held")
        let m = manager(LateOps(fake))
        m.refreshQuietly()
        m.clear()
        try await Task.sleep(for: .milliseconds(100))
        #expect(fake.statusCalls == 0 && m.ownerCheck == nil)
    }

    /// The idle lock's setting changed by a call that begins its read before a wipe writes nothing after it.
    @Test func theIdleLocksSettingBeginsItsReadForTheSessionItStartedIn() async throws {
        let fake = FakeOwnerCheckOps()
        fake.settings = [OwnerCheckManager.keyIdle: "86400"]
        let late = LateOps(fake)
        let m = manager(late)
        let gate = Gate()
        late.holdSettings(gate)
        let set = Task { try await m.setIdleLockAfter(seconds: 3_600) }
        #expect(await eventually { late.settingsReads == 1 })
        m.clear()
        gate.open()
        try await set.value
        #expect(fake.sets.isEmpty && m.idleLockSetting == nil)
    }

    /// A longer value put in force by a check that passed during the write is what the setting says after it.
    @Test func theIdleLocksValueInForceIsReadAfterTheWrite() async throws {
        let fake = FakeOwnerCheckOps()
        fake.settings = [OwnerCheckManager.keyIdle: "86400"]
        let late = LateOps(fake)
        let m = manager(late)
        try await m.refreshIdleLockSetting()
        try await m.setIdleLockAfter(seconds: 3_600)
        try await m.setIdleLockAfter(seconds: 86_400)
        #expect(m.idleLockSetting == IdleLockSetting(seconds: 86_400, inForceSeconds: 3_600))
        let gate = Gate()
        late.holdSettings(gate)
        let set = Task { try await m.setIdleLockAfter(seconds: 604_800) }
        #expect(await eventually { late.settingsReads == 4 })
        m.onEvent(event("sync.event", #"{"kind":"owner_check","deadline":"2026-10-07T13:00:00Z"}"#))
        gate.open()
        try await set.value
        #expect(m.idleLockSetting?.inForceSeconds == 86_400)
    }

    /// The unlock's PIN is not kept when anything that ends it came while the check was out (the PIN's own guard).
    @Test func anUnlocksPinIsKeptOnlyIfNothingEndedItMeanwhile() async throws {
        for ended in [false, true] {
            let fake = FakeOwnerCheckOps()
            fake.checkError = ("bad_password", 0)
            fake.status = status("held", failures: 1)
            let m = manager(LateOps(fake), sleep: { _ in })
            if ended { fake.onCheck = { _ in await m.forgetUnlockPin() } }
            await m.afterUnlock(pin: "975310", password: "pw")
            #expect(m.unlockCheckOutcome != nil)
            #expect((m.takeUnlockPin() != nil) == !ended)
        }
    }

    /// A cancelled recovery's check answered after a lock, or after another unlock, shows no check screen either.
    @Test func aCancelledRecoverysAnswerAfterALockOrAnUnlockIsDropped() async throws {
        for step in ["lock", "unlock"] {
            let fake = FakeOwnerCheckOps()
            fake.checkError = ("bad_password", 0)
            fake.status = status("held", failures: 1)
            let m = manager(LateOps(fake))
            fake.onCheck = { _ in
                if step == "lock" { await m.onLockedHere() } else { await MainActor.run { m.unlockEpoch += 1 } }
            }
            await m.afterCancelledRecovery(pin: "975310", password: "pw")
            #expect(!m.checkAfterCancel && m.unlockCheckOutcome == nil, "\(step)")
        }
    }

    // MARK: - 2. A notice that comes with the hold off

    /// A `due` answer read before a `vault.held`, with the hold off, stays due (the notice does not make it held).
    @Test func aDueAnswerWithTheHoldOffStaysDueWhenANoticeCrosses() async throws {
        let fake = FakeOwnerCheckOps()
        fake.status = status("due", extra: #","hold":false,"waiting":{"messages":9}"#)
        let late = LateOps(fake)
        let gate = Gate()
        late.hold(1, gate)
        late.hold(2, Gate())
        let m = manager(late)
        let read = Task { try await m.readStatus() }
        #expect(await eventually { fake.statusCalls == 1 })
        m.onEvent(event("vault.held", held))
        gate.open()
        _ = try await read.value
        #expect(m.ownerCheck?.state == .due)
        #expect(m.ownerCheck?.waiting?.messages == 2)
    }

    // MARK: - 4. Tries

    /// An answered failure is a spent try: a pass that finds one spent while it was out gives it back no more than any other
    /// try, and reads the status after it.
    @Test func aPassAfterAnAnsweredFailureWhileItWasOutReadsTheStatus() async throws {
        let fake = FakeOwnerCheckOps()
        fake.status = status("ok", failures: 1, deadline: "2026-10-07T11:00:00Z")
        let m = manager(LateOps(fake), sleep: OwnerCheckManagerTests.waitForStatus)
        fake.onCheck = { index in
            guard index == 1 else { return }
            fake.checkError = ("bad_pin", 0)
            _ = try? await m.check(pin: "000000", password: "pw")
            fake.checkError = nil
        }
        #expect(try await m.check(pin: "975310", password: "pw") == .passed)
        #expect(await eventually { fake.statusCalls == 2 })
        #expect(await eventually { m.estimate == 9 })
    }

    /// Only the count of this failure is spent: a read sent after it that was applied meanwhile says it, and no second try is
    /// spent when the follow-up is late.
    @Test func aFailureIsNotSpentTwiceWhenALaterReadSaysTheCount() async throws {
        let fake = FakeOwnerCheckOps()
        fake.status = status("ok", failures: 3)
        fake.checkError = ("bad_pin", 0)
        let late = LateOps(fake)
        let follow = Gate()
        late.hold(1, follow)
        let timeout = Gate()
        let m = manager(late, sleep: { _ in await timeout.wait() })
        let check = Task { try await m.check(pin: "975310", password: "pw") }
        #expect(await eventually { fake.statusCalls == 1 })
        fake.status = status("ok", failures: 4)
        #expect(try await m.readStatus().fresh)
        timeout.open()
        #expect(try await check.value == .badPin(checksLeft: 6, estimated: false))
        #expect(m.estimate == 6)
        follow.open()
    }

    /// The tenth wrong check marks the lock only if no unlock came while the count was awaited.
    @Test func aCountOfZeroMarksNoLockAcrossAnUnlock() async throws {
        let fake = FakeOwnerCheckOps()
        fake.status = status("held", failures: 10)
        fake.checkError = ("bad_pin", 0)
        let late = LateOps(fake)
        let follow = Gate()
        late.hold(1, follow)
        let m = manager(late, sleep: OwnerCheckManagerTests.waitForStatus)
        let check = Task { try await m.check(pin: "975310", password: "pw") }
        #expect(await eventually { fake.statusCalls == 1 })
        m.onOpened()
        follow.open()
        _ = try await check.value
        #expect(!m.lockedByOwnerCheck)
    }

    /// The count of a failure's follow-up that is dropped is read once more inside the wait.
    @Test func aDroppedFollowUpIsReadOnceMoreInsideTheWait() async throws {
        let fake = FakeOwnerCheckOps()
        fake.status = status("ok", failures: 3)
        fake.checkError = ("bad_pin", 0)
        let late = LateOps(fake)
        let follow = Gate()
        late.hold(1, follow)
        let m = manager(late, sleep: OwnerCheckManagerTests.waitForStatus)
        let check = Task { try await m.check(pin: "975310", password: "pw") }
        #expect(await eventually { fake.statusCalls == 1 })
        m.countedEnded(type: "pin.change")
        follow.open()
        #expect(try await check.value == .badPin(checksLeft: 7, estimated: false))
        #expect(fake.statusCalls == 2)
    }

    // MARK: - 6. A refusal

    /// A refusal the vault answered before the latest pass changes nothing.
    @Test func aRefusalFromBeforeAPassChangesNothing() async throws {
        let fake = FakeOwnerCheckOps()
        let m = manager(LateOps(fake))
        #expect(try await m.check(pin: "975310", password: "pw") == .passed)
        let gates = m.gates
        m.onRequired(answeredAt: now.addingTimeInterval(-60))
        #expect(m.ownerCheck?.state == .ok && m.gates == gates)
        m.onRequired(answeredAt: now.addingTimeInterval(60))
        #expect(m.ownerCheck?.state == .held || m.ownerCheck?.state == .due)
        #expect(m.gates == gates + 1)
    }

    // MARK: - 8. A held answer that crosses a spent try

    /// A held answer that crosses only a spent try is shown with its state and what it waits for; the count shown stays.
    @Test func aHeldAnswerThatCrossesASpentTryKeepsTheCountShown() async throws {
        let fake = FakeOwnerCheckOps()
        fake.status = status("held", failures: 2, extra: #","waiting":{"messages":1}"#)
        let late = LateOps(fake)
        let m = manager(late)
        try await m.refreshOwnerCheck()
        fake.status = status("held", failures: 1, extra: #","waiting":{"messages":9}"#)
        let gate = Gate()
        late.hold(2, gate)
        late.hold(3, Gate())
        let read = Task { try await m.readStatus() }
        #expect(await eventually { fake.statusCalls == 2 })
        m.countedEnded(type: "pin.change")
        gate.open()
        let r = try await read.value
        #expect(!r.fresh && m.ownerCheck?.waiting?.messages == 9, "its state only: the count is the next read's")
        #expect(m.ownerCheck?.failures == 2 && m.estimate == 7)
    }

    // MARK: - What could be taken out unnoticed

    /// An older read answering after a newer one is shown is read again when a pass came since the newer one was sent.
    @Test func anOlderReadIsReadAgainWhenAPassCameAfterTheNewerOne() async throws {
        let fake = FakeOwnerCheckOps()
        fake.status = status("ok", failures: 2, deadline: "2026-10-08T12:00:00Z")
        let late = LateOps(fake)
        let old = Gate()
        late.hold(1, old)
        late.hold(3, Gate())
        let m = manager(late)
        let older = Task { try await m.readStatus() }
        #expect(await eventually { fake.statusCalls == 1 })
        #expect(try await m.readStatus().fresh)
        m.onEvent(event("sync.event", #"{"kind":"owner_check","deadline":"2026-10-09T12:00:00Z"}"#))
        old.open()
        #expect(try await older.value.fresh == false)
    }

    /// A count begun anew (an unlock) drops an answer read before it.
    @Test func aCountBegunAnewDropsAnAnswerReadBeforeIt() async throws {
        let fake = FakeOwnerCheckOps()
        fake.status = status("ok", failures: 2, deadline: "2026-10-08T12:00:00Z")
        let late = LateOps(fake)
        let gate = Gate()
        late.hold(1, gate)
        late.hold(2, Gate())
        let m = manager(late)
        let read = Task { try await m.readStatus() }
        #expect(await eventually { fake.statusCalls == 1 })
        m.onOpened()
        gate.open()
        #expect(try await read.value.fresh == false)
        #expect(m.estimate == 0)
    }

    /// The name change's count is a read made for it: a view shown from before is no count.
    @Test func theNameChangeReadsAFreshCount() async throws {
        let fake = FakeOwnerCheckOps()
        fake.status = status("ok", failures: 2)
        let late = LateOps(fake)
        let m = manager(late)
        try await m.refreshOwnerCheck()
        fake.status = status("ok", failures: 4)
        let (first, second) = (Gate(), Gate())
        late.hold(2, first)
        late.hold(3, second)
        let reader = VaultManager.checksLeftReader(m)
        let count = Task { await reader() }
        #expect(await eventually { fake.statusCalls == 2 })
        m.countedEnded(type: "pin.change")
        first.open()
        #expect(await eventually { fake.statusCalls == 3 })
        m.countedEnded(type: "pin.change")
        second.open()
        #expect(await count.value == nil)
    }
}
