import Foundation
import Testing
@testable import VettIDPushSnapshot

/// The snapshot's formats and the generation rules (IOS-PLAN §6.9, 0.1.98).
@Suite struct StoreTests {
    @Test func theKeysPartRoundTripsWithExactlyTheListedFields() throws {
        let f = try Fixture()
        let capture = try f.store.storeKeys(sampleKeys)
        guard case .part(let part) = try f.store.readKeys() else { Issue.record("no keys part"); return }
        #expect(part.identity == capture.identity)
        #expect(part.sessions == sampleKeys.sessions && part.relayURL == sampleKeys.relayURL)
        #expect(part.vaultRelayKey == sampleKeys.vaultRelayKey && part.previews == .names && part.unlockID == "unlock-1")
        #expect(Data(base64Encoded: part.hmacKey)?.count == 32)
        // The seed is only there wrapped, and opens under the wrapper's key.
        let wrapped = try #require(Data(base64Encoded: part.wrappedRelaySeed))
        #expect(Array(wrapped) != sampleKeys.relaySeed)
        #expect(try f.wrapper.unwrap(Array(wrapped)) == sampleKeys.relaySeed)
        // The files are `0x01 ‖ iv ‖ AES-GCM`: the plaintext shows nowhere in them.
        let raw = try f.bytes(PushSnapshotStore.keysName)
        #expect(raw.first == 0x01 && raw.range(of: Data("relay.example".utf8)) == nil)
        #expect(capture.generation == 1)
    }

    @Test func theOpenPartRoundTripsAndKeepsNamesOnlyWhenNamesAreAllowed() throws {
        let f = try Fixture()
        let capture = try f.store.storeKeys(sampleKeys)
        #expect(try f.store.writeOpen(sampleOpen(), capture: capture, mode: .create) == .written)
        guard case .part(let part) = try f.store.readOpen(now: Date(), erasing: false) else { Issue.record("no open part"); return }
        #expect(part.unlockID == "unlock-1" && part.previewNames && !part.previewText)
        #expect(part.generation == capture.generation && part.identity == capture.identity)
        #expect(part.names?.connections.first?.display == "Sam Lee" && part.names?.devices.first?.name == "iPad")
        #expect(part.cover == PushCover(boot: "boot-1", at: 1000))
        // Names and text: both flags. Nothing: no names in the file at all.
        #expect(try f.store.writeOpen(sampleOpen(previews: .namesAndText), capture: capture, mode: .replace) == .written)
        guard case .part(let both) = try f.store.readOpen(now: Date(), erasing: false) else { return }
        #expect(both.previewNames && both.previewText)
        #expect(try f.store.writeOpen(sampleOpen(previews: .nothing), capture: capture, mode: .replace) == .written)
        guard case .part(let none) = try f.store.readOpen(now: Date(), erasing: false) else { return }
        #expect(!none.previewNames && !none.previewText && none.names == nil)
    }

    @Test func aWrongKeyOrAnotherPurposeOrDamageIsRefused() throws {
        let f = try Fixture()
        let capture = try f.store.storeKeys(sampleKeys)
        _ = try f.store.writeOpen(sampleOpen(), capture: capture, mode: .create)
        let other = PushSnapshotStore(
            directory: f.directory, keys: TestKey(bytes: Array(repeating: 8, count: 32)), wrapper: f.wrapper, coordination: NoCoordination()
        )
        #expect(try other.readKeys() == .unreadable)
        #expect(try other.capture() == nil)
        // The open part's bytes under the keys part's name: another purpose.
        try f.bytes(PushSnapshotStore.openName).write(to: f.url(PushSnapshotStore.keysName))
        #expect(try f.store.readKeys() == .unreadable)
        // Truncated and garbage files.
        try Data([0x01, 1, 2, 3]).write(to: f.url(PushSnapshotStore.openName))
        #expect(try f.store.readOpen(now: Date(), erasing: false) == .none)
        try Data("garbage".utf8).write(to: f.url(PushSnapshotStore.openName))
        #expect(try f.store.readOpen(now: Date(), erasing: false) == .none)
        try Data().write(to: f.url(PushSnapshotStore.openName))
        #expect(try f.store.readOpen(now: Date(), erasing: false) == .none)
        // One flipped byte of a good file.
        try f.store.storeKeys(sampleKeys)
        var raw = try f.bytes(PushSnapshotStore.keysName)
        raw[raw.count - 1] ^= 1
        try raw.write(to: f.url(PushSnapshotStore.keysName))
        #expect(try f.store.readKeys() == .unreadable)
    }

