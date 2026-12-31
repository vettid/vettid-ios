import Foundation
import Testing
@testable import VettIDData
import VettIDCrypto
import VettIDKeys
import VettIDVault

/// What a late answer may tell as the vault's count (VAULT-MESSAGING §3.6.4, §3.6.5): a failed check's follow-up that only
/// shows a state, a count of zero that may be of a run that ended, one failure spent once, and a pass older than a refusal.
@MainActor
@Suite struct OwnerCheckRepairTests {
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

    func status(_ state: String, failures: Int = 0, deadline: String = "2026-10-06T11:00:00Z") -> String {
        #"{"state":"\#(state)","deadline":"\#(deadline)","interval_seconds":86400,"failures":\#(failures)}"#
    }

    // MARK: - 1. A follow-up that only shows a state

    /// A follow-up that crosses a spent try and answers held shows its state only; the count is read once more inside the wait,
    /// and the message says the vault's, not the old one.
    @Test func aFollowUpThatOnlyShowsAStateIsReadOnceMore() async throws {
        let fake = FakeOwnerCheckOps()
        fake.status = status("held", failures: 2)
        let late = LateOps(fake)
        let m = manager(late, sleep: OwnerCheckManagerTests.waitForStatus)
        try await m.refreshOwnerCheck()
        fake.status = status("held", failures: 3)
        fake.checkError = ("bad_pin", 0)
        let follow = Gate()
        late.hold(2, follow)
        let check = Task { try await m.check(pin: "975310", password: "pw") }
        #expect(await eventually { fake.statusCalls == 2 })
        m.countedEnded(type: "pin.change")
        follow.open()
        #expect(try await check.value == .badPin(checksLeft: 7, estimated: false))
        #expect(fake.statusCalls == 3)
    }

    /// A read applied after the failure is the count only if nothing happened since that it did not know.
    @Test func aLaterReadThatIsNoLongerCurrentIsNotTheCount() async throws {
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
        #expect(try await m.readStatus().fresh)
        m.countedEnded(type: "pin.change")
        timeout.open()
        #expect(try await check.value == .badPin(checksLeft: 6, estimated: true))
        follow.open()
    }

    // MARK: - 2. A zero that may be of a run that ended

    /// "0 left" from a follow-up that crossed an old pass is told as an estimate: the watch starts, no lock is marked.
    @Test func aZeroAcrossAPassIsToldAsAnEstimate() async throws {
        let fake = FakeOwnerCheckOps()
        fake.status = status("held", failures: 10)
        fake.checkError = ("bad_pin", 0)
        let late = LateOps(fake)
        let follow = Gate()
        late.hold(1, follow)
        let m = manager(late, sleep: OwnerCheckManagerTests.waitForStatus)
        let check = Task { try await m.check(pin: "975310", password: "pw") }
        #expect(await eventually { fake.statusCalls == 1 })
        m.onEvent(event("sync.event", #"{"kind":"owner_check","deadline":"2026-10-07T12:00:00Z"}"#))
        follow.open()
        #expect(try await check.value == .badPin(checksLeft: 0, estimated: true))
        #expect(!m.lockedByOwnerCheck)
    }

    // MARK: - 3. One failure, one try

    /// A pass that comes while a failure's read is out does not make the failure count twice.
    @Test func aPassDuringAFailuresReadDoesNotCountItTwice() async throws {
        let fake = FakeOwnerCheckOps()
        fake.status = status("ok", failures: 0, deadline: "2026-10-07T11:00:00Z")
        let late = LateOps(fake)
        let (aOut, timeout) = (Gate(), Gate())
        let m = manager(late, sleep: { _ in await timeout.wait() })
        try await m.refreshOwnerCheck()
        #expect(m.estimate == 10)
        let held = Gate()
        late.hold(2, held)
        late.hold(3, Gate())
        fake.onCheck = { index in
            if index == 1 { await aOut.wait() }
        }
        let a = Task { try await m.check(pin: "975310", password: "pw") }
        #expect(await eventually { fake.checks.count == 1 })
        fake.checkError = ("bad_pin", 0)
        let b = Task { try await m.check(pin: "000000", password: "pw") }
        #expect(await eventually { fake.statusCalls == 2 })
        fake.checkError = nil
        aOut.open()
        #expect(try await a.value == .passed)
        #expect(m.estimate == 9)
        timeout.open()
        #expect(try await b.value == .badPin(checksLeft: 9, estimated: true))
        #expect(m.estimate == 9)
        held.open()
    }

    // MARK: - 4. A pass older than a refusal or a notice

    /// Another device's pass older than the newest refusal is recorded and starts a read; what is shown stays. One at the same
    /// time ends the hold.
    @Test func aPassOlderThanARefusalDoesNotEndTheHold() async throws {
        let fake = FakeOwnerCheckOps()
        fake.status = status("held", failures: 1)
        let m = manager(LateOps(fake))
        try await m.refreshOwnerCheck()
        m.onRequired(answeredAt: now.addingTimeInterval(100))
        let calls = fake.statusCalls
        m.onEvent(event("sync.event", #"{"kind":"owner_check","deadline":"2026-10-07T12:00:00Z"}"#, ts: now.addingTimeInterval(50)))
        #expect(m.ownerCheck?.state == .held)
        #expect(await eventually { fake.statusCalls > calls + 1 })
        m.onEvent(event("sync.event", #"{"kind":"owner_check","deadline":"2026-10-07T12:00:00Z"}"#, ts: now.addingTimeInterval(100)))
        #expect(m.ownerCheck?.state == .ok)
    }

    @Test func aPassOlderThanAVaultHeldDoesNotEndTheHold() async throws {
        let fake = FakeOwnerCheckOps()
        fake.status = status("ok", failures: 0, deadline: "2026-10-07T11:00:00Z")
        let m = manager(LateOps(fake))
        try await m.refreshOwnerCheck()
        m.onEvent(event("vault.held", #"{"deadline":"2026-10-06T11:00:00Z","waiting":{"messages":1}}"#, ts: now.addingTimeInterval(100)))
        #expect(m.ownerCheck?.state == .held)
        m.onEvent(event("sync.event", #"{"kind":"owner_check","deadline":"2026-10-07T12:00:00Z"}"#, ts: now.addingTimeInterval(50)))
        #expect(m.ownerCheck?.state == .held)
    }
}
