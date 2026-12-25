import Foundation
import Testing
import UserNotifications
import VettIDNotify
import VettIDPushSnapshot
import VettIDRelay
@testable import VettIDPushWake

/// The order and the recording of what the wake shows, and what a failure leaves (the hand-over's rules).
@Suite struct WakeReviewTests {
    private func alarmItem(_ f: WakeFixture) throws { try f.feed("a1", kind: "credential.alarm") }

    /// Makes the generation file unchangeable (a save onto it fails), and back.
    private func lockGeneration(_ f: WakeFixture, _ locked: Bool) throws {
        let url = f.directory.appendingPathComponent(PushSnapshotStore.generationName)
        try FileManager.default.setAttributes([.immutable: locked], ofItemAtPath: url.path)
    }

    @Test func theExtrasAreAddedAndWaitedForBeforeTheMainContentIsHandedOver() async throws {
        let f = try WakeFixture()
        try f.openVault()
        try f.held(messages: 1, requests: 0, msgID: "h-1")
        try f.locking(unlockID: "unlock-1", msgID: "l-1")
        let out = Handed()
        let doneAtAdd = Box<[Bool]>([])
        f.center.setOnAdd { doneAtAdd.update { $0.append(out.done) } }
        await f.processor.run(out)
        #expect(out.content?.category == .security && f.center.added.map(\.identifier) == ["vettid.owner_check.due"])
        #expect(doneAtAdd.value == [false], "the extra was added before the hand-over")
    }

    @Test func aFailedAddShowsNothingAndRecordsNothingButTheMainContentStillShows() async throws {
        let f = try WakeFixture()
        try f.openVault()
        try alarmItem(f)
        try f.held(messages: 1, requests: 0, msgID: "h-1")
        f.center.failAdds = true
        let out = await f.wake()
        #expect(f.center.added.isEmpty && out.content?.identifier == "vettid.item.a1")
        #expect(out.done)
        // The main content's own item is recorded; the extra (a notice) has nothing to record.
        #expect(f.store.wasNotified("a1", now: f.clock.now()))
    }

    @Test func theSecurityAlarmComesBeforeTheLockNoticeForTheMainContent() async throws {
        let f = try WakeFixture()
        try f.openVault()
        try f.locking(unlockID: "unlock-1", msgID: "l-1")
        try alarmItem(f)
        let out = await f.wake()
        #expect(out.content?.identifier == "vettid.item.a1")
        #expect(f.center.added.map(\.identifier) == ["vettid.vault.locked"])
    }

    @Test func noNoticeIsShownForAnEventNotRecordedAsHandled() async throws {
        let f = try WakeFixture()
        try f.openVault()
        try FileManager.default.removeItem(at: f.directory.appendingPathComponent(PushSnapshotStore.generationName))
        try f.locking(unlockID: "unlock-1", msgID: "l-1")
        let out = await f.wake()
        #expect(out.content == nil && f.center.added.isEmpty, "no generation file: nothing recorded, so no notice")
    }

    @Test func anEventTheDeadlineHandedOverBeforeIsNotRecordedSoALaterWakeShowsItsNotice() async throws {
        let f = try WakeFixture()
        try f.openVault()
        try f.locking(unlockID: "unlock-1", msgID: "l-1")
        let early = Handed()
        _ = early.handOver(nil)
        await f.processor.run(early)
        #expect(f.center.added.isEmpty)
        let later = await f.wake()
        #expect(later.content?.identifier == "vettid.vault.locked", "the event was taken again")
    }

    @Test func aFailedGenerationSaveInTheFirstReadStillSweepsTheNamedNotificationsBeforeTheFallback() async throws {
        let f = try WakeFixture()
        try f.openVault(expires: -10)
        try lockGeneration(f, true)
        defer { try? lockGeneration(f, false) }
        let center = FakeCenter(delivered: ["named-1"])
        let out = Handed()
        await WakeProcessor(store: f.store, wrapper: f.wrapper, relay: f.relay, center: center, clock: f.clock).run(out)
        #expect(center.removed == [["named-1"]] && out.done && out.content == nil)
    }