    @Test func anUnusablePartIsErasedByWhoeverReadsIt() throws {
        let f = try Fixture()
        let capture = try f.store.storeKeys(sampleKeys)
        _ = try f.store.writeOpen(sampleOpen(expires: Date().addingTimeInterval(-1)), capture: capture, mode: .create)
        // Expired: not used, and not erased by a read that does not erase.
        #expect(try f.store.readOpen(now: Date(), erasing: false) == .none)
        #expect(f.exists(PushSnapshotStore.openName))
        #expect(try f.store.readOpen(now: Date(), erasing: true) == .none)
        #expect(!f.exists(PushSnapshotStore.openName))
        // Garbage is erased too.
        try Data("garbage".utf8).write(to: f.url(PushSnapshotStore.openName))
        #expect(try f.store.readOpen(now: Date(), erasing: true) == .none)
        #expect(!f.exists(PushSnapshotStore.openName))
    }

    @Test func aStaleWriteIsRefusedAndAnEraseRaisesTheGenerationFirst() throws {
        let f = try Fixture()
        let capture = try f.store.storeKeys(sampleKeys)
        _ = try f.store.writeOpen(sampleOpen(), capture: capture, mode: .create)
        let written = try f.bytes(PushSnapshotStore.openName)
        try f.store.eraseOpen()
        #expect(!f.exists(PushSnapshotStore.openName))
        let after = try #require(try f.store.capture())
        #expect(after.generation == capture.generation + 1 && after.identity == capture.identity)
        // The write captured before the erase is refused.
        #expect(try f.store.writeOpen(sampleOpen(), capture: capture, mode: .create) == .moved)
        #expect(!f.exists(PushSnapshotStore.openName))
        // A crash between the raise and the delete leaves the old part on disk: it is never used, and the next reader erases it.
        try written.write(to: f.url(PushSnapshotStore.openName))
        #expect(try f.store.readOpen(now: Date(), erasing: false) == .none)
        #expect(try f.store.readOpen(now: Date(), erasing: true) == .none)
        #expect(!f.exists(PushSnapshotStore.openName))
        // The erase by the reader raised it again; the capture taken now writes.
        let again = try #require(try f.store.capture())
        #expect(again.generation == after.generation + 1)
        #expect(try f.store.writeOpen(sampleOpen(), capture: again, mode: .create) == .written)
    }

    @Test func aMissingGenerationFileMakesEveryOpenPartUnusable() throws {
        let f = try Fixture()
        let capture = try f.store.storeKeys(sampleKeys)
        _ = try f.store.writeOpen(sampleOpen(), capture: capture, mode: .create)
        try FileManager.default.removeItem(at: f.url(PushSnapshotStore.generationName))
        #expect(try f.store.capture() == nil)
        #expect(try f.store.readOpen(now: Date(), erasing: false) == .none)
        #expect(try f.store.writeOpen(sampleOpen(), capture: capture, mode: .create) == .moved)
        // The extension never creates it: with nothing to raise, an erase only deletes the part.
        try f.store.eraseOpen()
        #expect(!f.exists(PushSnapshotStore.openName) && !f.exists(PushSnapshotStore.generationName))
        // The app creates the keys part anew: a new identity.
        let anew = try f.store.storeKeys(sampleKeys)
        #expect(anew.identity != capture.identity && anew.generation == 1)
    }

