import Foundation
import Testing
@testable import VettIDData
import VettIDCrypto
import VettIDKeys
import VettIDVault

/// A `vault.status` read sent before a check that passed since (vettid-android `OwnerCheckManager.readStatus`): a held or
/// due answer it brings is the state the pass ended, and is dropped, whatever it says (an open one brings back the old
/// deadline and hold); one more read then says the state after the pass.
@MainActor
@Suite struct OwnerCheckStaleStatusTests {
    let now = OwnerCheckManager.instant("2026-10-06T12:00:00Z")!
    typealias Gate = OwnerCheckManagerTests.Gate

    @MainActor
    final class Calls {
        var n = 0
    }

    func event(_ type: String, _ body: String, ts: Date? = nil) -> VaultMessage {
        VaultMessage(inner: Inner(id: Ulid.new(), type: type, ts: ts ?? now, body: Array(body.utf8)))
    }

    /// A manager whose [slow]th call to the vault (1: the first) waits at [gate]; every other call goes through at once.
    func managerWithASlowRead(_ ops: FakeOwnerCheckOps, _ gate: Gate, slow: Int = 1) -> OwnerCheckManager {
        let calls = Calls()
        let stored = StoredBytes()
        let now = now
        let m = OwnerCheckManager(ops: {
            calls.n += 1
            if calls.n == slow { await gate.wait() }
            return ops
        }, load: { stored.bytes }, persist: { stored.bytes = $0 }, now: { now })
        m.loadIfNeeded()
        return m
    }

    /// A status read sent before a check that passed here answers held: it is dropped, so the pass's OK stands, and the
    /// count of tries left is the pass's, not the failures read before it (vettid-android `OwnerCheckManager.readStatus`).
    @Test func aHeldStatusReadBeforeACheckThatPassedIsDropped() async throws {
        let ops = FakeOwnerCheckOps()
        ops.status = #"{"state":"held","deadline":"2026-10-06T11:00:00Z","interval_seconds":86400,"failures":2}"#
        let gate = Gate()
        let m = managerWithASlowRead(ops, gate)
        let read = Task { try await m.readStatus() }
        await Task.yield()
        #expect(try await m.check(pin: "123456", password: "pw", holdOff: nil) == .passed)
        gate.open()
        let r = try await read.value
        #expect(!r.fresh)
        #expect(m.ownerCheck?.state == .ok && m.ownerCheck?.gated(now) == false)
        #expect(m.estimate == OwnerCheckView.maxFailures)
        // The next read says the state after the pass.
        ops.status = #"{"state":"ok","deadline":"2026-10-07T12:00:00Z","interval_seconds":86400}"#
        try await m.refreshOwnerCheck()
        #expect(m.ownerCheck?.state == .ok)
    }

