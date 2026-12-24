import CryptoKit
import Foundation
import Testing
import VettIDData
import VettIDKeys
import VettIDPushSnapshot
@testable import VettID

/// The push snapshot at the app level (IOS-PLAN §6.9, 0.1.98; PUSH-GATEWAY §10.4): the groups and the extension in the built app,
/// the state files' key in the push-only group, and the first-run cleanup and a wipe reaching the app group's files.
@Suite(.serialized) struct PushSnapshotWiringTests {
    @Test func theGroupsAreNamedFromTheBuildsBundleIdAndTeamPrefix() throws {
        let g = try #require(PushSnapshotGroups.from(prefix: "TEAM123456.", bundleID: "com.vettid.app.staging"))
        #expect(g.keychain.app == "TEAM123456.com.vettid.app.staging")
        #expect(g.keychain.push == "TEAM123456.com.vettid.app.staging.push")
        #expect(g.appGroup == "group.com.vettid.app.staging")
        // A prefix the build did not expand, an empty one or none: no groups, so no snapshot.
        #expect(PushSnapshotGroups.from(prefix: "$(AppIdentifierPrefix)", bundleID: "com.vettid.app") == nil)
        #expect(PushSnapshotGroups.from(prefix: "", bundleID: "com.vettid.app") == nil)
        #expect(PushSnapshotGroups.from(prefix: nil, bundleID: "com.vettid.app") == nil)
        #expect(PushSnapshotGroups.from(prefix: "TEAM.", bundleID: nil) == nil)
    }

    @Test func thisBuildHasTheGroupsItsEntitlementsList() throws {
        let g = try #require(PushSnapshotGroups.current())
        #expect(g.appGroup == "group." + (Bundle.main.bundleIdentifier ?? ""))
        #expect(g.keychain.push == g.keychain.app + ".push")
    }

    /// The extension is embedded in the app, with the notification service point, its own bundle id, and the wake's fallback text.
    @Test func theExtensionIsEmbeddedWithItsFallbackText() throws {
        let plugins = try #require(Bundle.main.builtInPlugInsURL)
        let appex = try #require(Bundle(url: plugins.appendingPathComponent("NotificationService.appex")))
        #expect(appex.bundleIdentifier == (Bundle.main.bundleIdentifier ?? "") + ".NotificationService")
        let ext = appex.object(forInfoDictionaryKey: "NSExtension") as? [String: Any]
        #expect(ext?["NSExtensionPointIdentifier"] as? String == "com.apple.usernotifications.service")
        #expect(appex.localizedString(forKey: "WAKE_FALLBACK", value: "missing", table: nil) == "New activity in VettID")
        // The sounds a notification sets by its category are in the extension as well as in the app.
        for sound in ["vettid_general", "vettid_message", "vettid_urgent"] {
            #expect(appex.url(forResource: sound, withExtension: "caf") != nil, Comment(rawValue: sound))
            #expect(Bundle.main.url(forResource: sound, withExtension: "caf") != nil, Comment(rawValue: sound))
        }
    }

    // MARK: The state files' key, in the real keychain

    private let on = ProtectedDataFlag(available: true)
    private let account = "vettid.test.push_group_key"

    private func items(_ g: PushSnapshotGroups) -> (app: KeychainItem, push: KeychainItem) {
        (
            KeychainItem(account: account, accessible: .afterFirstUnlockThisDeviceOnly, accessGroup: g.keychain.app),
            KeychainItem(account: account, accessible: .afterFirstUnlockThisDeviceOnly, accessGroup: g.keychain.push)
        )
    }

    /// An install whose key is in the app's own group keeps opening its files, and the key then lives in the push-only group only.
    @Test func theKeyInTheAppsOwnGroupMovesToThePushOnlyGroup() throws {
        let g = try #require(PushSnapshotGroups.current())
        let (app, push) = items(g)
        try app.delete()
        try push.delete()
        defer {
            try? app.delete()
            try? push.delete()
        }
        let old = Array(repeating: UInt8(3), count: 32)
        try app.write(old)
        let holder = KeychainFileKeyHolder(account: account, protectedData: on, groups: g.keychain)
        #expect(try holder.key().withUnsafeBytes { Array($0) } == old)
        #expect(push.lookup(on) == .found(old))
        #expect(app.lookup(on) == .missing)
        // Again, and from a new holder: the same key, nothing to do.
        let again = try KeychainFileKeyHolder(account: account, protectedData: on, groups: g.keychain).key()
        #expect(again.withUnsafeBytes { Array($0) } == old)
        // A fresh install makes its key in the push-only group, never in the app's own.
        try push.delete()
        let made = try KeychainFileKeyHolder(account: account, protectedData: on, groups: g.keychain).key().withUnsafeBytes { Array($0) }
        #expect(made.count == 32 && push.lookup(on) == .found(made) && app.lookup(on) == .missing)
    }

    // MARK: The cleanup and the wipe

    private func store(_ dir: URL, _ key: TestFileKey) -> PushSnapshotStore {
        PushSnapshotStore(directory: dir, keys: key, wrapper: NoWrapper(), coordination: NoCoordination())
    }

