import Foundation
import Testing
import VettIDCrypto
import VettIDNotify
import VettIDPushSnapshot
import VettIDRelay
@testable import VettIDPushWake

/// Where the wake's sweep and its closed form must hold when a section fails or the snapshot changes under it (PUSH-GATEWAY §11.2,
/// IOS-PLAN §6.9).
@Suite struct WakeSweepTests {
    /// Fails the [n]th section (a coordination not obtained) and runs the others.
    final class FailingCoordination: SnapshotCoordination, @unchecked Sendable {
        private let lock = NSLock()
        private var calls = 0
        private let failing: Int

        init(failing: Int) { self.failing = failing }

        func run<T>(creating: Bool, _ body: () throws -> T) throws -> T {
            let n = lock.withLock { () -> Int in
                calls += 1
                return calls
            }
            if n == failing { throw PushSnapshotError.coordinationTimeout }
            return try body()
        }
    }

    private func processor(
        _ f: WakeFixture, center: FakeCenter? = nil, keys: any SnapshotKeyProvider = FixedKey(), _ coordination: any SnapshotCoordination
    ) -> WakeProcessor {
        let store = PushSnapshotStore(
            directory: f.directory, keys: keys, erasingKeys: FixedKey(), wrapper: f.wrapper, coordination: coordination
        )
        return WakeProcessor(store: store, wrapper: f.wrapper, relay: f.relay, center: center ?? f.center, clock: f.clock)
    }

    @Test func aFailedInvalidationSectionStillSweepsTheNamedNotifications() async throws {
        let f = try WakeFixture()
        try f.openVault()
        try f.held(messages: 1, requests: 0, msgID: "h-1")
        let center = FakeCenter(delivered: ["named"])
        // Sections: the first read (the part is open: no sweep yet), the invalidation (not obtained).
        let out = Handed()
        await processor(f, center: center, FailingCoordination(failing: 2)).run(out)
        #expect(center.removed == [["named"]], "swept before the wake's own content")
        #expect(out.done && out.content == nil)
    }

    @Test func theClosedFormHoldsWhenAnOpenPartIsWrittenAfterAFailedInvalidation() async throws {
        let f = try WakeFixture(previews: .namesAndText)
        try f.openVault(previews: .namesAndText)
        try f.feed("m1", kind: "message.received", connection: "c1", ref: "msg-1")
        try f.message(connection: "c1", id: "msg-1", text: "see you at 7")
        try f.held(messages: 1, requests: 0, msgID: "h-1")
        // Sections: the first read, the invalidation (its generation read fails), the plan: a valid open part is back by then.
        let key = WakeConsistencyTests.FlakyKey()
        let coordination = WakeConsistencyTests.HookCoordination()
        coordination.before(2) { key.arm(Set(1 ... 50)) }
        coordination.before(3) { [f] in
            key.arm([])
            if let capture = try? f.store.capture() {
                f.capture = capture
                try? f.openVault(previews: .namesAndText)
            }
        }
        let out = Handed()
        await processor(f, keys: key, coordination).run(out)
        #expect(f.hasOpen, "the part written meanwhile is valid")
        #expect(out.done && out.content == nil, "nothing that names anyone is handed over")
        #expect(f.center.added.isEmpty)
        #expect(!f.store.wasNotified("m1", now: f.clock.now()))
    }

    @Test func nothingIsAddedOnceTheWakeIsHandedOverDuringTheCheckBeforeAnExtra() async throws {
        let f = try WakeFixture()
        try f.openVault()
        try f.held(messages: 1, requests: 0, msgID: "h-1")
        try f.locking(unlockID: "unlock-1", msgID: "l-1")
        // Sections: the first read, the invalidation, the plan, the check before the first extra: the deadline fires during it.
        let out = Handed()
        let coordination = WakeConsistencyTests.HookCoordination()
        coordination.before(4) { _ = out.handOver(nil) }
        await processor(f, coordination).run(out)
        #expect(out.done)
        #expect(f.center.added.isEmpty, "the extra is not added after the hand-over")
    }

    @Test func aWakeThatCollectedUnderAnEarlierIdentityDoesNotEraseTheNewAccountsPart() async throws {
        let f = try WakeFixture()
        try f.openVault()
        try f.held(messages: 1, requests: 0, msgID: "h-1")
        // The app links again while the wake collects: another identity and its own open part.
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
        let current = try #require(try f.store.capture())
        #expect(out.done)
        #expect(f.hasOpen, "the new account's part stays")
        #expect(current.generation == f.capture.generation, "its generation is not raised")
    }

