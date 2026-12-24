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
    /// A coordinated section that cannot be entered in this time fails (and is owed or retried), so that no wait outlasts the
    /// background task that holds it.
    private static let coordinationTimeout: TimeInterval = 8
    /// The whole wait for the extension's ledger (the read of its section included): not answered in this time reads as "not notified",
    /// and the item posts as it would without an extension.
    private static let ledgerTimeout: TimeInterval = 1
    let keeper: PushSnapshotKeeper?
    /// Reads the extension's ledger of notified items once for a batch, off the main actor (a short coordination of its own).
    private let ledger: NotifiedLookup?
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
    /// The captures of requests that ended in a state to be written as learned, and whose end waits for that write
    /// (``captureEnded(_:learnedWrite:)``); and the limit after which they end whatever happened (10 s from the oldest one held,
    /// so a later one does not extend it; chosen; not in the spec).
    private struct Held {
        let token: PushSnapshotKeeper.LearningToken
        /// The order the hold was taken in: a learned write's outcome releases only the holds taken before that write was applied.
        let sequence: Int
        /// When it was taken: the limit counts from the oldest hold left.
        let since: ContinuousClock.Instant
    }

    private var held: [Held] = []
    /// How many holds were taken so far.
    private(set) var holdCount = 0
    private var heldLimit: Task<Void, Never>?
    /// How long the oldest capture held waits for its write (a test sets it shorter).
    var heldFor: Duration = .seconds(10)
    /// How many captures wait for a learned write now.
    var heldCount: Int { held.count }
    /// The first-run cleanup has run and the launch erase was made: before it nothing here reads a key.
    private var ready = false
    /// Asked (counted) when a dropped write needs the vault's status read again: the app's root asks the phase reader, the one
    /// reader of the phase (``PushRereadRequests``).
    let rereads = PushRereadRequests()
    private var lastUnlockID: String?
    private var lastPreviews: NotificationPreviews = .names
    /// The vault was just learned open (or its opening's name changed), and the open part is not written yet.
    var learn = LearnTracker()
    private var backgroundedAt: Double?
    private var clock: Task<Void, Never>?
    private var observers: [any NSObjectProtocol] = []

    /// A snapshot over a given [keeper] (tests); it has no extension ledger.
    init(keeper: PushSnapshotKeeper?) {
        self.keeper = keeper
        ledger = nil
        eraser = PushSnapshotEraser(store: nil)
    }

    /// [fileKey]: the state files' key; [groups]: nil where this build has none.
    init(groups: PushSnapshotGroups?, fileKey: KeychainFileKeyHolder, protectedData: any ProtectedData) {
        guard let groups, let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groups.appGroup) else {
            keeper = nil
            ledger = nil
            eraser = PushSnapshotEraser(store: nil)
            return
        }
        let directory = PushSnapshotStore.directory(in: container)
        let wrapper = SecureEnclaveSeedCopyWrapper(group: groups.keychain.push)
        let coordination = FileCoordination(directory: directory, timeout: Self.coordinationTimeout)
        let ledgerStore = PushSnapshotStore(
            directory: directory, keys: SnapshotFileKey(holder: fileKey, creating: false), wrapper: wrapper,
            coordination: FileCoordination(directory: directory, timeout: Self.ledgerTimeout)
        )
        ledger = NotifiedLookup(timeout: .seconds(Self.ledgerTimeout)) { ledgerStore.notifiedSet() }
        keeper = PushSnapshotKeeper(
            store: PushSnapshotStore(
                directory: directory, keys: SnapshotFileKey(holder: fileKey, creating: true),
                erasingKeys: SnapshotFileKey(holder: fileKey, creating: false), wrapper: wrapper, coordination: coordination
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
        vault.pushHooks.beforeLearning = { [weak self] in await self?.capture() ?? .none }
        vault.pushHooks.learningEnded = { [weak self] in self?.captureEnded($0, learnedWrite: $1) }
        vault.pushHooks.changed = { [weak self] in self?.evaluate() }
        vault.pushHooks.learnt = { [weak self] in self?.evaluate() }
        vault.pushHooks.invalidated = invalidationHook()
        notifications.eraseThenRemove = { [weak self] reason in self?.cleared(reason) }
        notifications.alreadyNotified = { [weak self] itemID in await self?.alreadyNotified(itemID) ?? false }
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

    /// What runs when a `vault.held` or `vault.locking` was collected, on the collecting thread: the open part is erased (and waited
    /// for), and the holds that erase made void are dropped on the main actor.
    func invalidationHook() -> @Sendable () -> Bool {
        { [weak keeper, weak self] in
            let erased = keeper?.closeOpenAndWait() ?? true
            Task { @MainActor in self?.dropVoidHolds() }
            return erased
        }
    }

    /// Whether the extension already notified [itemID] (PUSH-GATEWAY §11.2 step 5): the notifier then does not post it again. Not before
    /// the first-run cleanup has run (before it, the state files' key is not read).
    func alreadyNotified(_ itemID: String) async -> Bool {
        guard ready, let ledger else { return false }
        return await ledger.contains(itemID)
    }

    // MARK: Events

    /// At every launch the open part is erased, whatever it says; the vault is learned open again, and written, after. Once, and
    /// only when the first-run cleanup has run (before it, the state files' key is not read).
    func launchErase() {
        guard let keeper, !launched else { return }
        launched = true
        keeper.launch()
        ready = true
    }

    /// The generation and the identity, taken (and waited for) before a request that tells the app the vault's state is sent.
    private func capture() async -> PushLearningToken {
        // A request begun before the keeper is ready takes no capture: its token is a no-op.
        guard ready, let keeper else { return .none }
        return PushLearningToken(epoch: await keeper.beginLearning().epoch)
    }

    /// The request a capture was taken for is over: paired with ``capture()`` through its token (a request that took none ends none,
    /// and an end from before an erase does not count against a newer capture).
    func captureEnded(_ token: PushLearningToken, learnedWrite: Bool = false) {
        guard let epoch = token.epoch else { return }
        let ending = PushSnapshotKeeper.LearningToken(epoch: epoch)
        // A capture of an earlier epoch (an erase came since) is void: its end counts for nothing, and it is not held.
        guard learnedWrite, epoch == keeper?.eraseEpoch else { return keeper?.endLearning(ending) ?? () }
        // An unlock that opened or a check that passed is written as learned from the app's observation of the answer, which comes
        // after this: a capture begun in between would replace the one the answer was learned against. So the end waits for that
        // write's outcome (or an erase, or the vault not being open, or the limit, so that it is always ended).
        holdCount += 1
        held.append(Held(token: ending, sequence: holdCount, since: .now))
        // One limit, from the oldest capture held: a later one waits no longer than it.
        if heldLimit == nil { startLimit() }
    }

    private func startLimit() {
        guard let oldest = held.first else { return }
        let deadline = oldest.since + heldFor
        // The erase epoch the limit was set in: an erase since voids the holds it was set for, and the release must not end the ones taken
        // after that erase before their own limit (the erase's drop of the void holds may not have run yet).
        let epoch = keeper?.eraseEpoch
        heldLimit = Task { @MainActor [weak self] in
            try? await Task.sleep(until: deadline, clock: .continuous)
            guard !Task.isCancelled, let self else { return }
            guard epoch == keeper?.eraseEpoch else { return dropVoidHolds() }
            releaseHeld()
        }
    }

    /// Ends the captures that waited for a learned write: all of them, or only those taken up to [sequence] (the holds that existed
    /// when the write was applied). The limit runs again for those left, from the oldest of them.
    func releaseHeld(upTo sequence: Int? = nil) {
        heldLimit?.cancel()
        heldLimit = nil
        let limit = sequence ?? Int.max
        let ending = held.filter { $0.sequence <= limit }
        held.removeAll { $0.sequence <= limit }
        if !held.isEmpty { startLimit() }
        for hold in ending { keeper?.endLearning(hold.token) }
    }

    /// A sign-out or an account change: everything of the snapshot goes, and the captures held end with it.
    func erasedForSignOut() {
        releaseHeld()
        keeper?.eraseAll()
    }

    /// Drops the holds an erase made void (their end counts for nothing), and the limit when none is left.
    func dropVoidHolds() {
        guard let keeper else { return }
        held.removeAll { $0.token.epoch != keeper.eraseEpoch }
        heldLimit?.cancel()
        heldLimit = nil
        // The limit of the holds left counts from the oldest of them.
        if !held.isEmpty { startLimit() }
    }

    /// Whether the limit that ends the held captures is running.
    var heldLimitRunning: Bool { heldLimit != nil }

    /// Apple push is allowed (read at launch, on each return to the foreground and after the ask): turned on is a state learned.
    func allowedChanged(_ allowed: Bool) {
        let turnedOn = allowed && !wasAllowed
        wasAllowed = allowed
        guard let keeper, turnedOn, ready else { return }
        // Turned on while the vault is open: a state learned, so the generation is taken first.
        let needsCapture = !keeper.hasCapture && isOpen
        learn.needs = isOpen
        learn.tried = false
        guard needsCapture else { return evaluate() }
        Task { @MainActor [weak self] in
            let token = await self?.capture() ?? .none
            self?.evaluate()
            self?.captureEnded(token)
        }
    }

    /// Off (Settings → Notifications, a later row): everything of the snapshot, then the notifications that carry names.
    func off() {
        releaseHeld()
        keeper?.eraseAll()
    }

    /// A wipe: erased and waited for, because the keychain (the state files' key) is erased right after.
    func wiped() {
        releaseHeld()
        keeper?.eraseAllAndWait()
    }

    func cleared(_ reason: FeedClearReason) {
        guard let keeper else {
            notifications?.removeNamed()
            return
        }
        learn.needs = false
        releaseHeld()
        switch reason {
        case .lock, .hold: keeper.closeOpen()
        case .wipe: keeper.eraseAll()
        }
    }

    private func enteredBackground() {
        backgroundedAt = PushClock.now()
        keeper?.retryOwed()
        evaluate()
    }

    private func returnedToForeground() {
        backgroundedAt = nil
        keeper?.retryOwed()
        // The app lock has not judged the return yet: until it has, the cover counts as passed (``cover()``), and it is looked at
        // again once the lock has (its state is followed; this is for a return it leaves unlocked).
        evaluate()
        Task { @MainActor [weak self] in
            for delay in [Duration.milliseconds(500), .seconds(2)] {
                try? await Task.sleep(for: delay)
                self?.evaluate()
            }
        }
    }

    /// A write dropped (the generation or the identity moved) or the state came by a path that took no capture first: the capture
    /// is taken again with the vault's status read, and the state is written from its answer (IOS-PLAN §6.9). The read goes through
    /// the app's one phase reader: the root watches ``rereads`` and asks it, so this never reads the status itself.
    private func relearn() {
        guard isOpen, learn.noCapture() else { return }
        reread()
    }

    private func reread() {
        guard isOpen else { return }
        learn.needs = true
        rereads.count += 1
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
                guard let self else { continue }
                // An erase that failed is made again here, whether the app is in front or not.
                keeper?.retryOwed()
                guard UIApplication.shared.applicationState == .active else { continue }
                evaluate()
            }
        }
    }

    private func evaluate() {
        guard ready, let keeper, let vault else { return }
        let source = vault.pushSnapshotSource()
        let open = isOpen
        let unlockID = source?.unlockID
        if vault.phase == .signedOut {
            // An account change or a sign-out: nothing of the snapshot is kept.
            if !wasSignedOut { erasedForSignOut() }
            wasSignedOut = true
            wasOpen = false
            return
        }
        wasSignedOut = false
        if open, unlockID != nil, !wasOpen || unlockID != lastUnlockID {
            learn.needs = true
            learn.tried = false
        }
        if !open { stoppedBeingOpen() }
        wasOpen = open
        lastUnlockID = open ? unlockID : nil
        let state = makeState(source: source, open: open, previews: lastPreviews)
        if learn.needs {
            if keeper.hasCapture {
                // Learned only once an open part was written: a state with none (no deadline yet) is written when it has one.
                // The outcome is bound to this erase epoch and to the holds taken so far: a hold taken after waits for its own write.
                let epoch = keeper.eraseEpoch, holds = holdCount
                keeper.apply(state, learned: true, outcome: { [weak self] result in
                    Task { @MainActor in self?.learned(result, epoch: epoch, holds: holds) }
                })
            } else {
                // The state came by a path that took no capture first: read the vault's status (which takes one).
                releaseHeld()
                relearn()
            }
        } else {
            keeper.apply(state, learned: false)
        }
    }

    /// The vault stopped being open without a clear (a check past its deadline, an update required first).
    func stoppedBeingOpen() {
        if wasOpen { keeper?.closeOpen() }
        learn.needs = false
        releaseHeld()
    }

    /// What a learned write did: the open part is learned only when it was written; a drop asks for the status read again.
    /// The captures held end only when a write used the capture they stand for (an open part written, or the write dropped): a result of
    /// another request's write that wrote nothing (no open state yet, apple push off, a failure to retry) leaves them held, until a
    /// write, an erase, the vault not being open, or the limit.
    /// [epoch] and [holds]: the erase epoch and the number of holds taken when the write was applied (nil: all that are held); after an
    /// erase the holds of that epoch are gone already, and a hold taken since waits for its own write.
    func learned(_ result: ApplyOutcome, epoch: Int? = nil, holds: Int? = nil) {
        // The outcome of a write applied before an erase says nothing of the state now: no learning is counted, no status read asked.
        if let epoch, epoch != keeper?.eraseEpoch { return }
        if learn.learned(result) { reread() }
        switch result {
        case .wroteOpen, .dropped:
            releaseHeld(upTo: holds)
        case .noOpen, .skipped, .failed: break
        }
    }

    /// Whether the open state still has to be learned after a learned write: only a write that put an open part there ends it (a
    /// state with no deadline yet wrote none, and is written when it has one).
    nonisolated static func stillLearning(after result: ApplyOutcome) -> Bool { result != .wroteOpen }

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

    /// The cover's start (``PushCoverRule``): where the app lock stands decides it.
    private func cover() -> PushCover? {
        guard let appLock else { return nil }
        let position: PushLockPosition
        switch appLock.state {
        case .disabled: position = .off
        case .locked, .pending: position = .covering
        case .unlocked:
            // In front again and the app lock has not applied the return yet: it may lock the moment it does.
            position = backgroundedAt == nil && appLock.foregroundCheckPending ? .returnNotJudged : .clear
        }
        return PushCoverRule.cover(position, timeout: Double(appLock.timeout.rawValue), backgroundedAt: backgroundedAt)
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
        guard ready, let keeper, let vault else { return apply() }
        let state = makeState(source: vault.pushSnapshotSource(), open: isOpen, previews: chosen)
        if Self.rank(chosen) < Self.rank(before) {
            keeper.narrow(state) { [weak self] in
                Task { @MainActor in
                    // A narrow that had to erase the open part made the captures held void.
                    self?.dropVoidHolds()
                    apply()
                }
            }
        } else {
            keeper.apply(state, learned: false)
            apply()
        }
    }
}

