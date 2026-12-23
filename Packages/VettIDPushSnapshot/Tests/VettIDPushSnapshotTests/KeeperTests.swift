import CryptoKit
import Foundation
import Testing
@testable import VettIDPushSnapshot

/// A recording of what the keeper does around the snapshot's files.
final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var events: [String] = []
    func note(_ s: String) { lock.withLock { events.append(s) } }
}

@Suite struct KeeperTests {
    let f: Fixture
    let keeper: PushSnapshotKeeper
    let recorder = Recorder()

    init() throws {
        f = try Fixture()
        keeper = PushSnapshotKeeper(store: f.store)
    }

    func state(open: PushOpenInput? = sampleOpen(), keys: PushKeysInput = sampleKeys, on: Bool = true) -> PushSnapshotState {
        PushSnapshotState(on: on, keys: keys, open: open)
    }

    func readOpen() throws -> PushOpenPart? {
        if case .part(let p) = try f.store.readOpen(now: Date(), erasing: false) { return p }
        return nil
    }

    @Test func aLearnedOpeningWritesBothPartsAndAChangeReplacesOnlyThat() async throws {
        await keeper.beginLearning()
        keeper.apply(state(), learned: true)
        keeper.flush()
        #expect(try readOpen()?.unlockID == "unlock-1")
        var changed = sampleOpen()
        changed.names.devices.append(PushDeviceName(id: "d2", name: "Mac"))
        keeper.apply(state(open: changed), learned: false)
        keeper.flush()
        #expect(try readOpen()?.names?.devices.count == 2)
        // A change for another unlock_id does not replace.
        keeper.apply(state(open: sampleOpen(unlock: "other")), learned: false)
        keeper.flush()
        #expect(try readOpen()?.unlockID == "unlock-1")
    }

    @Test func nothingIsWrittenWhileApplePushIsOffOrBeforeAnyCapture() async throws {
        await keeper.beginLearning()
        keeper.apply(state(on: false), learned: true)
        keeper.flush()
        #expect(try f.store.readKeys() == .missing)
        // A change before the app captured since its start writes the keys part but no open part.
        let fresh = PushSnapshotKeeper(store: f.store)
        fresh.apply(state(), learned: false)
        fresh.flush()
        #expect(try f.store.readKeys() != .missing)
        #expect(try readOpen() == nil)
        // Not even a learned state, without a capture.
        fresh.apply(state(), learned: true)
        fresh.flush()
        #expect(try readOpen() == nil)
    }

    @Test func aCloseErasesFirstAndThenRemovesTheNamedNotifications() async throws {
        await keeper.beginLearning()
        keeper.apply(state(), learned: true)
        keeper.flush()
        let f = f
        let recorder = recorder
        keeper.removeNamed = {
            // At the moment the removal runs the open part is gone and the generation is raised.
            recorder.note(f.exists(PushSnapshotStore.openName) ? "removed-while-present" : "removed-after-erase")
        }
        keeper.closeOpen()
        keeper.flush()
        #expect(recorder.events == ["removed-after-erase"])
        #expect(try f.store.capture()?.generation == 2)
    }

    @Test func everyEraseKindRemovesAfterErasingAndAWriteCapturedBeforeItIsDropped() async throws {
        await keeper.beginLearning()
        keeper.apply(state(), learned: true)
        keeper.flush()
        let dropped = Recorder()
        keeper.onDropped = { dropped.note("dropped") }
        keeper.closeOpen()
        // A change after the lock, on the capture from before it: nothing is written.
        keeper.apply(state(), learned: false)
        keeper.flush()
        #expect(try readOpen() == nil)
        // Learning again takes a new capture and writes.
        await keeper.beginLearning()
        keeper.apply(state(), learned: true)
        keeper.flush()
        #expect(try readOpen() != nil)
        // The extension (or another erase) moved the generation after this capture: the write is dropped and reported.
        try f.store.eraseOpen()
        keeper.apply(state(), learned: true)
        keeper.flush()
        #expect(try readOpen() == nil)
        #expect(dropped.events == ["dropped"])
    }