    @Test func aFailedGenerationSaveDuringTheInvalidationRecordsNothingShowsNoNamesAndTheEventIsTakenAgain() async throws {
        let f = try WakeFixture()
        try f.openVault()
        try f.feed("m1", kind: "message.received", connection: "c1")
        try f.locking(unlockID: "unlock-1", msgID: "l-1")
        try lockGeneration(f, true)
        let out = await f.wake()
        try lockGeneration(f, false)
        #expect(out.done && f.center.added.isEmpty && out.content?.names != true)
        #expect(!f.hasOpen, "the part is deleted all the same")
        let ledger = try f.store.section { try $0.ledger(identity: f.capture.identity, now: f.clock.now()) }
        #expect(ledger.counts.handled == 0)
        let again = await f.wake()
        #expect(again.content?.identifier == "vettid.vault.locked")
    }

    @Test func theRelaySessionIsFinishedWhenTheWakeIsOverWhateverHappened() async throws {
        let f = try WakeFixture()
        try f.openVault()
        f.relay.failure = PushSnapshotError.unavailable
        await f.wake()
        #expect(f.relay.finishes == 1)
        f.relay.failure = nil
        await f.wake()
        #expect(f.relay.finishes == 2)
    }

    /// Fails the [failing]th section only.
    final class FailingNth: SnapshotCoordination, @unchecked Sendable {
        private let lock = NSLock()
        private var calls = 0
        let failing: Int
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

    private func handledCount(_ f: WakeFixture) throws -> Int {
        try f.store.section { try $0.ledger(identity: f.capture.identity, now: f.clock.now()) }.counts.handled
    }

    @Test func anEventWhoseNoticeCouldNotBeAddedIsNotRecordedSoALaterWakeShowsIt() async throws {
        let f = try WakeFixture()
        try f.openVault()
        try f.held(messages: 1, requests: 0, msgID: "h-1")
        try f.locking(unlockID: "unlock-1", msgID: "l-1")
        f.center.failAdds = true
        let first = await f.wake()
        #expect(first.content?.identifier == "vettid.vault.locked" && f.center.added.isEmpty)
        #expect(try handledCount(f) == 1, "the lock was shown; the check notice was not")
        f.center.failAdds = false
        let later = await f.wake()
        #expect(later.content?.identifier == "vettid.owner_check.due", "the check notice comes on a later wake")
    }

    @Test func aDeadlineThatFiresWhileTheExtrasAreAddedLeavesTheMainNoticeUnrecorded() async throws {
        let f = try WakeFixture()
        try f.openVault()
        try f.held(messages: 1, requests: 0, msgID: "h-1")
        try f.locking(unlockID: "unlock-1", msgID: "l-1")
        let out = Handed()
        f.center.setOnAdd { _ = out.handOver(nil) }
        await f.processor.run(out)
        #expect(out.content == nil && f.center.added.count == 1)
        #expect(try handledCount(f) == 0, "nothing is recorded once the deadline's fallback was handed over")
        let later = await f.wake()
        #expect(later.content?.identifier == "vettid.vault.locked", "the lock notice comes on a later wake")
    }

    @Test func extrasShownAreRecordedEvenWhenTheHandOverSectionFails() async throws {
        let f = try WakeFixture()
        try f.openVault()
        try f.held(messages: 1, requests: 0, msgID: "h-1")
        try f.locking(unlockID: "unlock-1", msgID: "l-1")
        // Sections: the first read, the invalidation, the plan, the check before the add, the hand-over (fails), the record of what was shown.
        let failing = PushSnapshotStore(
            directory: f.directory, keys: FixedKey(), wrapper: f.wrapper, coordination: FailingNth(failing: 5)
        )
        let out = Handed()
        await WakeProcessor(store: failing, wrapper: f.wrapper, relay: f.relay, center: f.center, clock: f.clock).run(out)
        #expect(out.done && out.content == nil && f.center.added.map(\.identifier) == ["vettid.owner_check.due"])
        #expect(try handledCount(f) == 1, "the check notice shown is recorded")
    }

