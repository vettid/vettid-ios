import CryptoKit
import Foundation
import Testing
@testable import VettIDPushSnapshot

/// The capture and the erase's retries (IOS-PLAN §6.9, 0.1.98): the generation is taken before the request, a capture that failed
/// creates nothing, a narrower setting that could not be written erases, and an erase that failed is owed until it is done.
@Suite struct KeeperRaceTests {
    let f: Fixture
    /// Another process on the same files (the extension's side raising the generation).
    let other: PushSnapshotStore
    let switchable = SwitchableKey()
    let keeper: PushSnapshotKeeper
    let dropped = Count()

    final class Count: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        var value: Int { lock.withLock { n } }
        func bump() { lock.withLock { n += 1 } }
    }

    final class Box<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: T?
        var value: T? {
            get { lock.withLock { stored } }
            set { lock.withLock { stored = newValue } }
        }
    }

    init() throws {
        f = try Fixture()
        other = PushSnapshotStore(directory: f.directory, keys: TestKey(), wrapper: f.wrapper, coordination: NoCoordination())
        let store = PushSnapshotStore(directory: f.directory, keys: switchable, wrapper: f.wrapper, coordination: NoCoordination())
        keeper = PushSnapshotKeeper(store: store)
        let dropped = dropped
        keeper.onDropped = { dropped.bump() }
    }

    func state(_ open: PushOpenInput? = sampleOpen(), keys: PushKeysInput = sampleKeys) -> PushSnapshotState {
        PushSnapshotState(on: true, keys: keys, open: open)
    }

    func outcome(_ s: PushSnapshotState, learned: Bool) -> ApplyOutcome? {
        let box = Box<ApplyOutcome>()
        keeper.apply(s, learned: learned, outcome: { box.value = $0 })
        keeper.flush()
        return box.value
    }

    func openExists() -> Bool { f.exists(PushSnapshotStore.openName) }

    /// The generation moves (the extension heard a lock) after the capture is taken and before the write: nothing is created.
    @Test func aGenerationRaisedAfterTheCaptureDropsTheWrite() async throws {
        #expect(outcome(state(), learned: false) == .noOpen)
        let began = await keeper.beginLearning()
        try other.eraseOpen()
        #expect(outcome(state(), learned: true) == .dropped)
        #expect(!openExists())
        #expect(dropped.value == 1)
        keeper.endLearning(began)
        // A capture taken after, then the write: made.
        await keeper.beginLearning()
        #expect(outcome(state(), learned: true) == .wroteOpen)
        #expect(openExists())
    }

    /// The capture is made when `beginLearning` returns, not later: a raise that comes after it already drops the write.
    @Test func theCaptureIsTakenBeforeTheCallReturns() async throws {
        #expect(outcome(state(), learned: false) == .noOpen)
        let before = try #require(try other.capture())
        await keeper.beginLearning()
        try other.eraseOpen()
        #expect(try other.capture()?.generation == before.generation + 1)
        #expect(outcome(state(), learned: true) == .dropped)
    }

    /// A capture that failed is not a capture of nothing: the keys part may be written, the open part is never created.
    @Test func aFailedCaptureCreatesNothing() async throws {
        #expect(outcome(state(), learned: false) == .noOpen)
        switchable.fail = true
        await keeper.beginLearning()
        switchable.fail = false
        #expect(outcome(state(), learned: true) == .dropped)
        #expect(!openExists())
        #expect(dropped.value == 1)
    }

    /// Nothing was there at the capture and a keys part appeared since (another process): it is not adopted, nothing is created.
    @Test func aSnapshotThatAppearedSinceTheCaptureIsNotAdopted() async throws {
        await keeper.beginLearning()
        try other.storeKeys(sampleKeys)
        #expect(outcome(state(), learned: true) == .dropped)
        #expect(!openExists())
        // Nothing there at the capture and still nothing: the keys part made anew is adopted.
        let g = try Fixture()
        let fresh = PushSnapshotKeeper(store: g.store)
        await fresh.beginLearning()
        let box = Box<ApplyOutcome>()
        fresh.apply(PushSnapshotState(on: true, keys: sampleKeys, open: sampleOpen()), learned: true, outcome: { box.value = $0 })
        fresh.flush()
        #expect(box.value == .wroteOpen)
    }

    /// A learned write without an open state (no deadline) wrote no open part, and says so.
    @Test func aLearnedWriteWithoutAnOpenStateSaysItWroteNoOpenPart() async throws {
        await keeper.beginLearning()
        #expect(outcome(state(nil), learned: true) == .noOpen)
        #expect(!openExists())
        #expect(outcome(state(), learned: true) == .wroteOpen)
    }

    /// A narrower setting that could not be written erases the open part first (the wider one must not go on showing).
    @Test func aNarrowerSettingThatCouldNotBeWrittenErasesTheOpenPart() async throws {
        await keeper.beginLearning()
        #expect(outcome(state(), learned: true) == .wroteOpen)
        // The key cannot be read: the write fails, the open part is deleted before the removal runs.
        switchable.fail = true
        let seen = Box<Bool>()
        let f = f
        keeper.narrow(state(sampleOpen(previews: .nothing), keys: keysWith(.nothing))) { seen.value = f.exists(PushSnapshotStore.openName) }
        keeper.flush()
        #expect(seen.value == false)
        #expect(!openExists())
        #expect(keeper.owesErase)
        // The erase owed is made again (the generation raised) and the notifications are asked to go.
        let before = try #require(try other.capture())
        let removed = Count()
        keeper.removeNamed = { removed.bump() }
        keeper.retryOwed()
        keeper.flush()
        #expect(keeper.owesErase)
        switchable.fail = false
        keeper.retryOwed()
        keeper.flush()
        #expect(!keeper.owesErase && removed.value == 1)
        #expect(try other.capture()?.generation == before.generation + 1)
    }

    /// The plaintext seed is zeroed once written, and a state that did not change does not rewrite the keys part.
    @Test func theSeedIsZeroedAndAnUnchangedKeysPartIsNotRewritten() async throws {
        let input = sampleKeys
        #expect(outcome(state(keys: input), learned: false) == .noOpen)
        #expect(input.relaySeed.isEmpty)
        let first = try f.bytes(PushSnapshotStore.keysName)
        #expect(outcome(state(), learned: false) == .noOpen)
        #expect(try f.bytes(PushSnapshotStore.keysName) == first, "the same inputs: not rewritten")
        var changed = sampleKeys
        changed.sessions = "b3RoZXI="
        #expect(outcome(state(keys: changed), learned: false) == .noOpen)
        #expect(try f.bytes(PushSnapshotStore.keysName) != first)
    }

    func keysWith(_ p: PushPreviews) -> PushKeysInput {
        var k = sampleKeys
        k.previews = p
        return k
    }
}