    @Test func eraseAllRemovesEverythingThenTheNotifications() async throws {
        await keeper.beginLearning()
        keeper.apply(state(), learned: true)
        keeper.flush()
        let f = f
        let recorder = recorder
        keeper.removeNamed = { recorder.note(f.exists(PushSnapshotStore.keysName) ? "keys-present" : "keys-gone") }
        keeper.eraseAll()
        keeper.flush()
        #expect(recorder.events == ["keys-gone"])
        #expect(try f.store.readKeys() == .missing && !f.wrapper.hasKey)
        // The keys part is made anew by the next write: a new identity.
        await keeper.beginLearning()
        keeper.apply(state(), learned: true)
        keeper.flush()
        #expect(try readOpen()?.generation == 1)
    }

    @Test func aLaunchErasesTheOpenPartAndKeepsTheKeysPart() async throws {
        await keeper.beginLearning()
        keeper.apply(state(), learned: true)
        keeper.flush()
        let recorder = recorder
        keeper.removeNamed = { recorder.note("removed") }
        keeper.launch()
        keeper.flush()
        #expect(try readOpen() == nil)
        #expect(try f.store.readKeys() != .missing)
        #expect(recorder.events == ["removed"])
    }

    @Test func aNarrowerSettingIsWrittenBeforeItTakesEffect() async throws {
        await keeper.beginLearning()
        keeper.apply(state(open: sampleOpen(previews: .namesAndText), keys: keysWith(.namesAndText)), learned: true)
        keeper.flush()
        let f = f
        let recorder = recorder
        // Narrowing to Names: the files say so by the time the removal of what shows more runs.
        keeper.narrow(state(open: sampleOpen(previews: .names), keys: keysWith(.names))) {
            guard case .part(let keys) = try? f.store.readKeys(),
                  case .part(let open) = try? f.store.readOpen(now: Date(), erasing: false) else { return }
            recorder.note("then keys=\(keys.previews.rawValue) names=\(open.previewNames) text=\(open.previewText)")
        }
        keeper.flush()
        #expect(recorder.events == ["then keys=names names=true text=false"])
        // To Nothing: no names left in the open part.
        keeper.narrow(state(open: sampleOpen(previews: .nothing), keys: keysWith(.nothing))) {
            guard case .part(let open) = try? f.store.readOpen(now: Date(), erasing: false) else { return }
            recorder.note("nothing names=\(open.names == nil)")
        }
        keeper.flush()
        #expect(recorder.events.last == "nothing names=true")
    }

    @Test func aFailedRaiseDeletesThePartAndIsMadeAgainBeforeAnythingIsWritten() async throws {
        await keeper.beginLearning()
        keeper.apply(state(), learned: true)
        keeper.flush()
        let before = try #require(try f.store.capture())
        // The key cannot be read now: the generation cannot be raised.
        let switchable = SwitchableKey()
        let broken = PushSnapshotStore(directory: f.directory, keys: switchable, wrapper: f.wrapper, coordination: NoCoordination())
        let failing = PushSnapshotKeeper(store: broken)
        let removed = Recorder()
        failing.removeNamed = { removed.note("removed") }
        switchable.fail = true
        failing.closeOpen()
        failing.flush()
        // The part is gone and the notifications are removed all the same.
        #expect(removed.events == ["removed"])
        #expect(!f.exists(PushSnapshotStore.openName))
        switchable.fail = false
        #expect(try f.store.capture() == before)
        // The next write first makes the erase again: the generation is raised.
        await failing.beginLearning()
        failing.apply(state(), learned: true)
        failing.flush()
        #expect(try f.store.capture()?.generation == before.generation + 1)
    }