/// A background task around each coordinated section (IOS-PLAN §6.9: "the app holds a background task around each one"). Begun
/// from whichever thread asks for the work (the main thread is waited for, briefly), ended from the work's own thread. When the system
/// is about to suspend the app first, the expiration handler ends the task (once), so that the app is not killed for holding it.
final class BackgroundSection: PushSnapshotSection, @unchecked Sendable {
    private let lock = NSLock()
    private var live: Set<Int> = []

    func begin() -> Int? {
        if Thread.isMainThread { return MainActor.assumeIsolated { beginOnMain() } }
        return DispatchQueue.main.sync { MainActor.assumeIsolated { beginOnMain() } }
    }

    @MainActor private func beginOnMain() -> Int? {
        let box = TaskBox()
        let id = UIApplication.shared.beginBackgroundTask(withName: "push-snapshot") { [weak self] in
            // Called on the main thread.
            guard let self else { return }
            MainActor.assumeIsolated { self.finish(box.raw) }
        }
        guard id != .invalid else { return nil }
        box.raw = id.rawValue
        lock.withLock { _ = live.insert(id.rawValue) }
        return id.rawValue
    }

    func end(_ token: Int) {
        DispatchQueue.main.async { [self] in MainActor.assumeIsolated { finish(token) } }
    }