@Suite struct EraseDirectoryTests {
    /// An erase never makes the directory it would remove, and the whole directory goes inside one coordination.
    @Test func erasingWhereNothingIsDoesNotCreateTheDirectory() throws {
        let f = try Fixture()
        try f.store.eraseOpen()
        try f.store.eraseAll()
        try f.store.eraseDirectory()
        #expect(!FileManager.default.fileExists(atPath: f.directory.path))
        try f.store.storeKeys(sampleKeys)
        #expect(FileManager.default.fileExists(atPath: f.directory.path))
        try f.store.eraseDirectory()
        #expect(!FileManager.default.fileExists(atPath: f.directory.path))
    }
}

/// An owed erase of everything outlives a successful erase of the open part, and the capture is bounded.
@Suite struct KeeperOwedTests {
    let f: Fixture
    let key = SwitchableKey()
    let keeper: PushSnapshotKeeper

    init() throws {
        f = try Fixture()
        keeper = PushSnapshotKeeper(store: PushSnapshotStore(
            directory: f.directory, keys: key, wrapper: f.wrapper, coordination: NoCoordination()
        ))
    }

    func state() -> PushSnapshotState { PushSnapshotState(on: true, keys: sampleKeys, open: sampleOpen()) }

    /// Off fails (the wrapper's key cannot be deleted), the vault then locks and its `.open` erase succeeds: the keys part still goes.
    private func offFailsThenOpen() async throws {
        await keeper.beginLearning()
        keeper.apply(state(), learned: true)
        keeper.flush()
        f.wrapper.failDelete = true
        keeper.eraseAll()
        keeper.flush()
        #expect(keeper.owesErase)
        f.wrapper.failDelete = false
    }

