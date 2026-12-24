import Foundation
import Testing
import VettIDNotify
import VettIDPushSnapshot
@testable import VettIDPushWake

/// The extras are checked and submitted inside one coordinated section (IOS-PLAN §6.9), the stops after the deadline, and what is not
/// recorded once the deadline's fallback was handed over.
@Suite(.serialized) struct WakeSectionTests {
    /// Tracks whether a section is held, counts the sections entered, and runs a hook before the [n]th is entered (outside it).
    final class ProbeCoordination: SnapshotCoordination, @unchecked Sendable {
        private let lock = NSLock()
        private var depth = 0
        private var calls = 0
        private var hooks: [Int: @Sendable () -> Void] = [:]
        private var everyEntry: (@Sendable (Int) -> Void)?
        var isHeld: Bool { lock.withLock { depth > 0 } }
        /// The number of the section entered last.
        var current: Int { lock.withLock { calls } }
        func before(_ n: Int, _ hook: @escaping @Sendable () -> Void) { lock.withLock { hooks[n] = hook } }
        /// Runs [hook] before every section, with the number of that section.
        func beforeEach(_ hook: @escaping @Sendable (Int) -> Void) { lock.withLock { everyEntry = hook } }

        func run<T>(creating: Bool, _ body: () throws -> T) throws -> T {
            let n = lock.withLock { () -> Int in
                calls += 1
                return calls
            }
            let (hook, each) = lock.withLock { (hooks[n], everyEntry) }
            hook?()
            each?(n)
            lock.withLock { depth += 1 }
            defer { lock.withLock { depth -= 1 } }
            return try body()
        }
    }

    private func counts(_ f: WakeFixture) throws -> (notified: Int, handled: Int) {
        let c = try f.store.section { try $0.ledger(identity: f.capture.identity, now: f.clock.now(), pruning: false) }.counts
        return (c.notified, c.handled)
    }

    private func waitFinished(_ relay: FakeRelay, _ seconds: TimeInterval = 3) -> Bool {
        let start = Date()
        while Date().timeIntervalSince(start) < seconds {
            if relay.finishes > 0 { return true }
            Thread.sleep(forTimeInterval: 0.01)
        }
        return false
    }

    /// A processor over the fixture's files with [coordination] (the fixture's own store stays free of it).
    private func processor(
        _ f: WakeFixture, center: FakeCenter? = nil, keys: any SnapshotKeyProvider = FixedKey(), _ c: any SnapshotCoordination
    ) -> WakeProcessor {
        let store = PushSnapshotStore(directory: f.directory, keys: keys, erasingKeys: FixedKey(), wrapper: f.wrapper, coordination: c)
        return WakeProcessor(store: store, wrapper: f.wrapper, relay: f.relay, center: center ?? f.center, clock: f.clock)
    }

    /// A hold and a lock, as one wake gets them: the lock notice is the main content and the check notice the one extra.
    private func heldAndLocking(_ f: WakeFixture) throws {
        try f.openVault()
        try f.held(messages: 1, requests: 0, msgID: "h-1")
        try f.locking(unlockID: "unlock-1", msgID: "l-1")
    }

    /// A hold (its check notice is the main content) and a message from a named connection (the extra). The invalidation closes the
    /// vault, so the extra carries a name only where the app opens it again before the plan reads the snapshot: the hook does,
    /// before the plan's section, which is the third.
    private func heldAndNamedMessage(_ f: WakeFixture, _ coordination: ProbeCoordination, erase: Bool) throws {
        try f.openVault()
        try f.held(messages: 1, requests: 0, msgID: "h-1")
        try f.message(connection: "c1", id: "m1", text: "hello")
        try f.feed("i1", kind: "message.received", connection: "c1", ref: "m1")
        // Sections: the first read, the invalidation, the plan, the check of the extra.
        coordination.before(3) { [f] in
            guard let capture = try? f.store.capture() else { return }
            f.capture = capture
            try? f.openVault()
        }
        if erase { coordination.before(4) { [f] in try? f.store.section { _ = try $0.invalidate() } } }
    }

    // MARK: The stops

    @Test func theStopAfterTheInvalidationEntersNoMoreSections() throws {
        let counting = WakeDeadlineTests.CountingCoordination()
        let f = try WakeFixture(coordination: counting)
        try f.openVault()
        try f.held(messages: 1, requests: 0, msgID: "h-1")
        let center = FakeCenter(delivered: ["vettid.item.named"])
        let processor = WakeProcessor(store: f.store, wrapper: f.wrapper, relay: f.relay, center: center, clock: f.clock)
        let handed = Handed()
        let run = WakeRun(out: handed, budget: 60)
        // The deadline fires while the invalidation's sweep removes the named notifications.
        center.setOnRemove {
            counting.expire()
            run.expire()
        }
        run.start { await processor.run(handed) }
        #expect(waitFinished(f.relay))
        #expect(counting.sectionsAfterExpiry == 0, "no plan after the invalidation: \(counting.sectionsAfterExpiry)")
        #expect(center.added.isEmpty && handed.content == nil)
    }

