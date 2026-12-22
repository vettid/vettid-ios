// swiftlint:disable line_length
import Foundation
import Testing
import VettIDNotify
import VettIDPushSnapshot
import VettIDRelay
@testable import VettIDPushWake

/// The wake end to end over fakes of the relay, the notification center and the clocks, with real files and a real session
/// (PUSH-GATEWAY §11.2, IOS-PLAN §6.9, 0.1.98).
@Suite struct WakeProcessorTests {
    // MARK: Collecting and the Content rules

    @Test func aMessageIsCollectedWithoutAckingOpenedInMemoryAndShownWithItsName() async throws {
        let f = try WakeFixture(previews: .namesAndText)
        try f.openVault(previews: .namesAndText)
        try f.feed("m1", kind: "message.received", connection: "c1", ref: "msg-1")
        try f.message(connection: "c1", id: "msg-1", text: "see you at 7")
        let out = await f.wake()
        let n = try #require(out.content)
        #expect(n.title.contains("Sam Lee") && n.body?.contains("see you at 7") == true && n.names && n.itemID == "m1")
        #expect(n.category == .messages && n.sound == "vettid_message.caf")
        #expect(f.relay.collects == 1 && f.relay.seeds == [f.seed])
        // The open part stays, and nothing is swept.
        #expect(f.hasOpen && f.center.sweeps == 0)
    }

    @Test func whatWasNotifiedIsNotNotifiedAgainAndTheFallbackShowsWithNothingNew() async throws {
        let f = try WakeFixture()
        try f.openVault()
        try f.feed("m1", kind: "message.received", connection: "c1")
        let first = await f.wake()
        #expect(first.content != nil)
        // The relay hands it out again after its lease: remembered, so the wake's own fallback shows.
        let again = await f.wake()
        #expect(again.done && again.content == nil)
        // A new item is shown, the old one still not.
        try f.feed("m2", kind: "connection.request", connection: "c1")
        let third = await f.wake()
        #expect(third.content?.itemID == "m2")
    }

    @Test func theLedgerHoldsHMACsOnlyAndNotTheIDs() async throws {
        let f = try WakeFixture()
        try f.openVault()
        try f.feed("item-with-a-long-id", kind: "message.received", connection: "c1")
        await f.wake()
        let bytes = try Data(contentsOf: f.directory.appendingPathComponent(PushSnapshotStore.handledName))
        #expect(bytes.first == 0x01 && bytes.range(of: Data("item-with-a-long-id".utf8)) == nil)
    }

    @Test func severalNewItemsAreOneSummary() async throws {
        let f = try WakeFixture()
        try f.openVault()
        for i in 1 ... 3 { try f.feed("m\(i)", kind: "message.received", connection: "c1", ref: "r\(i)") }
        let out = await f.wake()
        #expect(out.content?.title.hasPrefix("3 new messages from ") == true && out.content?.title.contains("Sam Lee") == true)
        #expect(f.center.added.isEmpty)
    }

    @Test func aMessageFromAnotherSenderOrAnUnopenableOneIsDropped() async throws {
        let f = try WakeFixture()
        try f.openVault()
        try f.feed("m1", kind: "message.received", connection: "c1")
        let good = try #require(f.relay.messages.first)
        // From a key that is not the vault's relay key.
        f.relay.messages = [
            RelayMessage(msgID: "x", depositedAt: good.depositedAt, sender: RelayAuth.encodeKey(Array(repeating: 1, count: 32)), jti: nil, payload: good.payload),
            RelayMessage(msgID: "y", depositedAt: good.depositedAt, sender: good.sender, jti: nil, payload: Array(good.payload.dropLast(3))),
            RelayMessage(msgID: "z", depositedAt: good.depositedAt, sender: good.sender, jti: nil, payload: [1, 2, 3]),
        ]
        let out = await f.wake()
        #expect(out.done && out.content == nil)
    }

