import Foundation
import Testing
@testable import VettIDData
import VettIDCrypto
import VettIDKeys
import VettIDVault

/// A `vault.status` read sent before a check that passed since (vettid-android `OwnerCheckManager.readStatus`): a held or
/// due answer it brings is the state the pass ended, and is dropped.
@MainActor
@Suite struct OwnerCheckStaleStatusTests {
    let now = OwnerCheckManager.instant("2026-10-06T12:00:00Z")!
    typealias Gate = OwnerCheckManagerTests.Gate

    @MainActor
    final class Calls {
        var n = 0
    }

    func event(_ type: String, _ body: String) -> VaultMessage {
        VaultMessage(inner: Inner(id: Ulid.new(), type: type, ts: now, body: Array(body.utf8)))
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

    /// The same for a check passed on another device (`sync.event{owner_check}`): every pass counts.
    @Test func aHeldStatusReadBeforeAnotherDevicesPassIsDropped() async throws {
        let ops = FakeOwnerCheckOps()
        ops.status = #"{"state":"ok","deadline":"2026-10-07T11:00:00Z","interval_seconds":86400}"#
        let gate = Gate()
        let m = managerWithASlowRead(ops, gate, slow: 2)
        try await m.refreshOwnerCheck()
        ops.status = #"{"state":"due","deadline":"2026-10-06T11:00:00Z","interval_seconds":86400,"hold":false}"#
        let read = Task { try await m.readStatus() }
        await Task.yield()
        m.onEvent(event("sync.event", #"{"kind":"owner_check","deadline":"2026-10-07T13:00:00Z"}"#))
        gate.open()
        let r = try await read.value
        #expect(!r.fresh)
        #expect(m.ownerCheck?.state == .ok && m.ownerCheck?.deadline == OwnerCheckManager.instant("2026-10-07T13:00:00Z"))
    }

    /// A status read before a pass that answers an open state is not dropped: it says nothing the pass ended.
    @Test func anOpenStatusReadBeforeAPassStillApplies() async throws {
        let ops = FakeOwnerCheckOps()
        ops.status = #"{"state":"ok","deadline":"2026-10-08T12:00:00Z","interval_seconds":86400}"#
        let gate = Gate()
        let m = managerWithASlowRead(ops, gate)
        let read = Task { try await m.readStatus() }
        await Task.yield()
        #expect(try await m.check(pin: "123456", password: "pw", holdOff: nil) == .passed)
        gate.open()
        let r = try await read.value
        #expect(r.fresh)
        #expect(m.ownerCheck?.deadline == OwnerCheckManager.instant("2026-10-08T12:00:00Z"))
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