    /// The same for a check passed on another device (`sync.event{owner_check}`): every pass counts. The slow read answers
    /// `due`, as it read the state when it was asked.
    @Test func aHeldStatusReadBeforeAnotherDevicesPassIsDropped() async throws {
        let fake = FakeOwnerCheckOps()
        fake.status = #"{"state":"ok","deadline":"2026-10-07T11:00:00Z","interval_seconds":86400}"#
        let late = OwnerCheckLateAnswerTests.LateOps(fake)
        let gate = Gate()
        late.hold(2, gate)
        late.hold(3, Gate())
        let m = OwnerCheckManager(ops: { late }, load: { nil }, persist: { _ in }, now: { now })
        try await m.refreshOwnerCheck()
        fake.status = #"{"state":"due","deadline":"2026-10-06T11:00:00Z","interval_seconds":86400,"hold":false}"#
        let read = Task { try await m.readStatus() }
        #expect(await eventually { fake.statusCalls == 2 })
        m.onEvent(event("sync.event", #"{"kind":"owner_check","deadline":"2026-10-07T13:00:00Z"}"#))
        fake.status = #"{"state":"ok","deadline":"2026-10-07T13:00:00Z","interval_seconds":86400}"#
        gate.open()
        let r = try await read.value
        // The due answer was not taken: the pass's state stands.
        #expect(!r.fresh)
        #expect(m.ownerCheck?.state == .ok && m.ownerCheck?.deadline == OwnerCheckManager.instant("2026-10-07T13:00:00Z"))
    }

    /// An open answer sent before a pass is dropped too (it brings back the old deadline, count and hold the check just
    /// changed), and the read that follows applies: the vault is asked a second time, after the pass.
    @Test func aDroppedStatusAnswerLeadsToOneMoreReadThatApplies() async throws {
        let ops = FakeOwnerCheckOps()
        ops.status = #"{"state":"ok","deadline":"2026-10-08T12:00:00Z","interval_seconds":86400}"#
        let gate = Gate()
        let m = managerWithASlowRead(ops, gate)
        let read = Task { try await m.readStatus() }
        await Task.yield()
        #expect(try await m.check(pin: "123456", password: "pw", holdOff: nil) == .passed)
        #expect(ops.statusCalls == 0)
        gate.open()
        let r = try await read.value
        #expect(!r.fresh)
        #expect(await eventually { ops.statusCalls == 2 && m.readsHandled == 2 }, "\(ops.statusCalls)")
        #expect(m.ownerCheck?.deadline == OwnerCheckManager.instant("2026-10-08T12:00:00Z"))
        // The second read was sent after the pass: it is not dropped in its turn, and none follows it.
        try? await Task.sleep(for: .milliseconds(100))
        #expect(ops.statusCalls == 2)
    }

    /// An unlock's own check (not counted in the passes) ends the state all the same: a read sent before it is dropped.
    @Test func aStatusReadBeforeAnUnlocksOwnCheckIsDropped() async throws {
        let ops = FakeOwnerCheckOps()
        ops.status = #"{"state":"held","deadline":"2026-10-06T11:00:00Z","interval_seconds":86400,"failures":2}"#
        let gate = Gate()
        let m = managerWithASlowRead(ops, gate)
        let read = Task { try await m.readStatus() }
        await Task.yield()
        #expect(await m.checkOutcome(pin: "123456", password: "pw", holdOff: nil, forUnlock: true) == .passed)
        gate.open()
        let r = try await read.value
        #expect(!r.fresh)
        #expect(m.ownerCheck?.state == .ok)
        #expect(await eventually { ops.statusCalls == 2 && m.readsHandled == 2 })
    }

    /// Another device's pass while no view is known yet: nothing shows from it, so the status is read, though the event
    /// carries a deadline.
    @Test func anotherDevicesPassWithNoViewYetReadsTheStatus() async throws {
        let ops = FakeOwnerCheckOps()
        ops.status = #"{"state":"ok","deadline":"2026-10-07T12:30:00Z","interval_seconds":86400}"#
        let m = managerWithASlowRead(ops, Gate(), slow: 0)
        #expect(m.ownerCheck == nil)
        m.onEvent(event("sync.event", #"{"kind":"owner_check","deadline":"2026-10-07T12:00:00Z"}"#))
        #expect(await eventually { m.ownerCheck?.deadline == OwnerCheckManager.instant("2026-10-07T12:30:00Z") })
        #expect(ops.statusCalls == 1)
    }

    /// A `vault.held` sent before the latest pass (this phone's check: its deadline less its interval is when it passed;
    /// another device's: the event's `ts`) puts nothing back; one sent after it is taken.
    @Test func aHeldNoticeFromBeforeAPassIsDropped() async throws {
        let ops = FakeOwnerCheckOps()
        let m = managerWithASlowRead(ops, Gate(), slow: 0)
        #expect(try await m.check(pin: "123456", password: "pw", holdOff: nil) == .passed)
        let held = #"{"deadline":"2026-10-06T11:00:00Z","waiting":{"messages":2}}"#
        m.onEvent(event("vault.held", held, ts: now.addingTimeInterval(-60)))
        #expect(m.ownerCheck?.state == .ok)
        #expect(m.heldTs == nil, "its ts is kept only when it is taken")
        m.onEvent(event("vault.held", held, ts: now.addingTimeInterval(60)))
        #expect(m.ownerCheck?.state == .held)
        // Another device's pass, at the event's ts.
        m.onEvent(event("sync.event", #"{"kind":"owner_check","deadline":"2026-10-08T12:00:00Z"}"#, ts: now.addingTimeInterval(300)))
        #expect(m.ownerCheck?.state == .ok)
        m.onEvent(event("vault.held", held, ts: now.addingTimeInterval(200)))
        #expect(m.ownerCheck?.state == .ok)
    }

    /// Reads that overlap: the answer of an older one that arrives after a newer one was applied is dropped, with no read
    /// after it (the newer one is the later word).
    @Test func anOlderReadAnsweringAfterANewerOneIsDropped() async throws {
        let ops = FakeOwnerCheckOps()
        ops.status = #"{"state":"ok","deadline":"2026-10-08T12:00:00Z","interval_seconds":86400}"#
        let gate = Gate()
        let m = managerWithASlowRead(ops, gate)
        let older = Task { try await m.readStatus() }
        await Task.yield()
        #expect(try await m.readStatus().fresh)
        ops.status = #"{"state":"ok","deadline":"2026-10-07T12:00:00Z","interval_seconds":86400}"#
        gate.open()
        let r = try await older.value
        // The newer read's view is the answer: it knew all that this one could.
        #expect(r.fresh && r.view?.deadline == OwnerCheckManager.instant("2026-10-08T12:00:00Z"))
        #expect(m.ownerCheck?.deadline == OwnerCheckManager.instant("2026-10-08T12:00:00Z"))
        #expect(ops.statusCalls == 2)
    }

    /// Without a pass during the read, a held answer is taken as ever.
    @Test func aHeldStatusWithNoPassMeanwhileIsTaken() async throws {
        let ops = FakeOwnerCheckOps()
        ops.status = #"{"state":"held","deadline":"2026-10-06T11:00:00Z","interval_seconds":86400,"failures":2}"#
        let gate = Gate()
        let m = managerWithASlowRead(ops, gate)
        let read = Task { try await m.readStatus() }
        await Task.yield()
        gate.open()
        let r = try await read.value
        #expect(r.fresh && m.ownerCheck?.state == .held)
        #expect(m.estimate == OwnerCheckView.maxFailures - 2)
    }
}
