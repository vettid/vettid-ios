import CryptoKit
import Foundation
import VettIDCrypto
import Testing
import VettIDNotify
import VettIDPushSnapshot
import VettIDRelay
@testable import VettIDPushWake

/// What a wake does when the snapshot changes under it or a read fails inside a section (PUSH-GATEWAY §11.2, IOS-PLAN §6.9).
@Suite struct WakeConsistencyTests {
    /// Runs a closure before the [n]th section is entered.
    final class HookCoordination: SnapshotCoordination, @unchecked Sendable {
        private let lock = NSLock()
        private var calls = 0
        private var hooks: [Int: @Sendable () -> Void] = [:]
        private var failing: Set<Int> = []

        /// The [n]th section is not obtained.
        func fail(_ n: Int) { lock.withLock { _ = failing.insert(n) } }

        func before(_ n: Int, _ hook: @escaping @Sendable () -> Void) { lock.withLock { hooks[n] = hook } }

        func run<T>(creating: Bool, _ body: () throws -> T) throws -> T {
            let (hook, fails): ((@Sendable () -> Void)?, Bool) = lock.withLock {
                calls += 1
                return (hooks[calls], failing.contains(calls))
            }
            hook?()
            if fails { throw PushSnapshotError.coordinationTimeout }
            return try body()
        }
    }

    /// A key that fails the calls numbered in [failing] (counted from the last ``arm(_:)``) and works otherwise.
    final class FlakyKey: SnapshotKeyProvider, @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        private var failing: Set<Int> = []

        func arm(_ calls: Set<Int>) {
            lock.withLock {
                count = 0
                failing = calls
            }
        }