    @Test func anOwedEraseOfEverythingSurvivesASuccessfulOpenErase() async throws {
        try await offFailsThenOpen()
        // The vault locks: the open part erase succeeds, and carries out the erase owed: nothing is left.
        keeper.closeOpen()
        keeper.flush()
        #expect(!keeper.owesErase)
        #expect(!f.exists(PushSnapshotStore.keysName) && !f.exists(PushSnapshotStore.generationName))
        #expect(f.wrapper.deletes >= 1 && !f.wrapper.hasKey)
    }

    @Test func theSameThroughTheNarrowPath() async throws {
        try await offFailsThenOpen()
        // A narrow whose write cannot be made (the owed erase is still failing): the erase owed stays owed.
        f.wrapper.failDelete = true
        keeper.narrow(PushSnapshotState(on: true, keys: sampleKeys, open: sampleOpen(previews: .nothing))) {}
        keeper.flush()
        #expect(keeper.owesErase)
        f.wrapper.failDelete = false
        keeper.narrow(PushSnapshotState(on: true, keys: sampleKeys, open: sampleOpen(previews: .nothing))) {}
        keeper.flush()
        #expect(!keeper.owesErase)
        // The erase of everything was carried out (the snapshot's key went); the write after it made the keys part anew.
        #expect(f.wrapper.deletes >= 1)
    }

    @Test func anOwedOpenEraseIsNotMadeIntoAnEraseOfEverything() async throws {
        await keeper.beginLearning()
        keeper.apply(state(), learned: true)
        keeper.flush()
        key.fail = true
        keeper.closeOpen()
        keeper.flush()
        #expect(keeper.owesErase)
        key.fail = false
        keeper.retryOwed()
        keeper.flush()
        #expect(!keeper.owesErase)
        #expect(f.exists(PushSnapshotStore.keysName))
    }

    /// A capture that does not finish in time is a failed capture: nothing is created against it, and the late result is dropped.
    @Test func aCaptureThatBlocksIsAFailedCapture() async throws {
        let gate = BlockingCoordination()
        let store = PushSnapshotStore(directory: f.directory, keys: TestKey(), wrapper: f.wrapper, coordination: gate)
        let blocked = PushSnapshotKeeper(store: store)
        gate.blocking = true
        let started = Date()
        await blocked.beginLearning(timeout: 0.2)
        #expect(Date().timeIntervalSince(started) < 3)
        let outcome = KeeperRaceTests.Box<ApplyOutcome>()
        gate.blocking = false
        gate.release()
        blocked.apply(state(), learned: true, outcome: { outcome.value = $0 })
        blocked.flush()
        #expect(outcome.value == .dropped)
        #expect(!f.exists(PushSnapshotStore.openName))
    }
}

/// A coordination whose sections wait until released (a store that blocks).
final class BlockingCoordination: SnapshotCoordination, @unchecked Sendable {
    private let lock = NSLock()
    private var on = false
    private let gate = DispatchSemaphore(value: 0)
    private let inner = NoCoordination()

    var blocking: Bool {
        get { lock.withLock { on } }
        set { lock.withLock { on = newValue } }
    }

    func release() { gate.signal() }

    func run<T>(creating: Bool, _ body: () throws -> T) throws -> T {
        if blocking { _ = gate.wait(timeout: .now() + 5) }
        return try inner.run(creating: creating, body)
    }
}

