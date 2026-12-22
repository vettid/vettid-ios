import Foundation
import Observation
import UIKit
import VettIDData
import VettIDKeys
import VettIDPushSnapshot
import VettIDVault

/// The app's side of the push snapshot (IOS-PLAN §6.9, 0.1.98): what the notification service extension reads of the phone, in
/// the app group. It follows the vault and writes through ``PushSnapshotKeeper``:
///
/// - **Written** when it learns the vault is open and not held (an unlock's result, a passed check that ends a hold or a due check,
///   a status read, Apple push turned on) and when the connections, the devices, the setting, the deadline or the cover time change,
///   against the generation and identity captured before the request that told it (``PushSnapshotHooks/beforeLearning``).
/// - **Erased**, first, then the notifications that carry names removed: at the vault lock, a hold, a wipe, a close, at every launch
///   and, before the message is acked, on every `vault.held` and `vault.locking` collected. The keys part goes at a wipe (which an
///   unlink, a transfer away and an account change all end in), at sign-out, and at ``off()``, which Settings calls with the Off
///   mode (a later row).
/// - **Narrower setting**: written before it takes effect, then the notifications that show more are removed.
///
/// Nothing here is logged. Without groups (a build with no such entitlements) nothing is written.
@MainActor
final class AppPushSnapshot {
    let keeper: PushSnapshotKeeper?
    /// Erases the snapshot's files and key: first among the erasers of the first-run cleanup and a wipe.
    let eraser: any KeyEraser

    private weak var vault: VaultManager?
    private weak var appLock: AppLock?
    private weak var previews: NotificationPreviewsSetting?
    private weak var notifications: AppNotifications?
    private var wasOpen = false
    private var wasAllowed = false
    private var launched = false
    private var wasSignedOut = false
    private var lastUnlockID: String?
    private var lastPreviews: NotificationPreviews = .names
    /// The vault was just learned open (or its opening's name changed), and the open part is not written yet.
    private var needsLearn = false
    private var relearnTried = false
    private var backgroundedAt: Double?
    private var clock: Task<Void, Never>?
    private var observers: [any NSObjectProtocol] = []