    @Test func extrasShownAfterTheSweepAreSweptAgainWhenThePartIsErasedBeforeTheHandOver() async throws {
        let f = try WakeFixture()
        try f.openVault()
        try f.held(messages: 1, requests: 0, msgID: "h-1")
        try f.feed("m1", kind: "message.received", connection: "c1", ref: "msg-1")
        // Sections: the first read, the invalidation (swept), the plan (the app has opened the vault again: the message is an extra
        // that names Sam), the check before it, the hand-over (the app has erased the part by then).
        let center = FakeCenter(delivered: ["named"])
        let coordination = WakeConsistencyTests.HookCoordination()
        coordination.before(3) { [f] in
            if let capture = try? f.store.capture() {
                f.capture = capture
                try? f.openVault()
            }
        }
        coordination.before(5) { [f] in try? f.store.eraseOpen() }
        let out = Handed()
        await processor(f, center: center, coordination).run(out)
        #expect(center.added.map(\.identifier).contains { $0.contains("m1") }, "the extra naming Sam was shown")
        #expect(center.removed == [["named"], ["named"]], "swept after the extra too")
        #expect(out.done)
    }

    @Test func extrasShownAfterTheSweepAreSweptAgainWhenTheHandOverSectionFails() async throws {
        let f = try WakeFixture()
        try f.openVault()
        try f.held(messages: 1, requests: 0, msgID: "h-1")
        try f.feed("m1", kind: "message.received", connection: "c1", ref: "msg-1")
        // Sections: the first read, the invalidation (swept), the plan (the vault is open again: the message is an extra that names
        // Sam), the check before it, the hand-over (not obtained).
        let center = FakeCenter(delivered: ["named"])
        let coordination = WakeConsistencyTests.HookCoordination()
        coordination.before(3) { [f] in
            if let capture = try? f.store.capture() {
                f.capture = capture
                try? f.openVault()
            }
        }
        coordination.fail(5)
        let out = Handed()
        await processor(f, center: center, coordination).run(out)
        #expect(center.added.map(\.identifier).contains { $0.contains("m1") }, "the extra naming Sam was shown")
        #expect(center.removed == [["named"], ["named"]], "swept after the extra too")
        #expect(out.done)
    }

    @Test func aSweepMadeBeforeTheCollectionDoesNotStandInForTheOneOwedAfterTheInvalidation() async throws {
        let f = try WakeFixture()
        // No open part at the first read: it sweeps, and finds nothing yet. The app opens the vault while the relay is awaited, and a held is collected.
        try f.held(messages: 1, requests: 0, msgID: "h-1")
        let center = FakeCenter()
        f.relay.onCollect = { [f] in
            // The app posts a notification that names someone while the relay is awaited.
            center.show("named")
            if let capture = try? f.store.capture() {
                f.capture = capture
                try? f.openVault()
            }
        }
        let out = Handed()
        await processor(f, center: center, NoCoordination()).run(out)
        #expect(center.removed == [["named"]], "nothing named was showing at the first read: swept once, after the erase")
        #expect(!f.hasOpen)
        #expect(out.done)
    }

    @Test func aSweepMadeBeforeTheCollectionDoesNotStandInWhenTheInvalidationSectionFails() async throws {
        let f = try WakeFixture()
        try f.held(messages: 1, requests: 0, msgID: "h-1")
        let center = FakeCenter()
        f.relay.onCollect = { [f] in
            center.show("named")
            if let capture = try? f.store.capture() {
                f.capture = capture
                try? f.openVault()
            }
        }
        let out = Handed()
        // Sections: the first read (closed: swept), the invalidation (not obtained).
        await processor(f, center: center, FailingCoordination(failing: 2)).run(out)
        #expect(center.removed == [["named"]], "nothing named was showing at the first read: swept once, after it")
        #expect(out.done && out.content == nil)
    }

    @Test func aLedgerSaveThatFailsInTheHandOverSectionStillSweepsAndFallsBack() async throws {
        let f = try WakeFixture()
        try f.openVault()
        try f.held(messages: 1, requests: 0, msgID: "h-1")
        try f.locking(unlockID: "unlock-1", msgID: "l-1")
        // The directory stops accepting writes once the first extra is added: the ledger save of the hand-over throws.
        let dir = f.directory.path
        defer { _ = try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir) }
        let center = FakeCenter(delivered: ["named"])
        center.setOnAdd { _ = try? FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir) }
        let out = Handed()
        await processor(f, center: center, NoCoordination()).run(out)
        #expect(out.done, "the content was handed over before the save failed")
        #expect(out.content?.identifier == "vettid.vault.locked", "the wake's own content, not the fallback")
        #expect(center.removed.count == 2, "swept after the invalidation, and again for what the extras showed")
    }
}