    @Test func onlyTheOpeningCreatesAndAChangeReplacesTheSameUnlockOnly() throws {
        let f = try Fixture()
        let capture = try f.store.storeKeys(sampleKeys)
        // No part yet: a change does not create one.
        #expect(try f.store.writeOpen(sampleOpen(), capture: capture, mode: .replace) == .notPresent)
        #expect(!f.exists(PushSnapshotStore.openName))
        #expect(try f.store.writeOpen(sampleOpen(), capture: capture, mode: .create) == .written)
        #expect(try f.store.writeOpen(sampleOpen(), capture: capture, mode: .replace) == .written)
        // Another unlock_id is not replaced; a new opening replaces it.
        #expect(try f.store.writeOpen(sampleOpen(unlock: "unlock-2"), capture: capture, mode: .replace) == .notPresent)
        #expect(try f.store.writeOpen(sampleOpen(unlock: "unlock-2"), capture: capture, mode: .create) == .written)
        guard case .part(let part) = try f.store.readOpen(now: Date(), erasing: false) else { return }
        #expect(part.unlockID == "unlock-2")
    }

    @Test func aWriteIsRefusedWhileTheKeysPartIsMissingOrOfAnotherIdentity() throws {
        let f = try Fixture()
        let capture = try f.store.storeKeys(sampleKeys)
        try FileManager.default.removeItem(at: f.url(PushSnapshotStore.keysName))
        #expect(try f.store.writeOpen(sampleOpen(), capture: capture, mode: .create) == .moved)
        // Created anew: a new identity, a restarted generation, a new HMAC key, and no open part of the old identity.
        _ = try f.store.storeKeys(sampleKeys)
        guard case .part(let old) = try f.store.readKeys() else { return }
        _ = try f.store.writeOpen(sampleOpen(), capture: try #require(try f.store.capture()), mode: .create)
        try Data("handled".utf8).write(to: f.url(PushSnapshotStore.handledName))
        try FileManager.default.removeItem(at: f.url(PushSnapshotStore.keysName))
        _ = try f.store.storeKeys(sampleKeys)
        guard case .part(let anew) = try f.store.readKeys() else { return }
        #expect(anew.identity != old.identity && anew.hmacKey != old.hmacKey)
        #expect(!f.exists(PushSnapshotStore.openName) && !f.exists(PushSnapshotStore.handledName))
        #expect(try f.store.capture() == SnapshotCapture(identity: anew.identity, generation: 1))
    }

    @Test func rewritingTheKeysPartKeepsTheIdentityTheGenerationAndTheHmacKey() throws {
        let f = try Fixture()
        let capture = try f.store.storeKeys(sampleKeys)
        guard case .part(let first) = try f.store.readKeys() else { return }
        var changed = sampleKeys
        changed.sessions = "bmV3"
        changed.previews = .nothing
        changed.unlockID = "unlock-9"
        #expect(try f.store.storeKeys(changed) == capture)
        guard case .part(let second) = try f.store.readKeys() else { return }
        #expect(second.identity == first.identity && second.hmacKey == first.hmacKey)
        #expect(second.sessions == "bmV3" && second.previews == .nothing && second.unlockID == "unlock-9")
    }

    @Test func eraseAllRemovesEveryFileAndTheKey() throws {
        let f = try Fixture()
        let capture = try f.store.storeKeys(sampleKeys)
        _ = try f.store.writeOpen(sampleOpen(), capture: capture, mode: .create)
        try Data("handled".utf8).write(to: f.url(PushSnapshotStore.handledName))
        #expect(f.wrapper.hasKey)
        try f.store.eraseAll()
        typealias Files = PushSnapshotStore
        let names = [Files.keysName, Files.openName, Files.generationName, Files.handledName]
        for name in names {
            #expect(!f.exists(name))
        }
        #expect(!f.wrapper.hasKey)
        // Idempotent.
        try f.store.eraseAll()
        #expect(try f.store.readKeys() == .missing)
    }

    @Test func theDirectoryIsExcludedFromBackupsAndFilesAreOwnerOnly() throws {
        let f = try Fixture()
        try f.store.storeKeys(sampleKeys)
        let values = try f.directory.resourceValues(forKeys: [.isExcludedFromBackupKey])
        #expect(values.isExcludedFromBackup == true)
        let attributes = try FileManager.default.attributesOfItem(atPath: f.url(PushSnapshotStore.keysName).path)
        #expect((attributes[.posixPermissions] as? Int) == 0o600)
        // No temporary file is left behind.
        let names = try FileManager.default.contentsOfDirectory(atPath: f.directory.path)
        #expect(names.allSatisfy { !$0.hasSuffix(".tmp") })
    }

    @Test func theFileCoordinationRunsSectionsWithAndWithoutATimeout() throws {
        let dir = try scratchDirectory().appendingPathComponent("coordinated", isDirectory: true)
        #expect(try FileCoordination(directory: dir).run { 41 + 1 } == 42)
        #expect(try FileCoordination(directory: dir, timeout: 5).run { "done" } == "done")
        let timed = FileCoordination(directory: dir, timeout: 5)
        #expect(throws: PushSnapshotError.self) { try timed.run { throw PushSnapshotError.unavailable } }
    }

    /// Another section holds the directory: the timed one gives up when its time is up, returns at once and never runs its body, and
    /// the directory is usable again after the other ends.
    @Test func aSectionThatCannotBeEnteredGivesUpInTimeAndNeverRunsItsBody() throws {
        let dir = try scratchDirectory().appendingPathComponent("held", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let holder = Thread {
            var error: NSError?
            NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: dir, options: [], error: &error) { _ in
                entered.signal()
                release.wait()
            }
        }
        holder.start()
        entered.wait()
        let ran = LockedFlag()
        let started = Date()
        #expect(throws: PushSnapshotError.coordinationTimeout) {
            try FileCoordination(directory: dir, timeout: 0.4).run(creating: false) { ran.set() }
        }
        #expect(Date().timeIntervalSince(started) < 3)
        release.signal()
        // The abandoned request must not run its body later, when the directory is free.
        #expect(try FileCoordination(directory: dir, timeout: 5).run(creating: false) { 7 } == 7)
        Thread.sleep(forTimeInterval: 0.3)
        #expect(!ran.value)
    }
}