/// What a failed erase tells its caller, a narrower setting while notifications are off, overlapping captures and the directory's sync.
@Suite(.serialized) struct KeeperErasePathTests {
    let f: Fixture
    let key = SwitchableKey()
    let keeper: PushSnapshotKeeper
    let other: PushSnapshotStore

    init() throws {
        f = try Fixture()
        keeper = PushSnapshotKeeper(store: PushSnapshotStore(
            directory: f.directory, keys: key, wrapper: f.wrapper, coordination: NoCoordination()
        ))
        other = PushSnapshotStore(directory: f.directory, keys: TestKey(), wrapper: f.wrapper, coordination: NoCoordination())
    }

    func state(_ open: PushOpenInput? = sampleOpen(), on: Bool = true) -> PushSnapshotState {
        PushSnapshotState(on: on, keys: sampleKeys, open: open)
    }

    func openExists() -> Bool { f.exists(PushSnapshotStore.openName) }

    func narrowKeys(_ p: PushPreviews) -> PushKeysInput {
        var k = sampleKeys
        k.previews = p
        return k
    }

    func writeOpen() async {
        let began = await keeper.beginLearning()
        keeper.apply(state(), learned: true)
        keeper.flush()
        keeper.endLearning(began)
    }

    /// Notifications off: a narrower setting makes no write, and the wider open part must not stay.
    @Test func aNarrowerSettingWhileOffErasesTheOpenPart() async throws {
        await writeOpen()
        #expect(openExists())
        let done = KeeperRaceTests.Count()
        keeper.narrow(PushSnapshotState(on: false, keys: nil, open: nil)) { done.bump() }
        keeper.flush()
        #expect(done.value == 1)
        #expect(!openExists())
    }

    func readOpen() throws -> PushOpenPart? {
        if case .part(let p) = try f.store.readOpen(now: Date(), erasing: false) { return p }
        return nil
    }

    /// A narrow that was written leaves the open part there, narrowed: its flags say so.
    @Test func aNarrowerSettingThatWasWrittenKeepsTheOpenPartNarrowed() async throws {
        await writeOpen()
        #expect(try readOpen()?.previewNames == true)
        keeper.narrow(PushSnapshotState(on: true, keys: narrowKeys(.nothing), open: sampleOpen(previews: .nothing))) {}
        keeper.flush()
        let part = try #require(try readOpen())
        #expect(!part.previewNames && !part.previewText && part.names == nil)
    }

    /// A narrow whose write is dropped (the capture failed) erases the wider part.
    @Test func aNarrowerSettingWithAFailedCaptureErasesTheOpenPart() async throws {
        await writeOpen()
        key.fail = true
        await keeper.beginLearning()
        key.fail = false
        keeper.narrow(PushSnapshotState(on: true, keys: narrowKeys(.nothing), open: sampleOpen(previews: .nothing))) {}
        keeper.flush()
        #expect(try readOpen() == nil)
    }

    /// A narrow with no open state (nothing open to write) erases the part.
    @Test func aNarrowerSettingWithNoOpenStateErasesTheOpenPart() async throws {
        await writeOpen()
        keeper.narrow(PushSnapshotState(on: true, keys: narrowKeys(.nothing), open: nil)) {}
        keeper.flush()
        #expect(try readOpen() == nil)
    }

    /// A narrow for another opening (another unlock id) finds no part of its own to replace, and the part there goes.
    @Test func aNarrowerSettingOfAnotherOpeningErasesTheOpenPart() async throws {
        await writeOpen()
        await keeper.beginLearning()
        keeper.narrow(PushSnapshotState(on: true, keys: narrowKeys(.nothing), open: sampleOpen(unlock: "unlock-2", previews: .nothing))) {}
        keeper.flush()
        #expect(try readOpen() == nil)
    }

    @Test func anEraseSaysWhetherItWasMade() async throws {
        await writeOpen()
        key.fail = true
        #expect(!keeper.closeOpenAndWait())
        #expect(keeper.owesErase)
        key.fail = false
        // The redelivered message: the erase owed is made, and it says so.
        #expect(keeper.closeOpenAndWait())
        #expect(!keeper.owesErase)
        #expect(!openExists())
    }