    @Test func aTextOfAnOutgoingMessageIsNotUsed() async throws {
        let f = try WakeFixture(previews: .namesAndText)
        try f.openVault(previews: .namesAndText)
        try f.feed("m1", kind: "message.received", connection: "c1", ref: "msg-1")
        try f.message(connection: "c1", id: "msg-1", text: "mine", direction: "out")
        let out = await f.wake()
        #expect(out.content?.body != "mine")
    }

    // MARK: No open part, the cover

    @Test func withNoOpenPartNoNameShowsThePartIsErasedAndNamedNotificationsAreRemoved() async throws {
        let f = try WakeFixture()
        let g0 = f.generation
        try f.feed("m1", kind: "message.received", connection: "c1")
        try f.feed("a1", kind: "credential.alarm", connection: nil)
        let out = await f.wake()
        // Only the alarm, named by nobody; the message is left to the app.
        #expect(out.content?.category == .security && out.content?.names == false)
        #expect(f.center.sweeps == 0) // nothing was showing to remove
        #expect(f.generation == g0) // no part existed: nothing to raise
    }

    @Test func anExpiredOrOtherGenerationPartIsErasedWithTheGenerationRaisedFirstAndTheNamedAreRemoved() async throws {
        let f = try WakeFixture()
        try f.openVault(expires: 600)
        let g0 = try #require(f.generation)
        let center = FakeCenter(delivered: ["old-1", "old-2"])
        let store = f.store
        center.setOnRemove { #expect((try? store.capture())?.generation == g0 + 1) }
        f.clock.set(wall: f.clock.now().addingTimeInterval(1200))
        let out = Handed()
        await WakeProcessor(store: f.store, wrapper: f.wrapper, relay: f.relay, center: center, clock: f.clock).run(out)
        #expect(!f.hasOpen && f.generation == g0 + 1)
        #expect(center.removed == [["old-1", "old-2"]])
        #expect(out.done && out.content == nil)
    }

    @Test func anOpenPartOfAnotherGenerationIsNeverUsedAndIsErased() async throws {
        let f = try WakeFixture()
        try f.openVault()
        let open = f.directory.appendingPathComponent(PushSnapshotStore.openName)
        let stale = try Data(contentsOf: open)
        try f.store.section { _ = try $0.invalidate() }
        // A copy of the old part comes back (a restored file): its generation is not the current one.
        try stale.write(to: open)
        let g = try #require(f.generation)
        try f.feed("m1", kind: "message.received", connection: "c1")
        let out = await f.wake()
        #expect(out.content == nil && !f.hasOpen)
        #expect(f.generation == g + 1)
    }

    @Test func pastTheCoversTimeThePublicFormShowsAndTheNamedNotificationsGo() async throws {
        let f = try WakeFixture()
        try f.openVault(cover: PushCover(boot: "boot-1", at: 500))
        try f.feed("m1", kind: "message.received", connection: "c1")
        f.clock.set(continuous: 600)
        let center = FakeCenter(delivered: ["shown"])
        let out = Handed()
        await WakeProcessor(store: f.store, wrapper: f.wrapper, relay: f.relay, center: center, clock: f.clock).run(out)
        #expect(out.content?.title == "New activity in VettID" && out.content?.names == false)
        #expect(center.removed == [["shown"]])
        // The part is kept (the cover is not an invalidation).
        #expect(f.hasOpen)
        // Before the cover's time: the name shows.
        let g = try WakeFixture()
        try g.openVault(cover: PushCover(boot: "boot-1", at: 500))
        try g.feed("m1", kind: "message.received", connection: "c1")
        g.clock.set(continuous: 400)
        let early = await g.wake()
        #expect(early.content?.names == true)
    }

    @Test func aCoverFromAnotherBootOrWithNoBootReadingIsPassed() async throws {
        for (boot, coverBoot) in [("boot-2", "boot-1"), ("", "boot-1")] {
            let f = try WakeFixture()
            try f.openVault(cover: PushCover(boot: coverBoot, at: 99_999))
            try f.feed("m1", kind: "message.received", connection: "c1")
            f.clock.set(boot: boot)
            let out = await f.wake()
            #expect(out.content?.names == false && out.content?.title == "New activity in VettID")
        }
    }

    @Test func noCoverMeansTheAppLockIsOff() async throws {
        let f = try WakeFixture()
        try f.openVault(cover: nil)
        try f.feed("m1", kind: "message.received", connection: "c1")
        f.clock.set(boot: "")
        let out = await f.wake()
        #expect(out.content?.names == true)
    }

    // MARK: held and locking

    @Test func aHeldRaisesTheGenerationErasesThePartRemovesNamedNotificationsThenIsRecordedAsHandled() async throws {
        let f = try WakeFixture()
        try f.openVault()
        let g0 = try #require(f.generation)
        try f.held(messages: 3, requests: 1, msgID: "held-1")
        let center = FakeCenter(delivered: ["named"])
        let store = f.store
        // At the removal the generation is already raised and the part gone.
        center.setOnRemove { #expect((try? store.capture())?.generation == g0 + 1) }
        let out = Handed()
        await WakeProcessor(store: f.store, wrapper: f.wrapper, relay: f.relay, center: center, clock: f.clock).run(out)
        #expect(!f.hasOpen && f.generation == g0 + 1)
        #expect(center.removed == [["named"]])
        #expect(out.content?.title == "Daily check due" && out.content?.body == "3 messages and 1 request waiting")
        #expect(out.content?.names == false)
        // Handled once: the same message collected again changes nothing.
        let again = await f.wake()
        #expect(f.generation == g0 + 1 && again.content == nil)
    }

    @Test func aLockingIsHandledWhateverItsUnlockIDButTheNoticeIsOnlyForTheKeysPartsOne() async throws {
        let f = try WakeFixture(unlockID: "unlock-1")
        try f.openVault()
        let g0 = try #require(f.generation)
        try f.locking(unlockID: "another", msgID: "l-1")
        let out = await f.wake()
        // Invalidated (a local invalidation only), but no notice: a locking for another unlock confirms nothing.
        #expect(!f.hasOpen && f.generation == g0 + 1)
        #expect(out.content == nil)

        let g = try WakeFixture(unlockID: "unlock-1")
        try g.openVault()
        try g.locking(unlockID: "unlock-1", msgID: "l-2")
        let notice = await g.wake()
        #expect(notice.content?.title == "Your vault is locked" && notice.content?.category == .security && notice.content?.names == false)
        #expect(!g.hasOpen)
    }

    @Test func theLockNoticeNeedsItsExpToHold() async throws {
        let f = try WakeFixture()
        try f.openVault()
        try f.locking(unlockID: "unlock-1", exp: f.clock.now().addingTimeInterval(-1))
        let out = await f.wake()
        #expect(!f.hasOpen) // still invalidated
        #expect(out.content == nil)
    }

    @Test func theIdleLockSaysSo() async throws {
        let f = try WakeFixture()
        try f.openVault()
        try f.locking(unlockID: "unlock-1", reason: "idle")
        let out = await f.wake()
        #expect(out.content?.title == "Your vault locked itself")
    }

    @Test func aHeldRaisesTheGenerationEvenWithNoOpenPart() async throws {
        let f = try WakeFixture()
        let g0 = try #require(f.generation)
        try f.held(msgID: "held-9")
        let out = await f.wake()
        #expect(f.generation == g0 + 1)
        #expect(out.content?.title == "Daily check due")
    }

    @Test func withNoGenerationFileNothingIsRecordedAsHandledSoTheEventIsTakenAgain() async throws {
        let f = try WakeFixture()
        try f.openVault()
        try FileManager.default.removeItem(at: f.directory.appendingPathComponent(PushSnapshotStore.generationName))
        try f.held(msgID: "held-3")
        await f.wake()
        #expect(!f.hasOpen)
        let ledger = try f.store.section { try $0.ledger(identity: f.capture.identity, now: f.clock.now()) }
        #expect(ledger.counts.handled == 0)
    }

    @Test func severalStateEventsAreOneNoticeEachAndTheHigherPriorityShowsFirst() async throws {
        let f = try WakeFixture()
        try f.openVault()
        try f.held(messages: 1, requests: 0, msgID: "h-1")
        try f.locking(unlockID: "unlock-1", msgID: "l-1")
        let out = await f.wake()
        #expect(out.content?.category == .security)
        #expect(f.center.added.map(\.category) == [.ownerCheck])
        #expect(Set(f.center.added.map(\.identifier)) == ["vettid.owner_check.due"])
    }

    @Test func aHeldTheWakeFindsAfterAnItemShowsTheAlarmButNoName() async throws {
        let f = try WakeFixture()
        try f.openVault()
        try f.feed("m1", kind: "message.received", connection: "c1")
        try f.held(msgID: "h-2")
        let out = await f.wake()
        // The open part is erased before the content is built: no name, whatever the item.
        #expect(out.content?.names == false)
        #expect(f.center.added.allSatisfy { !$0.names })
    }

    // MARK: Fallbacks

    @Test func withNoSnapshotOnlyTheFallbackShowsAndNamedNotificationsAreRemoved() async throws {
        let f = try WakeFixture()
        try FileManager.default.removeItem(at: f.directory)
        let center = FakeCenter(delivered: ["x"])
        let out = Handed()
        await WakeProcessor(store: f.store, wrapper: f.wrapper, relay: f.relay, center: center, clock: f.clock).run(out)
        #expect(out.done && out.content == nil && center.removed == [["x"]] && f.relay.collects == 0)
    }

    @Test func withNoKeysPartOnlyTheFallbackShows() async throws {
        let f = try WakeFixture()
        try FileManager.default.removeItem(at: f.directory.appendingPathComponent(PushSnapshotStore.keysName))
        let out = await f.wake()
        #expect(out.done && out.content == nil && f.relay.collects == 0)
    }

    @Test func anErrorOfTheRelayShowsTheFallbackAndRecordsNothing() async throws {
        let f = try WakeFixture()
        try f.openVault()
        f.relay.failure = URLError(.notConnectedToInternet)
        try f.feed("m1", kind: "message.received", connection: "c1")
        let out = await f.wake()
        #expect(out.done && out.content == nil)
        let ledger = try f.store.section { try $0.ledger(identity: f.capture.identity, now: f.clock.now()) }
        #expect(ledger.counts.notified == 0)
    }

    @Test func aCoordinationNotObtainedInTimeShowsTheFallback() async throws {
        let f = try WakeFixture()
        let blocked = PushSnapshotStore(directory: f.directory, keys: FixedKey(), wrapper: f.wrapper, coordination: NeverCoordination())
        let out = Handed()
        await WakeProcessor(store: blocked, wrapper: f.wrapper, relay: f.relay, center: f.center, clock: f.clock).run(out)
        #expect(out.done && out.content == nil && f.relay.collects == 0)
    }

    @Test func aNotificationHandedOverFirstByATimeoutIsNotHandedOverTwiceOrRecorded() async throws {
        let f = try WakeFixture()
        try f.openVault()
        try f.feed("m1", kind: "message.received", connection: "c1")
        let out = Handed()
        #expect(out.handOver(nil)) // the timeout's fallback won
        await f.processor.run(out)
        #expect(out.content == nil)
        let ledger = try f.store.section { try $0.ledger(identity: f.capture.identity, now: f.clock.now()) }
        #expect(ledger.counts.notified == 0)
        // So the item is still new on the next wake.
        let next = await f.wake()
        #expect(next.content?.itemID == "m1")
    }

    @Test func aWakeFindingNothingShowsTheFallback() async throws {
        let f = try WakeFixture()
        try f.openVault()
        let out = await f.wake()
        #expect(out.done && out.content == nil)
    }

    @Test func nothingIsAckedOrWrittenByACollect() async throws {
        let f = try WakeFixture()
        try f.openVault()
        try f.feed("m1", kind: "message.received", connection: "c1")
        let before = try Data(contentsOf: f.directory.appendingPathComponent(PushSnapshotStore.keysName))
        await f.wake()
        let after = try Data(contentsOf: f.directory.appendingPathComponent(PushSnapshotStore.keysName))
        #expect(before == after)
        // The relay source has no ack: a collect is the only call it takes.
        #expect(f.relay.collects == 1)
    }
}

// swiftlint:enable line_length