@Suite struct DirectoryEraseTests {
    @Test func theCleanupRemovesTheWholeDirectoryAndTheKeyWhateverIsInIt() throws {
        let f = try Fixture()
        let capture = try f.store.storeKeys(sampleKeys)
        _ = try f.store.writeOpen(sampleOpen(), capture: capture, mode: .create)
        try Data("stale".utf8).write(to: f.url("stray-file"))
        try Data("tmp".utf8).write(to: f.url(".open.1234.tmp"))
        try f.store.eraseDirectory()
        #expect(!FileManager.default.fileExists(atPath: f.directory.path))
        #expect(!f.wrapper.hasKey)
        // Nothing there: nothing to do, no error.
        try f.store.eraseDirectory()
    }

    @Test func theCleanupGoesOnWhenTheKeyCannotBeRead() throws {
        let f = try Fixture()
        _ = try f.store.storeKeys(sampleKeys)
        let switchable = SwitchableKey()
        let blind = PushSnapshotStore(directory: f.directory, keys: switchable, wrapper: f.wrapper, coordination: NoCoordination())
        switchable.fail = true
        try blind.eraseDirectory()
        #expect(!FileManager.default.fileExists(atPath: f.directory.path))
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var value: Bool { lock.withLock { flag } }
    func set() { lock.withLock { flag = true } }
}