    @Test func anEraseOfEverythingSaysWhetherItWasMade() async throws {
        await writeOpen()
        f.wrapper.failDelete = true
        #expect(!keeper.eraseAllAndWait())
        f.wrapper.failDelete = false
        #expect(keeper.eraseAllAndWait())
    }

    /// Two captures overlap: the older one stands, so the answer of the first request is not written against the newer capture.
    @Test func theOldestOutstandingCaptureStands() async throws {
        keeper.apply(state(), learned: false)
        keeper.flush()
        await keeper.beginLearning()
        try other.eraseOpen()
        await keeper.beginLearning()
        let box = KeeperRaceTests.Box<ApplyOutcome>()
        keeper.apply(state(), learned: true, outcome: { box.value = $0 })
        keeper.flush()
        #expect(box.value == .dropped)
        #expect(!openExists())
    }

    /// Reads that each end before the next begins never overlap: after a write, a later read, a drop and its re-read end in a
    /// written part.
    @Test func readsThatEndEachTimeEndInAWrittenPart() async throws {
        keeper.apply(state(), learned: false)
        keeper.flush()
        for _ in 0 ..< 2 {
            let began = await keeper.beginLearning()
            keeper.apply(state(), learned: true)
            keeper.flush()
            keeper.endLearning(began)
        }
        #expect(openExists())
        // A drop (the generation moved after the capture), then the re-read.
        let began = await keeper.beginLearning()
        try other.eraseOpen()
        let dropped = KeeperRaceTests.Box<ApplyOutcome>()
        keeper.apply(state(), learned: true, outcome: { dropped.value = $0 })
        keeper.flush()
        keeper.endLearning(began)
        #expect(dropped.value == .dropped)
        let beganAgain = await keeper.beginLearning()
        let wrote = KeeperRaceTests.Box<ApplyOutcome>()
        keeper.apply(state(), learned: true, outcome: { wrote.value = $0 })
        keeper.flush()
        keeper.endLearning(beganAgain)
        #expect(wrote.value == .wroteOpen)
        #expect(openExists())
    }

    /// Sets up an open part, a begin B after an erase, and the stale end(s); then the generation moves and C begins: C must overlap
    /// B (so B's capture stands and the write is dropped) unless an end wrongly counted.
    private func learnedOutcome() -> ApplyOutcome? {
        let box = KeeperRaceTests.Box<ApplyOutcome>()
        keeper.apply(state(), learned: true, outcome: { box.value = $0 })
        keeper.flush()
        return box.value
    }

    private func writeAfterAnotherBeginWithin(_ staleEnds: () -> Void) async throws -> ApplyOutcome? {
        keeper.apply(state(), learned: false)
        keeper.flush()
        let a = await keeper.beginLearning()
        keeper.closeOpen()
        keeper.flush()
        _ = await keeper.beginLearning()
        keeper.endLearning(a)
        staleEnds()
        try other.eraseOpen()
        await keeper.beginLearning()
        return learnedOutcome()
    }

    /// Begin A, an erase, begin B, the end of A, begin C: A's end does not count against B, so C does not replace B's capture
    /// while B is in flight.
    @Test func theEndOfARequestBegunBeforeAnEraseDoesNotEndTheNewerCapture() async throws {
        #expect(try await writeAfterAnotherBeginWithin {} == .dropped)
        #expect(!openExists())
    }

    /// An end that comes from before the app was ready took no capture: it counts for nothing.
    @Test func anEndFromBeforeReadyDoesNotCount() async throws {
        #expect(try await writeAfterAnotherBeginWithin { keeper.endLearning(.none) } == .dropped)
        #expect(!openExists())
    }

    /// Old completions arriving one after another while a new request is in flight do not end it.
    @Test func oldCompletionsDuringANewRequestDoNotEndIt() async throws {
        keeper.apply(state(), learned: false)
        keeper.flush()
        let old1 = await keeper.beginLearning()
        let old2 = await keeper.beginLearning()
        keeper.closeOpen()
        keeper.flush()
        _ = await keeper.beginLearning()
        keeper.endLearning(old1)
        keeper.endLearning(old2)
        try other.eraseOpen()
        await keeper.beginLearning()
        #expect(learnedOutcome() == .dropped)
    }