    @Test func theStopAfterTheExtrasEntersOnlyTheJudgingSection() throws {
        let counting = WakeDeadlineTests.CountingCoordination()
        let f = try WakeFixture(coordination: counting)
        try f.openVault()
        // The alarm is the main content; the lock notice is the one extra.
        try f.feed("a1", kind: "credential.alarm")
        try f.locking(unlockID: "unlock-1", msgID: "l-1")
        let processor = WakeProcessor(store: f.store, wrapper: f.wrapper, relay: f.relay, center: f.center, clock: f.clock)
        let handed = Handed()
        let run = WakeRun(out: handed, budget: 60)
        // The deadline fires at the last extra's add: the loop ends by itself, only the stop after it holds the hand-over back.
        f.center.setOnAdd {
            counting.expire()
            run.expire()
        }
        run.start { await processor.run(handed) }
        #expect(waitFinished(f.relay))
        let sections = counting.sectionsAfterExpiry
        #expect(f.center.added.count == 1 && handed.content == nil)
        #expect(sections == 1, "only the judgment, no hand-over section: \(sections)")
        #expect(handed.calls == 1, "the main content is not offered after the deadline's fallback: \(handed.calls)")
        #expect(try counts(f) == (0, 0))
    }

    @Test func aDeadlineInsideTheExtrasCheckSectionAddsNothingAndRecordsNothing() throws {
        let coordination = ProbeCoordination()
        let f = try WakeFixture()
        try f.openVault()
        try f.feed("a1", kind: "credential.alarm")
        try f.locking(unlockID: "unlock-1", msgID: "l-1")
        try f.held(messages: 1, requests: 0, msgID: "h-1")
        let processor = processor(f, coordination)
        let handed = Handed()
        let run = WakeRun(out: handed, budget: 60)
        // Two extras. The deadline fires while the second one's section is being entered (the coordination wait).
        let fired = Box<Bool>(false)
        coordination.beforeEach { [center = f.center] _ in
            guard center.added.count == 1, !fired.value else { return }
            fired.update { $0 = true }
            run.expire()
        }
        run.start { await processor.run(handed) }
        #expect(waitFinished(f.relay))
        #expect(fired.value, "the deadline fired in the second check")
        #expect(f.center.added.count == 1, "only the first extra: \(f.center.added.map(\.identifier))")
        #expect(handed.content == nil)
        #expect(try counts(f) == (0, 0), "nothing recorded")
    }

    // MARK: The check is read afresh, inside the section

    @Test func anExtraThatNamesSomeoneIsAddedWhenNothingChangedSinceThePlan() async throws {
        let coordination = ProbeCoordination()
        let f = try WakeFixture()
        try heldAndNamedMessage(f, coordination, erase: false)
        let out = Handed()
        await processor(f, coordination).run(out)
        let extra = try #require(f.center.added.first)
        #expect(f.center.added.count == 1 && extra.names, "the extra carries a name: \(extra.identifier)")
        #expect(out.content?.identifier == "vettid.owner_check.due")
    }

    /// The extra is checked and submitted in the same section, the fourth: no section between them where an erase could land.
    @Test func theExtraIsSubmittedInTheSectionThatCheckedIt() async throws {
        let coordination = ProbeCoordination()
        let f = try WakeFixture()
        try heldAndNamedMessage(f, coordination, erase: false)
        f.center.setHeldProbe { coordination.isHeld && coordination.current == 4 }
        await processor(f, coordination).run(Handed())
        #expect(f.center.added.count == 1)
        #expect(f.center.submittedHeld == [true], "submitted in the extra's own check section: \(f.center.submittedHeld)")
    }

    /// An add the system never answers: the deadline's cancellation answers it, so the wake still ends.
    @Test func aCancelledWaitForAnAnswerThatNeverComesEndsWithFalse() async {
        let pending = WakeAddResult()
        let wait = Task { await pending.value() }
        try? await Task.sleep(for: .milliseconds(50))
        wait.cancel()
        #expect(await wait.value == false)
    }

    @Test func anEraseAfterThePlanKeepsAnExtraThatNamesSomeoneFromBeingAdded() async throws {
        let coordination = ProbeCoordination()
        let f = try WakeFixture()
        try heldAndNamedMessage(f, coordination, erase: true)
        let out = Handed()
        await processor(f, coordination).run(out)
        #expect(!f.hasOpen, "the app's erase landed before the extra's section")
        #expect(f.center.added.isEmpty, "the extra, planned with names, was not added: \(f.center.added.map(\.identifier))")
        #expect(out.done)
    }

