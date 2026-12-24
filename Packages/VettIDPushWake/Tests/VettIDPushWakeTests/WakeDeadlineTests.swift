import Foundation
import Testing
import VettIDNotify
import VettIDPushSnapshot
@testable import VettIDPushWake

/// After the deadline the work reads nothing more for showing, adds nothing and records nothing, but still erases and removes for a
/// held or locking it collected; the ledger is pruned and saved only after the hand-over.
@Suite(.serialized) struct WakeDeadlineTests {
    /// Counts the coordinated sections entered after ``expire()`` (none is refused).
    final class CountingCoordination: SnapshotCoordination, @unchecked Sendable {
        private let lock = NSLock()
        private var expired = false
        private var after = 0
        var sectionsAfterExpiry: Int { lock.withLock { after } }
        func expire() { lock.withLock { expired = true } }
        func run<T>(creating: Bool, _ body: () throws -> T) throws -> T {
            lock.withLock { if expired { after += 1 } }
            return try body()
        }
    }

    /// A hand-over that tells [onHandOver] before it claims.
    final class ObservedHandOver: WakeHandOver, @unchecked Sendable {
        private let lock = NSLock()
        private var claimed = false
        private(set) var content: WakeNotification?
        var onHandOver: (@Sendable (WakeNotification?) -> Void)?
        var isDone: Bool { lock.withLock { claimed } }
        func handOver(_ notification: WakeNotification?) -> Bool {
            onHandOver?(notification)
            return lock.withLock {
                guard !claimed else { return false }
                claimed = true
                content = notification
                return true
            }
        }
    }

    /// Waits up to [seconds] for the wake's work to end (its relay session is finished last).
    private func waitFinished(_ relay: FakeRelay, _ seconds: TimeInterval = 3) -> Bool {
        let start = Date()
        while Date().timeIntervalSince(start) < seconds {
            if relay.finishes > 0 { return true }
            Thread.sleep(forTimeInterval: 0.01)
        }
        return false
    }

    private func ledger(_ f: WakeFixture) throws -> HandledLedger {
        try f.store.section { try $0.ledger(identity: f.capture.identity, now: f.clock.now(), pruning: false) }
    }

    @Test func afterADeadlineDuringTheCollectNothingIsReadForShowingAddedOrRecorded() throws {
        let counting = CountingCoordination()
        let f = try WakeFixture(coordination: counting)
        try f.openVault()
        try f.message(connection: "c1", id: "m1", text: "hello")
        try f.feed("i1", kind: "message.received", connection: "c1", ref: "m1")
        let center = FakeCenter(delivered: ["vettid.item.named"])
        let processor = WakeProcessor(store: f.store, wrapper: f.wrapper, relay: f.relay, center: center, clock: f.clock)
        let handed = Handed()
        let run = WakeRun(out: handed, budget: 60)
        f.relay.onCollect = {
            counting.expire()
            run.expire()
        }
        run.start { await processor.run(handed) }
        #expect(waitFinished(f.relay))
        #expect(handed.done && handed.content == nil, "the wake's own content")
        #expect(counting.sectionsAfterExpiry == 1, "one section after the deadline, only to judge: \(counting.sectionsAfterExpiry)")
        #expect(center.added.isEmpty && !f.store.wasNotified("i1", now: f.clock.now()))
        #expect(center.sweeps == 0, "the vault is still open: nothing is removed")
    }

    @Test func aHeldCollectedBeforeTheDeadlineIsStillInvalidatedAndSweptButNotRecorded() throws {
        let counting = CountingCoordination()
        let f = try WakeFixture(coordination: counting)
        try f.openVault()
        try f.held(messages: 1, requests: 0, msgID: "h-1")
        let center = FakeCenter(delivered: ["vettid.item.named"])
        let processor = WakeProcessor(store: f.store, wrapper: f.wrapper, relay: f.relay, center: center, clock: f.clock)
        let before = try #require(f.generation)
        let handed = Handed()
        let run = WakeRun(out: handed, budget: 60)
        f.relay.onCollect = {
            counting.expire()
            run.expire()
        }
        run.start { await processor.run(handed) }
        #expect(waitFinished(f.relay))
        // Counted first: the test's own reads below are sections too.
        let sections = counting.sectionsAfterExpiry
        #expect(!f.hasOpen && (f.generation ?? 0) > before, "the open part is erased and the generation raised")
        #expect(center.sweeps >= 1, "the named notifications are removed after the invalidation")
        #expect(sections == 1, "only the invalidation's section: \(sections)")
        #expect(center.added.isEmpty && handed.content == nil)
        #expect(try ledger(f).counts.handled == 0, "not recorded: a later wake takes the held again")
    }