    /// A begin that is never ended (a path that forgot) keeps every later capture overlapping: the test pins what the pairing is for.
    @Test func aBeginWithoutItsEndKeepsTheOldCapture() async throws {
        keeper.apply(state(), learned: false)
        keeper.flush()
        await keeper.beginLearning()
        keeper.apply(state(), learned: true)
        keeper.flush()
        try other.eraseOpen()
        await keeper.beginLearning()
        let box = KeeperRaceTests.Box<ApplyOutcome>()
        keeper.apply(state(), learned: true, outcome: { box.value = $0 })
        keeper.flush()
        #expect(box.value == .dropped)
    }

    /// The generation file is there and the key is gone: nothing can read the part, so the erase deletes it and counts as made.
    @Test func aMissingKeyInAnEraseIsNothingToRaise() async throws {
        await writeOpen()
        key.missing = true
        #expect(keeper.closeOpenAndWait())
        #expect(!keeper.owesErase)
        #expect(!openExists())
        // A key that is only unavailable (keychain locked or busy) is a failure.
        await writeOpenAfterRestore()
        key.fail = true
        #expect(!keeper.closeOpenAndWait())
        #expect(keeper.owesErase)
    }

    private func writeOpenAfterRestore() async {
        key.missing = false
        key.fail = false
        await writeOpen()
    }

    /// The directory cannot be synced when the generation is raised: the erase fails, and is made when it can.
    @Test func aDirectoryThatCannotBeSyncedFailsTheRaise() async throws {
        await writeOpen()
        let mine = f.directory.path
        SnapshotFiles.syncOverride.set(false, for: mine)
        defer { SnapshotFiles.syncOverride.set(nil, for: mine) }
        #expect(throws: (any Error).self) { try f.store.eraseOpen() }
        #expect(!keeper.closeOpenAndWait())
        #expect(keeper.owesErase)
        SnapshotFiles.syncOverride.set(nil, for: mine)
        #expect(keeper.closeOpenAndWait())
        #expect(!keeper.owesErase)
    }

    /// The open part is already gone, but its removal may not be on the drive: the directory is synced all the same.
    @Test func aRemovalOfWhatIsGoneStillSyncsTheDirectory() async throws {
        try SnapshotFiles.prepare(f.directory)
        let mine = f.directory.path
        SnapshotFiles.syncOverride.set(false, for: mine)
        defer { SnapshotFiles.syncOverride.set(nil, for: mine) }
        #expect(throws: (any Error).self) { try SnapshotFiles.remove(f.url(PushSnapshotStore.openName), durable: true) }
        // Not durable: best effort, as before.
        try SnapshotFiles.remove(f.url(PushSnapshotStore.openName))
    }
}

/// An erase reads the generation with a key provider that never makes a key.
@Suite struct ErasingKeyTests {
    struct Counting: SnapshotKeyProvider {
        let made: KeeperRaceTests.Count
        func key() throws -> SymmetricKey {
            made.bump()
            return SymmetricKey(data: Array(repeating: 7, count: 32))
        }
    }

    @Test func anEraseAsksTheErasingProviderNotTheCreatingOne() async throws {
        let f = try Fixture()
        let creating = KeeperRaceTests.Count()
        let erasing = KeeperRaceTests.Count()
        let store = PushSnapshotStore(
            directory: f.directory, keys: Counting(made: creating), erasingKeys: Counting(made: erasing), wrapper: f.wrapper,
            coordination: NoCoordination()
        )
        _ = try store.storeKeysReporting(sampleKeys)
        let before = creating.value
        try store.eraseOpen()
        // The generation is read and sealed again with the erasing provider's key; the creating one is not asked.
        #expect(creating.value == before)
        #expect(erasing.value == 2)
    }
}