    /// [fileKey]: the state files' key; [groups]: nil where this build has none.
    init(groups: PushSnapshotGroups?, fileKey: KeychainFileKeyHolder, protectedData: any ProtectedData) {
        guard let groups, let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groups.appGroup) else {
            keeper = nil
            eraser = PushSnapshotEraser(store: nil)
            return
        }
        let directory = PushSnapshotStore.directory(in: container)
        let wrapper = SecureEnclaveSeedCopyWrapper(group: groups.keychain.push)
        let coordination = FileCoordination(directory: directory)
        keeper = PushSnapshotKeeper(
            store: PushSnapshotStore(
                directory: directory, keys: SnapshotFileKey(holder: fileKey, creating: true), wrapper: wrapper, coordination: coordination
            ),
            section: BackgroundSection()
        )
        eraser = PushSnapshotEraser(store: PushSnapshotStore(
            directory: directory, keys: SnapshotFileKey(holder: fileKey, creating: false), wrapper: wrapper, coordination: coordination
        ))
    }

    /// Wires the snapshot to the vault, the app lock, the setting and the notifications, and erases the open part (every launch).
    func start(vault: VaultManager, appLock: AppLock, previews: NotificationPreviewsSetting, notifications: AppNotifications) {
        self.vault = vault
        self.appLock = appLock
        self.previews = previews
        self.notifications = notifications
        lastPreviews = previews.previews
        guard let keeper else { return }
        keeper.removeNamed = { [weak notifications] in Task { @MainActor in notifications?.removeNamed() } }
        keeper.onDropped = { [weak self] in Task { @MainActor in self?.relearn() } }
        vault.pushHooks.beforeLearning = { [weak keeper] in keeper?.beginLearning() }
        vault.pushHooks.changed = { [weak self] in self?.evaluate() }
        vault.pushHooks.invalidated = { [weak keeper] in keeper?.closeOpenAndWait() }
        notifications.eraseThenRemove = { [weak self] reason in self?.cleared(reason) }
        notifications.settingChanging = { [weak self] chosen, apply in self?.settingChanging(chosen, apply) ?? apply() }
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.enteredBackground() }
            },
            center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.returnedToForeground() }
            },
        ]
        track()
        startClock()
    }

    // MARK: Events

    /// At every launch the open part is erased, whatever it says; the vault is learned open again, and written, after. Once, and
    /// only when the first-run cleanup has run (before it, the state files' key is not read).
    func launchErase() {
        guard let keeper, !launched else { return }
        launched = true
        keeper.launch()
    }

    /// Apple push is allowed (read at launch, on each return to the foreground and after the ask): turned on is a state learned.
    func allowedChanged(_ allowed: Bool) {
        let turnedOn = allowed && !wasAllowed
        wasAllowed = allowed
        guard let keeper, turnedOn else { return }
        // Turned on while the vault is open: a state learned, so the generation is taken first.
        if !keeper.hasCapture, isOpen { keeper.beginLearning() }
        needsLearn = isOpen
        relearnTried = false
        evaluate()
    }

    /// Off (Settings → Notifications, a later row): everything of the snapshot, then the notifications that carry names.
    func off() { keeper?.eraseAll() }

    /// A wipe: erased and waited for, because the keychain (the state files' key) is erased right after.
    func wiped() { keeper?.eraseAllAndWait() }

    private func cleared(_ reason: FeedClearReason) {
        guard let keeper else {
            notifications?.removeNamed()
            return
        }
        needsLearn = false
        switch reason {
        case .lock, .hold: keeper.closeOpen()
        case .wipe: keeper.eraseAll()
        }
    }

    private func enteredBackground() {
        backgroundedAt = PushClock.now()
        evaluate()
    }

    private func returnedToForeground() {
        backgroundedAt = nil
        evaluate()
    }

    /// A write dropped (the generation or the identity moved) or the state came by a path that took no capture first: the open part
    /// waits for the next request that tells the app the vault's state (the status read of a return to the foreground, an unlock, an
    /// owner check), which takes the capture before it asks. This never reads the status itself: the phase is read only through the
    /// phase reader (chosen; not in the spec).
    private func relearn() {
        guard isOpen else { return }
        needsLearn = true
        relearnTried = true
    }

    // MARK: The state

    private var isOpen: Bool { AppNotifications.shellOpen(vault) }

    private func track() {
        withObservationTracking {
            _ = vault?.phase
            _ = vault?.ownerChecks.ownerCheck
            _ = vault?.ownerChecks.checkAfterCancel
            _ = vault?.releaseUpdate.required
            _ = vault?.connections.connections
            _ = vault?.history.knownDevices
            _ = previews?.previews
            _ = appLock?.state
            _ = appLock?.timeout
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.evaluate()
                self?.track()
            }
        }
    }

    /// The cover's start moves on: while the app is in front it is rewritten each minute (``PushCoverRule``).
    private func startClock() {
        clock?.cancel()
        clock = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(PushCoverRule.rewriteEvery))
                guard let self, UIApplication.shared.applicationState == .active else { continue }
                evaluate()
            }
        }
    }

    private func evaluate() {
        guard let keeper, let vault else { return }
        let source = vault.pushSnapshotSource()
        let open = isOpen
        let unlockID = source?.unlockID
        if vault.phase == .signedOut {
            // An account change or a sign-out: nothing of the snapshot is kept.
            if !wasSignedOut { keeper.eraseAll() }
            wasSignedOut = true
            wasOpen = false
            return
        }
        wasSignedOut = false
        if open, unlockID != nil, !wasOpen || unlockID != lastUnlockID {
            needsLearn = true
            relearnTried = false
        }
        if !open {
            // The vault stopped being open without a clear (a check past its deadline, an update required first).
            if wasOpen { keeper.closeOpen() }
            needsLearn = false
        }
        wasOpen = open
        lastUnlockID = open ? unlockID : nil
        let state = makeState(source: source, open: open, previews: previews?.previews ?? .names)
        if needsLearn {
            if keeper.hasCapture {
                keeper.apply(state, learned: true)
                needsLearn = false
            } else if !relearnTried {
                // The state came by a path that took no capture first: read the vault's status (which takes one).
                relearn()
            }
        } else {
            keeper.apply(state, learned: false)
        }
    }

    private func makeState(source: PushSnapshotSource?, open: Bool, previews chosen: NotificationPreviews) -> PushSnapshotState {
        let setting = PushPreviews(rawValue: chosen.rawValue) ?? .nothing
        let keys = source.map {
            PushKeysInput(
                sessions: $0.sessions, relayURL: $0.relayURL, vaultRelayKey: $0.vaultRelayKey, relaySeed: $0.relaySeed,
                previews: setting, unlockID: $0.unlockID
            )
        }
        var input: PushOpenInput?
        if open, let vault, let unlockID = source?.unlockID, let deadline = vault.ownerChecks.ownerCheck?.deadline {
            // (chosen; not in the spec) Without a deadline the check has none to expire at: no open part, so no names show.
            input = PushOpenInput(
                unlockID: unlockID, expiresAt: deadline, names: names(vault), cover: cover(), previews: setting
            )
        }
        return PushSnapshotState(on: notifications?.allowed ?? false, keys: keys, open: input)
    }

    private func names(_ vault: VaultManager) -> PushNames {
        PushNames(
            connections: vault.connections.connections.map {
                PushConnectionName(id: $0.id, first: $0.firstName ?? "", last: $0.lastName ?? "", display: $0.name)
            },
            devices: (vault.history.knownDevices?.names ?? [:]).map { PushDeviceName(id: $0.key, name: $0.value) }
        )
    }

    private func cover() -> PushCover? {
        guard let appLock, appLock.state != .disabled else { return nil }
        return PushCoverRule.cover(timeout: Double(appLock.timeout.rawValue), backgroundedAt: backgroundedAt)
    }

    // MARK: The setting

    private static func rank(_ p: NotificationPreviews) -> Int {
        switch p {
        case .nothing: 0
        case .names: 1
        case .namesAndText: 2
        }
    }

    /// A choice of what notifications show: a narrower one is written to both parts before [apply] (which removes what shows more)
    /// runs; a wider one is written as a change.
    private func settingChanging(_ chosen: NotificationPreviews, _ apply: @escaping @MainActor () -> Void) {
        let before = lastPreviews
        lastPreviews = chosen
        guard let keeper, let vault else { return apply() }
        let state = makeState(source: vault.pushSnapshotSource(), open: isOpen, previews: chosen)
        if Self.rank(chosen) < Self.rank(before) {
            keeper.narrow(state) { Task { @MainActor in apply() } }
        } else {
            keeper.apply(state, learned: false)
            apply()
        }
    }
}

/// A background task around each coordinated section (IOS-PLAN §6.9: "the app holds a background task around each one"). Begun
/// from whichever thread asks for the work (the main thread is waited for, briefly), ended from the work's own thread.
struct BackgroundSection: PushSnapshotSection {
    func begin() -> Int? {
        let begin: @MainActor () -> Int? = {
            let id = UIApplication.shared.beginBackgroundTask(withName: "push-snapshot", expirationHandler: nil)
            return id == .invalid ? nil : id.rawValue
        }
        if Thread.isMainThread { return MainActor.assumeIsolated(begin) }
        return DispatchQueue.main.sync { MainActor.assumeIsolated(begin) }
    }

    func end(_ token: Int) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated { UIApplication.shared.endBackgroundTask(UIBackgroundTaskIdentifier(rawValue: token)) }
        }
    }
}
