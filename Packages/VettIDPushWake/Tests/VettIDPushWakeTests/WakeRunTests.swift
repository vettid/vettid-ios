// swiftlint:disable line_length
import CryptoKit
import Foundation
import Testing
import VettIDNotify
import VettIDPushSnapshot
import VettIDRelay
@testable import VettIDPushWake

/// Blocks the calling thread (a blocking call the async checker cannot see through).
private func park(_ gate: DispatchSemaphore) { gate.wait() }

/// Whatever blocks, the wake's own content is handed over once, within the budget; an expiry hands it over at once.
@Suite(.serialized) struct WakeRunTests {
    /// Waits up to [seconds] for [handed] to be done.
    private func waitDone(_ handed: Handed, _ seconds: TimeInterval) -> TimeInterval? {
        let start = Date()
        while Date().timeIntervalSince(start) < seconds {
            if handed.done { return Date().timeIntervalSince(start) }
            Thread.sleep(forTimeInterval: 0.01)
        }
        return nil
    }

    /// A coordination that never returns (the thread is parked for good).
    struct HangingCoordination: SnapshotCoordination {
        let gate: DispatchSemaphore
        func run<T>(creating: Bool, _ body: () throws -> T) throws -> T {
            gate.wait()
            throw PushSnapshotError.coordinationTimeout
        }
    }

    struct HangingKey: SnapshotKeyProvider {
        let gate: DispatchSemaphore
        func key() throws -> SymmetricKey {
            gate.wait()
            throw PushSnapshotError.unavailable
        }
    }

    final class HangingRelay: WakeRelaySource, @unchecked Sendable {
        func collect(relayURL: String, relaySeed: [UInt8]) async throws -> [RelayMessage] {
            await withCheckedContinuation { (_: CheckedContinuation<Void, Never>) in }
            return []
        }
    }

    @Test func aCoordinationThatNeverReturnsHandsOverTheFallbackWithinTheBudget() throws {
        let gate = DispatchSemaphore(value: 0)
        defer { for _ in 0..<4 { gate.signal() } }
        let f = try WakeFixture()
        try f.openVault()
        let hung = PushSnapshotStore(directory: f.directory, keys: FixedKey(), wrapper: f.wrapper, coordination: HangingCoordination(gate: gate))
        let processor = WakeProcessor(store: hung, wrapper: f.wrapper, relay: f.relay, center: f.center, clock: f.clock)
        let handed = Handed()
        let run = WakeRun(out: handed, budget: 0.5)
        run.start { await processor.run(handed) }
        let took = try #require(waitDone(handed, 3))
        #expect(took >= 0.4 && handed.content == nil && handed.calls >= 1)
    }

    @Test func aCollectThatNeverReturnsHandsOverTheFallbackWithinTheBudget() throws {
        let f = try WakeFixture()
        try f.openVault()
        let processor = WakeProcessor(store: f.store, wrapper: f.wrapper, relay: HangingRelay(), center: f.center, clock: f.clock)
        let handed = Handed()
        let run = WakeRun(out: handed, budget: 0.5)
        run.start { await processor.run(handed) }
        let took = try #require(waitDone(handed, 3))
        #expect(took >= 0.4 && handed.content == nil)
    }

    @Test func aKeychainReadThatBlocksHandsOverTheFallbackWithinTheBudget() throws {
        let f = try WakeFixture()
        try f.openVault()
        let gate = DispatchSemaphore(value: 0)
        defer { for _ in 0..<4 { gate.signal() } }
        let blocked = PushSnapshotStore(directory: f.directory, keys: HangingKey(gate: gate), wrapper: f.wrapper, coordination: NoCoordination())
        let processor = WakeProcessor(store: blocked, wrapper: f.wrapper, relay: f.relay, center: f.center, clock: f.clock)
        let handed = Handed()
        let run = WakeRun(out: handed, budget: 0.5)
        run.start { await processor.run(handed) }
        let took = try #require(waitDone(handed, 3))
        #expect(took >= 0.4 && handed.content == nil)
    }

    @Test func theDeadlineDoesNotNeedAFreeThreadOfTheCooperativePool() throws {
        let gate = DispatchSemaphore(value: 0)
        defer { for _ in 0..<200 { gate.signal() } }
        // Every thread the pool will give is parked.
        for _ in 0..<200 { Task.detached { park(gate) } }
        Thread.sleep(forTimeInterval: 0.2)
        let handed = Handed()
        let run = WakeRun(out: handed, budget: 0.3)
        run.start { park(gate) }
        #expect(waitDone(handed, 3) != nil)
    }

    @Test func anExpiryHandsOverAtOnceAndFinishedWorkStopsTheDeadline() throws {
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let handed = Handed()
        let run = WakeRun(out: handed, budget: 60)
        run.start { park(gate) }
        let start = Date()
        run.expire()
        #expect(handed.done && Date().timeIntervalSince(start) < 0.5)
        // Work that finishes and hands over first: the deadline hands over nothing more.
        let first = Handed()
        let quick = WakeRun(out: first, budget: 0.3)
        quick.start { _ = first.handOver(nil) }
        Thread.sleep(forTimeInterval: 0.6)
        #expect(first.calls == 1, "calls \(first.calls)")
        withExtendedLifetime(quick) {}
    }
}
// swiftlint:enable line_length