        func key() throws -> SymmetricKey {
            let fail = lock.withLock { () -> Bool in
                count += 1
                return failing.contains(count)
            }
            if fail { throw PushSnapshotError.unavailable }
            return try FixedKey().key()
        }
    }

    private func processor(_ f: WakeFixture, keys: any SnapshotKeyProvider = FixedKey(), _ coordination: any SnapshotCoordination)
        -> WakeProcessor {
        let store = PushSnapshotStore(
            directory: f.directory, keys: keys, erasingKeys: FixedKey(), wrapper: f.wrapper, coordination: coordination
        )
        return WakeProcessor(store: store, wrapper: f.wrapper, relay: f.relay, center: f.center, clock: f.clock)
    }

    private func handledCount(_ f: WakeFixture) throws -> Int {
        try f.store.section { try $0.ledger(identity: f.capture.identity, now: f.clock.now()) }.counts.handled
    }

    @Test func aFailedCaptureReadDuringTheInvalidationStillErasesThePartAndTheWakeShowsTheClosedForm() async throws {
        let f = try WakeFixture(previews: .namesAndText)
        try f.openVault(previews: .namesAndText)
        try f.feed("m1", kind: "message.received", connection: "c1", ref: "msg-1")
        try f.message(connection: "c1", id: "msg-1", text: "see you at 7")
        try f.held(messages: 1, requests: 0, msgID: "h-1")
        // Sections: the first read, the invalidation (its generation read fails), the plan, the hand-over.
        let key = FlakyKey()
        let coordination = HookCoordination()
        coordination.before(2) { key.arm(Set(1 ... 50)) }
        coordination.before(3) { key.arm([]) }
        let out = Handed()
        await processor(f, keys: key, coordination).run(out)
        #expect(!f.hasOpen, "the part is erased though the capture could not be read")
        #expect(out.done && out.content == nil, "nothing that names anyone is handed over")
        #expect(f.center.added.isEmpty)
        #expect(!f.store.wasNotified("m1", now: f.clock.now()))
    }

    @Test func eventsCollectedUnderOneIdentityAreNotShownOrRecordedAgainstAnother() async throws {
        let f = try WakeFixture()
        try f.openVault()
        try f.feed("m1", kind: "message.received", connection: "c1", ref: "msg-1")
        // The app links again while the wake collects: a new identity, its own open part.
        let input = PushKeysInput(
            sessions: f.sessions, relayURL: "https://relay.example", vaultRelayKey: Base64s.encodeStd(f.vaultRelay.publicKey),
            relaySeed: f.seed, previews: .names, unlockID: "unlock-1"
        )
        f.relay.onCollect = { [f] in
            try? f.store.eraseAll()
            if let capture = try? f.store.storeKeys(input) {
                f.capture = capture
                try? f.openVault()
            }
        }
        let out = await f.wake()
        #expect(out.done && out.content == nil, "the wake's own content")
        #expect(f.center.added.isEmpty)
        #expect(!f.store.wasNotified("m1", now: f.clock.now()), "the new ledger is untouched")
        #expect(!FileManager.default.fileExists(atPath: f.directory.appendingPathComponent(PushSnapshotStore.handledName).path))
    }

    @Test func extrasShownBeforeARelinkAreNotRecordedInTheNewLedger() async throws {
        let f = try WakeFixture()
        try f.openVault()
        try f.held(messages: 1, requests: 0, msgID: "h-1")
        try f.locking(unlockID: "unlock-1", msgID: "l-1")
        // The app links again once the check notice is shown: the hand-over then reads another identity's keys part.
        let input = PushKeysInput(
            sessions: f.sessions, relayURL: "https://relay.example", vaultRelayKey: Base64s.encodeStd(f.vaultRelay.publicKey),
            relaySeed: f.seed, previews: .names, unlockID: "unlock-1"
        )
        f.center.setOnAdd { [f] in
            try? f.store.eraseAll()
            if let capture = try? f.store.storeKeys(input) { f.capture = capture }
        }
        let out = await f.wake()
        #expect(out.done && out.content == nil)
        #expect(f.center.added.map(\.identifier) == ["vettid.owner_check.due"], "nothing else was added or handed over")
        #expect(
            !FileManager.default.fileExists(atPath: f.directory.appendingPathComponent(PushSnapshotStore.handledName).path),
            "the new identity's ledger is untouched"
        )
    }

    @Test func extrasShownAreRecordedWhenThePlanInTheHandOverSectionFails() async throws {
        let f = try WakeFixture()
        try f.openVault()
        try f.held(messages: 1, requests: 0, msgID: "h-1")
        try f.locking(unlockID: "unlock-1", msgID: "l-1")
        // Sections: the first read, the invalidation, the plan, the check before the add, the hand-over (its keys read fails), and the
        // record of the extras follows inside that section.
        let key = FlakyKey()
        let coordination = HookCoordination()
        coordination.before(5) { key.arm([1]) }
        let out = Handed()
        await processor(f, keys: key, coordination).run(out)
        #expect(out.done && out.content == nil)
        #expect(f.center.added.map(\.identifier) == ["vettid.owner_check.due"])
        #expect(try handledCount(f) == 1, "the check notice shown is recorded")
    }

    @Test func aPartErasedBetweenThePlanAndTheHandOverNamesNoOne() async throws {
        let f = try WakeFixture(previews: .namesAndText)
        try f.openVault(previews: .namesAndText)
        try f.feed("m1", kind: "message.received", connection: "c1", ref: "msg-1")
        try f.message(connection: "c1", id: "msg-1", text: "see you at 7")
        // Sections: the first read, the plan, the hand-over: the app erases the part right before the last.
        let coordination = HookCoordination()
        coordination.before(3) { [f] in try? f.store.eraseOpen() }
        let out = Handed()
        await processor(f, coordination).run(out)
        #expect(out.done && out.content == nil, "the item that would name Sam is not shown")
        #expect(!f.store.wasNotified("m1", now: f.clock.now()))
    }

    @Test func anExtraIsNotAddedOnceTheSnapshotNoLongerAllowsWhatItWasBuiltFor() async throws {
        let f = try WakeFixture()
        try f.held(messages: 1, requests: 0, msgID: "h-1")
        try f.locking(unlockID: "unlock-1", msgID: "l-1")
        try f.feed("m1", kind: "message.received", connection: "c1", ref: "msg-1")
        try f.openVault()
        // Sections: the first read, the invalidation, the plan (the app has opened the vault again by then), the check before the
        // first extra (the app has erased the part again).
        let coordination = HookCoordination()
        coordination.before(3) { [f] in
            if let capture = try? f.store.capture() {
                f.capture = capture
                try? f.openVault()
            }
        }
        coordination.before(4) { [f] in try? f.store.eraseOpen() }
        let out = Handed()
        await processor(f, coordination).run(out)
        #expect(out.done)
        #expect(f.center.added.isEmpty, "nothing is added after the part is gone")
    }
}