    @Test func aDeadlineDuringAnExtrasAddStopsTheExtrasAndRecordsNothing() throws {
        let counting = CountingCoordination()
        let f = try WakeFixture(coordination: counting)
        try f.openVault()
        // The alarm is the main content; the lock notice and the check notice are the extras.
        try f.feed("a1", kind: "credential.alarm")
        try f.locking(unlockID: "unlock-1", msgID: "l-1")
        try f.held(messages: 1, requests: 0, msgID: "h-1")
        let processor = WakeProcessor(store: f.store, wrapper: f.wrapper, relay: f.relay, center: f.center, clock: f.clock)
        let handed = Handed()
        let run = WakeRun(out: handed, budget: 60)
        f.center.setOnAdd {
            counting.expire()
            run.expire()
        }
        run.start { await processor.run(handed) }
        #expect(waitFinished(f.relay))
        #expect(f.center.added.count == 1, "the first extra only: \(f.center.added.map(\.identifier))")
        let sections = counting.sectionsAfterExpiry
        #expect(sections == 1, "no check before a next add and no hand-over, only the judgment: \(sections)")
        #expect(handed.content == nil)
        let l = try ledger(f)
        #expect(l.counts.handled == 0 && l.counts.notified == 0, "nothing recorded after the deadline")
    }

    @Test func anExtraAddedAfterAnEraseIsRemovedWhenTheDeadlineStopsTheWake() throws {
        let f = try WakeFixture()
        try f.openVault()
        try f.feed("a1", kind: "credential.alarm")
        try f.locking(unlockID: "unlock-1", msgID: "l-1")
        try f.held(messages: 1, requests: 0, msgID: "h-1")
        // A named notification showing (the extra, as the center lists it once added).
        let center = FakeCenter(delivered: ["vettid.item.named"])
        let processor = WakeProcessor(store: f.store, wrapper: f.wrapper, relay: f.relay, center: center, clock: f.clock)
        let handed = Handed()
        let run = WakeRun(out: handed, budget: 60)
        let sweepsAtAdd = Box<Int>(-1)
        center.setOnAdd {
            // The app locks after the check before the add, then the deadline fires.
            try? f.store.section { _ = try $0.invalidate() }
            sweepsAtAdd.update { $0 = center.sweeps }
            run.expire()
        }
        run.start { await processor.run(handed) }
        #expect(waitFinished(f.relay))
        #expect(center.added.count == 1 && handed.content == nil)
        #expect(center.sweeps > sweepsAtAdd.value, "removed after the deadline: \(center.sweeps) vs \(sweepsAtAdd.value) at the add")
    }

    @Test func theContentIsHandedOverBeforeTheLedgerIsPrunedOrSaved() async throws {
        let f = try WakeFixture()
        try f.openVault()
        try f.message(connection: "c1", id: "m1", text: "hello")
        try f.feed("i1", kind: "message.received", connection: "c1", ref: "m1")
        // An entry past its 7 days, which the first record after the hand-over prunes.
        let old = f.clock.now().addingTimeInterval(-8 * 86_400)
        try f.store.section { s in
            var l = try s.ledger(identity: f.capture.identity, now: old)
            l.record(.notified, "old", now: old)
            l.record(.handled, "old-held", now: old)
            try s.save(l)
        }
        let out = ObservedHandOver()
        let atHandOver = Box<(notified: Bool, entries: Int)?>(nil)
        out.onHandOver = { _ in
            let l = try? ledger(f)
            atHandOver.update { $0 = (f.store.wasNotified("i1", now: f.clock.now()), l?.counts.notified ?? -1) }
        }
        await f.processor.run(out)
        #expect(out.content?.identifier == "vettid.item.i1")
        let seen = try #require(atHandOver.value)
        #expect(!seen.notified && seen.entries == 1, "at the hand-over the ledger is still as it was: \(seen)")
        let after = try ledger(f).counts
        #expect(f.store.wasNotified("i1", now: f.clock.now()) && after.notified == 1, "recorded, and the old entry pruned, after: \(after)")
        #expect(after.handled == 0, "the other list is pruned too: \(after)")
    }

    @Test func anExpiryBeforeTheWorkIsKeptStillCancelsIt() throws {
        let handed = Handed()
        let run = WakeRun(out: handed, budget: 60)
        run.expire()
        let cancelled = Box<Bool?>(nil)
        let done = DispatchSemaphore(value: 0)
        run.start {
            try? await Task.sleep(nanoseconds: 100_000_000)
            cancelled.update { $0 = Task.isCancelled }
            done.signal()
        }
        #expect(done.wait(timeout: .now() + 3) == .success)
        #expect(cancelled.value == true && handed.done)
    }
}