    /// Ends the task once, whichever of the work's end and the expiration comes first.
    @MainActor private func finish(_ token: Int) {
        guard lock.withLock({ live.remove(token) != nil }) else { return }
        UIApplication.shared.endBackgroundTask(UIBackgroundTaskIdentifier(rawValue: token))
    }

    /// The task's id, known only once it has begun, for its expiration handler.
    private final class TaskBox: @unchecked Sendable {
        var raw = 0
    }
}

/// What is still to be learned, and whether a re-read of the status was asked for it since (one re-read per drop: a write that
/// reaches the open part gives the next drop its re-read again).
struct LearnTracker {
    var needs = false
    var tried = false

    /// A learned write ended with [result]; whether the status is to be read again.
    mutating func learned(_ result: ApplyOutcome) -> Bool {
        needs = AppPushSnapshot.stillLearning(after: result)
        switch result {
        case .wroteOpen:
            tried = false
            return false
        case .dropped:
            guard !tried else { return false }
            tried = true
            return true
        case .noOpen, .failed, .skipped:
            return false
        }
    }

    /// The state came with no capture: one re-read, until a write has reached the open part.
    mutating func noCapture() -> Bool {
        guard !tried else { return false }
        tried = true
        return true
    }
}

/// How many times the push snapshot asked for the vault's status to be read again (a dropped write). The root watches it and asks
/// the phase reader, so the phase has the one reader it has.
@MainActor @Observable
final class PushRereadRequests {
    var count = 0
}