    private func writeSnapshot(_ store: PushSnapshotStore) throws {
        let keys = PushKeysInput(
            sessions: "c2Vzc2lvbnM=", relayURL: "https://relay.example", vaultRelayKey: "a2V5", relaySeed: [1, 2, 3], previews: .names,
            unlockID: "u1"
        )
        let capture = try store.storeKeys(keys)
        let open = PushOpenInput(unlockID: "u1", expiresAt: Date().addingTimeInterval(60), names: .none, cover: nil, previews: .names)
        #expect(try store.writeOpen(open, capture: capture, mode: .create) == .written)
    }

    /// The first-run cleanup reaches the app group's files (IOS-PLAN §6.1, 0.1.98) through the snapshot's eraser.
    @Test func theFirstRunCleanupErasesTheAppGroupsFiles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let snapshotDir = root.appendingPathComponent("group/PushSnapshot", isDirectory: true)
        let data = root.appendingPathComponent("VettID", isDirectory: true)
        let snapshot = store(snapshotDir, TestFileKey())
        try writeSnapshot(snapshot)
        try Data("stray".utf8).write(to: snapshotDir.appendingPathComponent("stray"))
        let order = Order()
        let cleanup = FirstRunCleanup(
            directory: data, protectedData: ProtectedDataFlag(available: true),
            erasers: [PushSnapshotEraser(store: snapshot), OrderedEraser(order, "keychain")], dataFiles: []
        )
        #expect(try cleanup.run() == .cleaned)
        #expect(!FileManager.default.fileExists(atPath: snapshotDir.path))
        #expect(order.names == ["keychain"])
    }

    /// A wipe erases the snapshot first, while the state files' key still exists, then the keychain.
    @Test func aWipeErasesTheSnapshotBeforeTheKeychain() throws {
        let data = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let order = Order()
        let targets = AppWipeTargets(data: data, hardware: [OrderedEraser(order, "hardware")], snapshot: OrderedEraser(order, "snapshot"))
        #expect(targets.erasers.count == 3)
        #expect(targets.erasers.first is OrderedEraser)
        for e in targets.erasers { try? e.deleteAll() }
        #expect(order.names.first == "snapshot" && order.names.last == "hardware")
    }

    /// The directory of the open part goes with the snapshot, and an erase with no state files' key still removes the files.
    @Test func theEraserRemovesTheFilesWithoutMakingAKey() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent("PushSnapshot", isDirectory: true)
        try writeSnapshot(store(dir, TestFileKey()))
        let blind = store(dir, TestFileKey(fails: true))
        try PushSnapshotEraser(store: blind).deleteAll()
        #expect(!FileManager.default.fileExists(atPath: dir.path))
        // No snapshot at all (a build without groups): nothing to do.
        try PushSnapshotEraser(store: nil).deleteAll()
    }

    /// A learned write that wrote no open part (no deadline yet) does not end the learning; only one that wrote it does.
    @Test func onlyAWrittenOpenPartEndsTheLearning() {
        #expect(!AppPushSnapshot.stillLearning(after: .wroteOpen))
        for result in [ApplyOutcome.noOpen, .dropped, .failed, .skipped] {
            #expect(AppPushSnapshot.stillLearning(after: result), "\(result)")
        }
    }

    /// One re-read per drop: a write that reaches the open part gives the next drop its re-read again; no write, no second one.
    @Test func aWrittenOpenPartGivesTheNextDropItsReread() {
        var t = LearnTracker()
        t.needs = true
        let first = t.learned(.dropped)
        let second = t.learned(.dropped)
        let noCapture = t.noCapture()
        #expect(first, "the first drop asks")
        #expect(!second, "the second, with no write between, does not")
        #expect(!noCapture)
        #expect(t.needs)
        let wrote = t.learned(.wroteOpen)
        #expect(!wrote && !t.needs && !t.tried)
        let again = t.learned(.dropped)
        #expect(again, "after a write, the next drop asks again")
        // A write with no open part leaves the learning open and asks nothing.
        var u = LearnTracker()
        u.needs = true
        let none = u.learned(.noOpen)
        #expect(!none && u.needs && !u.tried)
    }

    // MARK: Pinned lines

    private func code(_ path: String) throws -> [String] {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8).split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.hasPrefix("//") }
    }

    /// The order the spec fixes: the open part is erased, then the notifications that carry names go; and a narrower choice is
    /// written first. The lines that do it, pinned by their text. (The sources are not on a phone.)
    @Test(.enabled(if: PushSnapshotWiringTests.onSimulator, "the sources are not on a phone"))
    func theEraseComesBeforeTheRemovalAndTheNarrowingBeforeTheChoice() throws {
        let notifications = try code("App/Composition/AppNotifications.swift")
        #expect(notifications.contains("if let erase = self?.eraseThenRemove { erase(reason) } else { notifier?.cleared() }"))
        #expect(notifications.contains("if let changing = self?.settingChanging { changing(chosen, apply) } else { apply() }"))
        let snapshot = try code("App/Composition/AppPushSnapshot.swift")
        let narrowing = try #require(snapshot.firstIndex(of: "keeper.narrow(state) { [weak self] in"))
        #expect(Array(snapshot[narrowing...].prefix(4)) == [
            "keeper.narrow(state) { [weak self] in", "Task { @MainActor in", "self?.dropVoidHolds()", "apply()",
        ])
        #expect(snapshot.contains("vault.pushHooks.invalidated = invalidationHook()"))
        #expect(snapshot.contains("let erased = keeper?.closeOpenAndWait() ?? true"))
        #expect(snapshot.contains("vault.pushHooks.beforeLearning = { [weak self] in await self?.capture() ?? .none }"))
        #expect(snapshot.contains("return PushLearningToken(epoch: await keeper.beginLearning().epoch)"))
        #expect(snapshot.contains("vault.pushHooks.learningEnded = { [weak self] in self?.captureEnded($0, learnedWrite: $1) }"))
        #expect(snapshot.contains("let ending = PushSnapshotKeeper.LearningToken(epoch: epoch)"))
        // Turning Apple push on takes a capture and ends it after the write (else it stays outstanding until an erase).
        let turnedOn = try #require(snapshot.firstIndex(of: "let token = await self?.capture() ?? .none"))
        #expect(Array(snapshot[turnedOn...].prefix(3)) == [
            "let token = await self?.capture() ?? .none", "self?.evaluate()", "self?.captureEnded(token)",
        ])
        // A request begun before the keeper is ready takes no capture and its token is a no-op.
        #expect(snapshot.contains("guard ready, let keeper else { return .none }"))
        #expect(snapshot.contains("guard let epoch = token.epoch else { return }"))
        // An unlock that opened or a check that passed keeps its capture until the learned write is done (or an erase, or the limit).
        #expect(snapshot.contains("guard learnedWrite, epoch == keeper?.eraseEpoch else { return keeper?.endLearning(ending) ?? () }"))
        #expect(snapshot.contains("releaseHeld(upTo: holds)"))
        #expect(snapshot.contains("for hold in ending { keeper?.endLearning(hold.token) }"))
        #expect(snapshot.contains("rereads.count += 1"))
        // What is written is the choice already made (a narrow in progress included), never the setting as it still stands.
        #expect(snapshot.contains("let state = makeState(source: source, open: open, previews: lastPreviews)"))
        // Signed out: everything of the snapshot goes (once); a vault that stopped being open without a clear closes the open part.
        #expect(snapshot.contains("if !wasSignedOut { erasedForSignOut() }"))
        let signOut = try #require(snapshot.firstIndex(of: "func erasedForSignOut() {"))
        #expect(Array(snapshot[signOut...].prefix(3)) == ["func erasedForSignOut() {", "releaseHeld()", "keeper?.eraseAll()"])
        #expect(snapshot.contains("if wasOpen { keeper?.closeOpen() }"))
        #expect(snapshot.contains("if !open { stoppedBeingOpen() }"))
        // A locked or pending phase is covered; a wipe erases everything, a lock or a hold the open part.
        #expect(snapshot.contains("case .locked, .pending: position = .covering"))
        #expect(snapshot.contains("case .lock, .hold: keeper.closeOpen()"))
        #expect(snapshot.contains("case .wipe: keeper.eraseAll()"))
        // A dropped write is read again through the one phase reader, never by a read of the snapshot's own.
        let root = try code("App/VettIDApp.swift")
        #expect(root.contains(".onChange(of: pushRereads) { Task { await reader.tryAgain() } }"))
        let composition = try code("App/Composition/AppComposition.swift")
        #expect(composition.contains { $0.contains("erasers: [snapshot.eraser, KeychainEraser()] + hardware.erasers") })
        #expect(composition.contains("snapshot.wiped()"))
        // The hooks (the removal of notifications after an erase) are set before the launch erase can run.
        let start = try #require(composition.firstIndex { $0.hasPrefix("pushSnapshot.start(") })
        let erase = try #require(composition.firstIndex { $0.hasPrefix("pushSnapshot.launchErase()") })
        #expect(start < erase)
    }

    private static var onSimulator: Bool {
        #if targetEnvironment(simulator)
        true
        #else
        false
        #endif
    }
}

private struct TestFileKey: SnapshotKeyProvider {
    var fails = false
    func key() throws -> SymmetricKey {
        if fails { throw PushSnapshotError.unavailable }
        return SymmetricKey(data: Array(repeating: 7, count: 32))
    }
}

private struct NoWrapper: SeedCopyWrapper {
    func wrap(_ seed: [UInt8]) throws -> [UInt8] { seed }
    func unwrap(_ blob: [UInt8]) throws -> [UInt8] { blob }
    func deleteKey() throws {}
}

private final class Order: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [String] = []
    var names: [String] { lock.withLock { list } }
    func note(_ n: String) { lock.withLock { list.append(n) } }
}

private struct OrderedEraser: KeyEraser {
    let order: Order
    let name: String
    init(_ order: Order, _ name: String) {
        self.order = order
        self.name = name
    }

    func deleteAll() throws { order.note(name) }
}