    // MARK: The submit is inside the section, and the answer is kept

    @Test func theAddIsSubmittedWhileTheSectionIsHeld() async throws {
        let coordination = ProbeCoordination()
        let f = try WakeFixture()
        try heldAndLocking(f)
        f.center.setHeldProbe { coordination.isHeld }
        let out = Handed()
        await processor(f, coordination).run(out)
        #expect(f.center.added.count == 1)
        #expect(f.center.submittedHeld == [true], "the center saw a held section: \(f.center.submittedHeld)")
    }

    @Test func anAnswerThatArrivesBeforeTheWaitStartsIsTaken() throws {
        let box = WakeAddResult()
        box.complete(true)
        box.complete(false)
        let got = Box<Bool?>(nil)
        let done = DispatchSemaphore(value: 0)
        Task {
            let value = await box.value()
            got.update { $0 = value }
            done.signal()
        }
        #expect(done.wait(timeout: .now() + 3) == .success)
        #expect(got.value == true, "the first answer stands, once")
    }

    @Test func anExtraWhoseAnswerCameInsideTheSubmitIsStillShownAndRecorded() throws {
        let f = try WakeFixture()
        try heldAndLocking(f)
        f.center.completesEarly = true
        let out = Handed()
        let done = DispatchSemaphore(value: 0)
        Task {
            await f.processor.run(out)
            done.signal()
        }
        #expect(done.wait(timeout: .now() + 3) == .success)
        #expect(f.center.added.count == 1)
        #expect(try counts(f).handled == 2, "the extra and the main content are recorded: the early answer was taken")
    }

    @Test func anExtraWhoseAnswerComesLaterIsShownAndRecordedToo() throws {
        let f = try WakeFixture()
        try heldAndLocking(f)
        f.center.completesEarly = false
        let out = Handed()
        let done = DispatchSemaphore(value: 0)
        Task {
            await f.processor.run(out)
            done.signal()
        }
        #expect(done.wait(timeout: .now() + 3) == .success)
        #expect(try counts(f).handled == 2)
    }

    // MARK: Nothing is recorded once the deadline's fallback was handed over

    @Test func whenTheFallbackWonBeforeTheHandOverSectionNothingIsRecordedOrSaved() async throws {
        let f = try WakeFixture()
        try heldAndLocking(f)
        let out = Handed()
        // The deadline's fallback is handed over while the extra is added (the work is not cancelled, so it goes on to the hand-over).
        f.center.setOnAdd { _ = out.handOver(nil) }
        await f.processor.run(out)
        #expect(f.center.added.count == 1 && out.content == nil)
        #expect(try counts(f) == (0, 0), "not the extra, not the main content")
        #expect(!FileManager.default.fileExists(atPath: f.directory.appendingPathComponent(PushSnapshotStore.handledName).path))
    }

    @Test func whenThePlanFailsInTheHandOverSectionAfterTheDeadlineNothingIsRecorded() async throws {
        let f = try WakeFixture()
        try f.openVault()
        try f.held(messages: 1, requests: 0, msgID: "h-1")
        try f.locking(unlockID: "unlock-1", msgID: "l-1")
        // Sections: the first read, the invalidation, the plan, the check of the extra, the hand-over (its keys read fails).
        let key = WakeConsistencyTests.FlakyKey()
        let coordination = WakeConsistencyTests.HookCoordination()
        coordination.before(5) { key.arm([1]) }
        let out = Handed()
        f.center.setOnAdd { _ = out.handOver(nil) }
        await processor(f, keys: key, coordination).run(out)
        #expect(f.center.added.map(\.identifier) == ["vettid.owner_check.due"] && out.content == nil)
        #expect(try counts(f) == (0, 0), "the check notice shown is not recorded")
    }

    @Test func whenTheHandOverSectionFailsAfterTheDeadlineTheExtrasAreNotRecorded() async throws {
        let f = try WakeFixture()
        try f.openVault()
        try f.held(messages: 1, requests: 0, msgID: "h-1")
        try f.locking(unlockID: "unlock-1", msgID: "l-1")
        // The hand-over section (the fifth) is not obtained.
        let coordination = WakeConsistencyTests.HookCoordination()
        coordination.fail(5)
        let out = Handed()
        f.center.setOnAdd { _ = out.handOver(nil) }
        await processor(f, coordination).run(out)
        #expect(f.center.added.map(\.identifier) == ["vettid.owner_check.due"] && out.content == nil)
        #expect(try counts(f) == (0, 0))
    }
}