    /// The app erases the open part after the extension read it and before it hands over: nothing names anyone.
    final class ErasingRelay: WakeRelaySource, @unchecked Sendable {
        let inner: FakeRelay
        let erase: @Sendable () throws -> Void
        init(_ inner: FakeRelay, erase: @escaping @Sendable () throws -> Void) {
            self.inner = inner
            self.erase = erase
        }

        func collect(relayURL: String, relaySeed: [UInt8]) async throws -> [RelayMessage] {
            try erase()
            return try await inner.collect(relayURL: relayURL, relaySeed: relaySeed)
        }
    }

    @Test func anOpenPartErasedBetweenTheReadAndTheHandOverShowsNoNames() async throws {
        let f = try WakeFixture()
        try f.openVault()
        try f.feed("m1", kind: "message.received", connection: "c1")
        let relay = ErasingRelay(f.relay) { try f.store.section { _ = try $0.invalidate() } }
        let out = Handed()
        await WakeProcessor(store: f.store, wrapper: f.wrapper, relay: relay, center: f.center, clock: f.clock).run(out)
        // The part is gone when the hand-over reads: the item is not shown (only the wake's own content), and nothing names anyone.
        #expect(out.done && out.content == nil && f.center.added.isEmpty)
    }
}

/// `SystemHandOver` and `WakeExtensionHost`, exercised directly.
@Suite struct WakeHostTests {
    @Test func theFirstHandOverWinsAndASecondIsIgnored() {
        let original = UNMutableNotificationContent()
        original.title = "original"
        let delivered = Box<[String]>([])
        let out = SystemHandOver(original: original) { c in delivered.update { $0.append(c.title) } }
        #expect(!out.isDone)
        let note = WakeNotification(identifier: "i", category: .messages, title: "mine")
        #expect(out.handOver(note))
        #expect(!out.handOver(nil) && !out.handOver(note))
        #expect(out.isDone && delivered.value == ["mine"])
        let fallback = SystemHandOver(original: original) { c in delivered.update { $0.append(c.title) } }
        #expect(fallback.handOver(nil) && !fallback.handOver(note))
        #expect(delivered.value == ["mine", "original"])
    }

    @Test func theHostHandsOverTheOriginalOnceForANonWakeAndAnExpiryAddsNothing() {
        let content = UNMutableNotificationContent()
        content.title = "as it came"
        let request = UNNotificationRequest(identifier: "r", content: content, trigger: nil)
        let delivered = Box<[String]>([])
        let host = WakeExtensionHost()
        host.didReceive(request) { c in delivered.update { $0.append(c.title) } }
        host.timeWillExpire()
        host.timeWillExpire()
        #expect(delivered.value == ["as it came"])
    }

    @Test func aWakeWithNoGroupsOfItsOwnBundleGetsTheFallbackOnceAndExpiryIsIgnored() {
        let content = UNMutableNotificationContent()
        content.title = "fallback"
        content.userInfo = ["aps": ["alert": ["loc-key": PushPayload.wakeKey]]]
        let request = UNNotificationRequest(identifier: "r", content: content, trigger: nil)
        let delivered = Box<[String]>([])
        let host = WakeExtensionHost()
        host.didReceive(request) { c in delivered.update { $0.append(c.title) } }
        host.timeWillExpire()
        #expect(delivered.value == ["fallback"])
    }
}

final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T
    init(_ value: T) { stored = value }
    var value: T { lock.withLock { stored } }
    func update(_ f: (inout T) -> Void) { lock.withLock { f(&stored) } }
}