    @Test func theCoverStartsAtTheBackgroundPlusTheTimeoutOrInFrontAtLeastTwoMinutes() {
        let backgrounded = PushCoverRule.cover(.clear, timeout: 300, backgroundedAt: 1000, now: 5000, boot: "b")
        #expect(backgrounded == PushCover(boot: "b", at: 1300))
        #expect(PushCoverRule.cover(.clear, timeout: 0, backgroundedAt: 1000, now: 5000, boot: "b") == PushCover(boot: "b", at: 1000))
        #expect(PushCoverRule.cover(.clear, timeout: 60, backgroundedAt: nil, now: 5000, boot: "b") == PushCover(boot: "b", at: 5120))
        #expect(PushCoverRule.cover(.clear, timeout: 900, backgroundedAt: nil, now: 5000, boot: "b") == PushCover(boot: "b", at: 5900))
        // No app lock: no cover.
        #expect(PushCoverRule.cover(.off, timeout: 300, backgroundedAt: nil, now: 5000, boot: "b") == nil)
        #expect(!PushClock.boot().isEmpty)
        #expect(PushClock.now() > 0)
    }

    /// While the app lock covers the app, or has not judged the return from the background, the cover is not in the future.
    @Test func theCoverHasPassedWhileTheAppLockCoversOrHasNotJudgedTheReturn() {
        for position in [PushLockPosition.covering, .returnNotJudged] {
            // A return from the background must not leave the in-front cover (now + timeout) in the future.
            let now = PushCover(boot: "b", at: 5000)
            #expect(PushCoverRule.cover(position, timeout: 300, backgroundedAt: nil, now: 5000, boot: "b") == now)
            #expect(PushCoverRule.cover(position, timeout: 300, backgroundedAt: 100, now: 5000, boot: "b") == now)
        }
    }

    /// With the app lock on and a boot session that cannot be read, the cover is a passed one, never none (none fails open).
    @Test func anUnreadableBootGivesAPassedCoverNotNone() {
        for position in [PushLockPosition.covering, .returnNotJudged, .clear] {
            #expect(PushCoverRule.cover(position, timeout: 300, backgroundedAt: nil, now: 5000, boot: "") == PushCoverRule.passed)
        }
        #expect(PushCoverRule.cover(.off, timeout: 300, backgroundedAt: nil, now: 5000, boot: "") == nil)
    }

    func keysWith(_ p: PushPreviews) -> PushKeysInput {
        var k = sampleKeys
        k.previews = p
        return k
    }
}

final class SwitchableKey: SnapshotKeyProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var failing = false
    var fail: Bool {
        get { lock.withLock { failing } }
        set { lock.withLock { failing = newValue } }
    }

    private var gone = false
    /// The key does not exist (an erase that never makes one finds none).
    var missing: Bool {
        get { lock.withLock { gone } }
        set { lock.withLock { gone = newValue } }
    }

    func key() throws -> SymmetricKey {
        if missing { throw PushSnapshotError.keyMissing }
        if fail { throw PushSnapshotError.unavailable }
        return SymmetricKey(data: Array(repeating: 7, count: 32))
    }
}

@Suite struct KeeperWaitTests {
    @Test func theWaitingErasesReturnOnlyWhenTheErasureIsDone() async throws {
        let f = try Fixture()
        let keeper = PushSnapshotKeeper(store: f.store)
        let removed = Recorder()
        keeper.removeNamed = { removed.note("removed") }
        #expect(!keeper.hasCapture)
        await keeper.beginLearning()
        #expect(keeper.hasCapture)
        keeper.apply(PushSnapshotState(on: true, keys: sampleKeys, open: sampleOpen()), learned: true)
        keeper.closeOpenAndWait()
        // Done on return: the part is gone, the notifications were asked to go, and the capture is spent.
        #expect(try f.store.readOpen(now: Date(), erasing: false) == .none)
        #expect(removed.events == ["removed"])
        #expect(!keeper.hasCapture)
        keeper.eraseAllAndWait()
        #expect(try f.store.readKeys() == .missing)
        #expect(removed.events.count == 2)
    }
}
