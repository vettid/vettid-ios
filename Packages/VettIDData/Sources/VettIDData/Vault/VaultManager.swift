import Foundation
import Observation
import VettIDAltChan
import VettIDAttestation
import VettIDCrypto
import VettIDKeys
import VettIDVault

/// This device's session with the vault: the device (keys, state, mailbox), its typed client and the alternate
/// channel.
struct VaultSession: Sendable {
    let identity: IdentitySet // the device identity (IOS-PLAN 0.1.38 §4.9) whose keys and state this is
    let device: VaultDevice
    let api: VaultApi
    let alt: AltChannelFlow
}

/// The app's vault on this device: the member API signed by the app key (no sign-in, VAULT-MESSAGING §11.12), the
/// device keys behind their protocols, the device state and the account record in the encrypted file store, the vault
/// client and the alternate channel. Implements the repositories the features use; nothing in a feature touches
/// transport or crypto. One instance per process, on the main actor; the work it waits for runs off it.
///
/// The slices so far (IOS-PLAN §8): onboarding (I1.6), the unlock and the member's lock (I1.7a), Settings (I1.8), the
/// connections and messages (I2.1, I2.2), the feed, the approvals and History (I2.3), fed this manager's events; a vault
/// being deleted (IOS-PLAN §4.2). Every other operation keeps its protocol default until the row that brings it.
/// Mirrors vettid-android `VaultManager`.
@MainActor
@Observable
public final class VaultManager: AccountRepository, VaultRepository, CredentialRepository {
    // AccountRepository. ``phase`` reads ``AppPhase/deleting`` over the phase set while a vault is being deleted.
    public internal(set) var phase: AppPhase {
        get { deletion != nil ? .deleting : storedPhase }
        set { storedPhase = newValue }
    }
    var storedPhase: AppPhase = .starting {
        didSet {
            let phase = storedPhase
            phaseChanges += 1
            openOrClose(phase, was: oldValue)
            if phase != oldValue, OwnProfileStep.onPhase(phase) == .forget { forgetOwnProfile() } // IOS-PLAN §4.7
            // IOS-PLAN §4.4 (1): the root screen ends with the lock (``lock()``), "Try again", and when nothing is set up
            // any more (a sign-out, a wipe, a deletion); not in between, so that a refusal during an unlock that includes
            // the daily check still shows it.
            if phase == .signedOut {
                credentialRequired = false
                credentialRequiredResend = nil
            }
        }
    }
    public internal(set) var account: AccountInfo?
    @ObservationIgnored let ownAccount = OwnAccount() // memory only (IOS-PLAN §4.7)
    public internal(set) var servicePaused = false
    /// (IOS-PLAN §4.4 (1)) The vault answered `credential_required`: the root screen "This phone can't use your vault".
    public internal(set) var credentialRequired = false
    /// What "Try again" sends again (``credentialRequiredTryAgain()``): the ``Resend`` of the request that raised it.
    @ObservationIgnored var credentialRequiredResend: Resend?
    /// When the device last dropped an authenticated message for its time (expired, or from the future): a wrong clock on
    /// this phone is the likely cause of a request that then gets no answer (``noted(_:since:resend:)``).
    @ObservationIgnored var timeDropAt: Date?
    /// The Apple push registration (VAULT-MESSAGING §14.1), set by the app at launch: told when the vault opens and when the
    /// vault asks for a token. Memory only.
    @ObservationIgnored public var push: PushRegistrar?
    /// The push snapshot's hooks (``PushSnapshotHooks``), set by the app at launch.
    @ObservationIgnored public let pushHooks = PushSnapshotHooks()
    public let apiOrigin: String
    /// DevStack hints come with the dev stack's helpers (I1.3).
    public var devHint: String? { nil }

    // VaultRepository.
    public internal(set) var usesPhoneSecret = false
    public internal(set) var recoveryOffered = true
    /// The relay kept refusing this phone's messages to the vault while it was open (``RefusalWatch``).
    public internal(set) var refusedByVault = false
    /// (iPhone, IOS-PLAN §6.3 item 5) The earlier-secret step opened the vault: a new phone secret is asked for at once
    /// (the shell's prompt), until one is made or the member dismisses the prompt. The History entry comes with History.
    public internal(set) var renewSecretSuggested = false
    /// (STAGING-TIME-SCALE §5.2) The vault's time scale as this phone last learnt it (``LocalAccount/timeScale``).
    public internal(set) var timeScale: UInt64 = 1

    // CredentialRepository.
    public internal(set) var alarm: CredentialAlarm? {
        // Any change (an event, a resolution, a read) is newer than a read still on its way (``refreshAlarm(_:)``).
        didSet { alarmGeneration += 1 }
    }
    @ObservationIgnored var alarmGeneration = 0
    public internal(set) var credentialKeyChange: CredentialKeyChange? // VaultManager+Events.followCredentialKeys
    /// Until when the unlock window is open (§3.5.3), as this app opened it.
    public internal(set) var unlockWindow: Date?
    /// (IOS-PLAN §4.2) The vault being deleted, and the one-time notice on "no vault" after it.
    public internal(set) var deletion: VaultDeletion?
    public internal(set) var vaultDeletedNotice = false
    /// (IOS-PLAN §4.3) The unconfirmed move from the device's release records (``readMoveMarker()``).
    public internal(set) var unconfirmedMove: UnconfirmedMove?
    @ObservationIgnored var deletionWatch: DeletionWatch?
    /// This phone's own `vault.delete` on its way, and whether `device.unlinked{vault_deleted}` came meanwhile.
    @ObservationIgnored var ownDelete: OwnDelete?

    @ObservationIgnored let config: VaultManagerConfig
    @ObservationIgnored let record: AccountRecord
    @ObservationIgnored let member: MemberApiClient
    @ObservationIgnored let phoneSecrets: PhoneSecrets
    @ObservationIgnored let memberVault = MemberVaultID()
    @ObservationIgnored let timeScaleCell = TimeScaleCell()
    @ObservationIgnored var session: VaultSession?
    @ObservationIgnored private var opening: Task<VaultSession, any Error>?
    /// The provisional vault's confirmation on its way (``confirmProvisional(_:backup:onStep:)``), which every caller in
    /// the same session shares, until a lock.
    @ObservationIgnored var confirming: Confirming?
    /// How many callers joined a confirmation on its way rather than sending their own (for the tests).
    @ObservationIgnored var confirmationsJoined = 0
    /// Bumped whenever the session is dropped: a session opened before is not kept.
    @ObservationIgnored var sessionGeneration = 0
    /// Bumped by every change of ``phase``: a refresh that started before one does not overwrite it.
    @ObservationIgnored private var phaseChanges = 0
    /// The phase went from ``AppPhase/unlocked`` to ``AppPhase/unreachable(_:longUnreachable:)`` only: the opening goes on
    /// (the feed and its mark kept) if the vault is open again next.
    @ObservationIgnored var openingPaused = false

    // The member's lock (VAULT-LOCK as vettid-android implements it) and what follows the vault's events.
    @ObservationIgnored let lockPorts: ManagerLockPorts
    @ObservationIgnored let lockGuard: LockGuard
    @ObservationIgnored let locking: LockSequence
    @ObservationIgnored let lockNotices = LockNotices()
    /// Bumped by this phone's lock (``beginLock``), by a lock that ends a paused opening (``endPausedOpening()``) and by the
    /// deletion's close (``closeForDeleting``). Work that began before a bump publishes nothing open after it: a status read
    /// (``refresh()``: only a Locked answer is published), an unlock's last steps, a recovery's or an enrollment's end, and a
    /// failure's `credential_required` handling (``VaultManager+Failures``).
    @ObservationIgnored var lockGeneration = 0
    #if DEBUG
    /// The opening's time the last unlock passed to its confirmation (``confirmAfterUnlock(_:openedAt:)``); tests read it.
    @ObservationIgnored var lastConfirmOpenedAt: Date?
    #endif
    /// The locks this phone heard of (``LocksHeard``): the newest `vault.locking`'s `ts` on the vault's clock (also one
    /// dropped as another opening's: it is still a lock), and each probe that found the vault locked. A status read, or an
    /// unlock's last steps, that began before one does not open the vault after it (``refresh()``, ``didOpen``). A
    /// `vault.locking` is judged by its time, so a mailbox's old locks, or one delivered again, collected during a read do
    /// not count; a probe's always does, and so does one naming the current opening (release L). (Accepted gap) One naming
    /// the new opening heard between its result and ``didOpen``'s capture is in that baseline, so it is judged by time.
    @ObservationIgnored var locksHeard = LocksHeard()

    /// Bumped by each event that has the phase read again (`device.unlinked`, not a replacement): an unlock it reached
    /// on its way reads the phase again rather than publish its own (chosen; not in the spec).
    @ObservationIgnored var rereads = 0
    @ObservationIgnored private(set) var holder: HolderWatch?
    @ObservationIgnored private(set) var refusals: RefusalWatch?
    /// The daily owner check (VAULT-MESSAGING §3.6): its state, the check, the interval and the hold.
    @ObservationIgnored public let ownerChecks: OwnerCheckManager
    /// The account's names (VAULT-MESSAGING §10.8): the name change counts as an owner check (§3.6.4).
    @ObservationIgnored public let profiles: ProfileManager
    /// Connections, invitations and connection requests (VAULT-MESSAGING §6.4, §10.4), kept in their encrypted file.
    @ObservationIgnored public let connections: ConnectionsManager
    /// Messages with connections (VAULT-MESSAGING §10.5, §10.5.2), in memory only.
    @ObservationIgnored public let messages: MessagesManager
    /// Photo attachments (§10.5.1), the member's items and tags (§10.7, §10.8, ``VaultManager+Items``): in memory only,
    /// cleared whenever the vault is not open, held or due, and at a wipe.
    @ObservationIgnored public let attachments: AttachmentManager
    @ObservationIgnored public private(set) lazy var items: ItemsManager = Self.itemsManager(self)
    @ObservationIgnored public private(set) lazy var sharing: SharingManager = Self.sharingManager(self)
    /// The feed, the approvals, History and its export (VAULT-MESSAGING §10.9, §10.12, §10.13; ``VaultManager+Activity``).
    @ObservationIgnored public let feed: FeedManager
    @ObservationIgnored public let approvals: ApprovalsManager
    @ObservationIgnored public let history: HistoryManager
    @ObservationIgnored public let historyExport: HistoryExportManager
    /// The member's votes (VAULT-MESSAGING 0.81.3 §10.19, IOS-PLAN §4.16; ``VaultManager+Votes``), in memory only.
    @ObservationIgnored public private(set) lazy var votes: VotesManager = Self.votesManager(self)
    @ObservationIgnored public private(set) lazy var devices: DevicesManager = Self.devicesManager(self) // §10.3, memory only
    @ObservationIgnored public private(set) lazy var pairing: PairingManager = Self.pairingManager(self) // §6.7, §10.3, with devices
    /// How an agent may use its items (VAULT-MESSAGING §10.11, ANDROID-PLAN 0.1.137 AA7; ``VaultManager+ItemWays``), in memory only.
    @ObservationIgnored public private(set) lazy var itemWays: ItemWaysManager = Self.itemWaysManager(self)
    /// The canary manifest installed out of band (VAULT-RELEASES §10.1 step 9, VAULT-MESSAGING §11.10.1): used by the alternate channel instead of the published manifest only while it is newer.
    @ObservationIgnored public let canary: CanaryManifestManager
    /// (IOS-PLAN §6.9, ANDROID-PLAN 0.1.124) The record of this phone's last verification of the enclave its vault runs on,
    /// for Settings → Attestation; nil when there is none yet.
    public private(set) var enclaveRecord: EnclaveRecord?
    @ObservationIgnored let enclaveRecords: EnclaveRecordStore
    /// The proactive release update (RELEASE-UPDATES §2): the offer and the one-step update.
    @ObservationIgnored public let releaseUpdate: ReleaseUpdateManager
    /// The `pin.change` the member started and whose answer has not confirmed it: a retry reuses its next-epoch record
    /// (IOS-PLAN §6.3 item 2). In memory only.
    @ObservationIgnored var pinChangeOperation: String?
    /// The `vault.secret.renew` the member started and whose answer has not confirmed it: a retry reuses its next-epoch
    /// record (IOS-PLAN §6.3 item 2). In memory only.
    @ObservationIgnored var renewOperation: String?
    /// A `vault.delete` of this process that got no answer, in memory only: a vault listed after its deadline means that it
    /// never will delete itself (``checkVaultDeleted()``); `{vault: null}` decides nothing.
    @ObservationIgnored var deleteUnanswered: UnansweredDelete?
    /// TEST ONLY: replaces making the record of a confirmed `pin.change` current (a write that fails).
    @ObservationIgnored var confirmPinChangeOverride: (@MainActor (String) throws -> Void)?
    /// (§11.14.9 step 5) Which PIN the unlock asks for while a PIN change is unresolved.
    public internal(set) var unlockPinStep: UnlockPinStep = .pin
    /// The unresolved change's request, to send again as the same request. In memory only, never on disk.
    @ObservationIgnored var heldChange: HeldRequest?
    /// The decision running now, and the next one after a pause.
    @ObservationIgnored var deciding: Task<Void, Never>?
    @ObservationIgnored var recheck: Task<Void, Never>?
    /// The previous PIN was answered `device_secret`: the unlock asks for the new one.
    @ObservationIgnored var newPinAsked = false
    /// A change of PIN or password is on its way in this process (its first send and resends): not decided meanwhile.
    @ObservationIgnored var sendingChange = false
    /// Bumped by a wipe or a forget: a decision that began before acts on nothing.
    @ObservationIgnored var changeGeneration = 0
    /// The change screen waiting for the decision, if any: the shell's notice leaves the decision to it.
    @ObservationIgnored weak var changeCheckWaiter: AnyObject?
    /// The wipe of this phone (nil: this build cannot wipe), and what it resets in memory besides the manager's own.
    @ObservationIgnored let wiper: LocalWipe?
    @ObservationIgnored var wipeHooks: [@MainActor () async -> Void] = []
    /// The old vault's device, detached by a wipe and kept until it is forgotten (a retried wipe too).
    @ObservationIgnored var wipeDevice: VaultDevice?
    /// Every device a session of this manager held, weakly: a session closed (a lock, a deletion) may leave a request on
    /// its way whose end still saves the device state. A wipe or a forget forgets them all (``forgetEveryDevice()``).
    @ObservationIgnored let devicesMade = MadeDevices()
    /// Set by ``halt()``: the process is going away, and nothing more is started.
    @ObservationIgnored var halted = false
    /// A wipe's marker left at the start was looked at (once, after the first-run cleanup).
    @ObservationIgnored private var wipeResumed = false
    /// The reads of every list (``refreshListsQuietly()``) begun, and the last one, which the end of a hold waits for.
    @ObservationIgnored var listsReads = 0
    @ObservationIgnored var listsRead: Task<Void, Never>?
    /// A passed check (not the unlock's) ended the held or due state, and the first read of `pending.list` begun after it
    /// (its stamp at least ``asksFrom``) has not answered yet: then the asks still waiting are notified (``openAsksRead(_:)``). Dropped by
    /// a hold or a lock; in memory only.
    @ObservationIgnored var asksToNotify = false
    @ObservationIgnored var asksFrom = Int.max
    @ObservationIgnored var retiredRemoved = false // the files of VaultFiles.retired are gone (removeRetiredFiles)
    @ObservationIgnored let moveFlags = MoveFlags() // the move to another phone, and the rotate offer (VaultManager+MoveState)
    /// The tasks that follow the open session's events and refusals.
    @ObservationIgnored var observers: [Task<Void, Never>] = []
    /// Bumped by every return to the foreground: a background task that began before one does not stop the collection.
    @ObservationIgnored var foregrounds = 0
    /// The app left the foreground and its background work stopped the collection.
    @ObservationIgnored var backgrounded = false // false at launch: matters once the app launches in the background (phase P)
    /// In the background, or in one a call holds (``heldBackground``): nothing is read that nobody asked for, and a session that is
    /// opened collects only for the call.
    var inBackground: Bool { backgrounded || heldBackground != nil }
    /// Whether something that lives past the foreground (a live call, ``holdCollection(_:)``) needs the collection to go on.
    @ObservationIgnored var collectionHeld: (@MainActor () -> Bool)?
    /// The ``foregrounds`` count of a leaving of the foreground that was finished but for the collection's stop, which a hold kept
    /// running (``onBackground(budget:began:)``); nil when none waits.
    @ObservationIgnored var heldBackground: Int? {
        didSet {
            heldFlag.set(heldBackground != nil)
            // The cap of held events counts afresh at the next hold.
            if heldBackground == nil { session?.device.holdEnded() }
        }
    }
    /// ``heldBackground``'s state for the device's thread: the events it holds back (``VaultDevice/holdEvents(_:)``).
    @ObservationIgnored let heldFlag = HeldFlag()
    /// Events that were not handled while a call held the collection in the background (``heldBackground``): the lists are read
    /// again when the app is back in the foreground (``onForeground()``).
    @ObservationIgnored var eventsMissedWhileHeld = false
    /// ``onBackground(budget:began:)`` is doing its work (a hold decided at its start waits for it to end).
    @ObservationIgnored var backgroundWorks = 0
    /// The ``foregrounds`` count of the latest leaving of the foreground, and of the one whose time ran out (``backgroundExpired()``).
    @ObservationIgnored var leaving: (began: Int, expired: Bool)?
    /// The leaving of the foreground in hand has been counted in ``moveFlags`` (a held background counts when it begins).
    @ObservationIgnored var backgroundCounted = false
    /// The vault's time at the foreground's read of the lists, and until when (the phone's clock) the events older than it are
    /// dropped when they come back: the read covers them (``supersededByReread(_:)``).
    @ObservationIgnored var listMarks: [ReReadList: (vault: Date, until: Date)] = [:]
    /// The `ts` of the newest alarm event applied (or the earliest a read made one stale): an older one, redelivered late, is dropped.
    @ObservationIgnored var alarmEventAt: Date?
    /// The events a held background did not handle, in arrival order, in memory only (IOS-PLAN §6.9): replayed through
    /// ``onEvent(_:)`` when the app is back in the foreground, and cleared with anything that ends the open vault.
    @ObservationIgnored var heldEvents: [VaultMessage] = []
    /// More arrived than ``VaultManager/maxHeldEvents``: the oldest were dropped, so the foreground reads the state again instead.
    @ObservationIgnored var heldEventsOverflowed = false
    /// The relay connection came back while held: the owner check's read waits for the foreground.
    @ObservationIgnored var reconnectedWhileHeld = false
    /// ``finishBackground()`` is stopping the collection: the held events are kept for the foreground.
    @ObservationIgnored var finishingBackground = false

    public init(config: VaultManagerConfig) {
        self.config = config
        apiOrigin = config.apiOrigin
        record = AccountRecord(store: config.file(VaultFiles.account))
        let ref = ManagerRef()
        let gate = config.attestStartOver
        let scale = timeScaleCell
        let policy = config.trust.timeScales
        record.onChange = { a in
            gate?.set(a.noVaultHoldsAttestKey)
            // A stored scale this build does not accept is real time: no writer can shorten a wait in a Release build.
            let s = policy.accepts(a.timeScale) ? a.timeScale : 1
            scale.set(s)
            if ref.manager?.timeScale != s { ref.manager?.timeScale = s }
            ref.manager?.recordChanged(a)
        }
        let ids = memberVault
        member = MemberApiClient(
            apiBase: config.apiOrigin, manifestURL: config.manifestURL, transport: config.transport,
            auth: .appKey(StoredAppKeySigner(store: config.keys.appKeys), vaultID: { ids.current })
        )
        phoneSecrets = PhoneSecrets(keys: config.keys.phone, store: config.file(VaultFiles.phoneSecrets), now: config.now,
            timeScale: { scale.value }, writeFails: config.phoneSecretsWriteFails
        )
        (canary, enclaveRecords) = (Self.canaryManifests(config, member, ref), Self.enclaveRecordStore(config, ref))
        releaseUpdate = Self.releaseUpdateManager(ref)
        let timing = config.lockTiming
        let rec = record
        let lockFile = LockRecordFile(
            file: config.file(VaultFiles.lock),
            // During a wipe, and after one that did not finish, a missing lock file is no lock: nothing is left to lock.
            inUse: { rec.value.lockFileInUse && !rec.closed },
            onFirstSave: { _ = try? rec.update(since: rec.generation) { $0.lockFileInUse = true } },
            now: config.now
        )
        lockPorts = ManagerLockPorts(timing: timing)
        lockGuard = LockGuard(ports: lockPorts, now: config.now, sleep: timing.sleep) { attempt in
            LockKeeper(
                store: lockFile, attempt: attempt, now: config.now, backoff: timing.backoff, relayMargin: timing.relayMargin,
                sleep: timing.sleep, onOpenedAgain: { ref.manager?.forgetUnlockID($0) }
            )
        }
        locking = LockSequence(sleep: timing.sleep)
        ownerChecks = Self.ownerCheckManager(config, ref, rec, scale)
        profiles = Self.profiles(ref, checks: ownerChecks, record: rec)
        connections = Self.connectionsManager(config, ref)
        (messages, attachments) = Self.messageManagers(ref, connections)
        (feed, approvals, history, historyExport) = Self.activityManagers(config, ref, connections, ownerChecks)
        wiper = config.wipeTargets.map { LocalWipe(targets: $0, hooks: [{ await ref.manager?.runWipeHooks() }]) }
        ref.manager = self
        lockPorts.manager = self
        holder = HolderWatch { [weak self] in await self?.wipeReplacedPhone() }
        refusals = RefusalWatch { [weak self] in self?.refusedOnRelay() }
    }

    /// The daily owner check over the open session, kept in its encrypted file; [scale] the vault's time scale.
    private static func ownerCheckManager(
        _ config: VaultManagerConfig, _ ref: ManagerRef, _ rec: AccountRecord, _ scale: TimeScaleCell
    ) -> OwnerCheckManager {
        let checkFile = config.file(VaultFiles.ownerCheck)
        return OwnerCheckManager(
            ops: {
                guard let m = ref.manager else { throw VaultFailure(.other, code: "session_dropped") }
                // The record the session was opened for: a status answered after a reset is not stored.
                let since = rec.generation
                return VaultOwnerCheckOps(
                    api: try m.openApi(try await m.openSession()), gate: Self.pinGate(ref),
                    around: { read in try await Self.hearing(ref, read, since: since) }
                )
            },
            load: { try checkFile.load() },
            // Nothing is written while a wipe runs or after one that did not finish.
            persist: { b in
                guard !rec.closed else { return }
                if b.isEmpty { try checkFile.clear() } else { try checkFile.save(b) }
            },
            // §3.6.3: nothing held back is replayed as events; the lists are read again (as vettid-android).
            onPassed: { ref.manager?.refreshListsQuietly() },
            onRecoveryStatus: { r, since in ref.manager?.noteRecoveryStatus(r, since: since) },
            now: config.now,
            mark: { rec.generation },
            sleep: config.ownerCheckSleep ?? config.lockTiming.sleep, timeScale: { scale.value },
            notes: Self.failureNotes(ref),
            // (VAULT-MESSAGING 0.73.0 §3.6.5) The member API's word on the vault, and the lock it finds.
            memberState: { try? await ref.manager?.vaultStatus()?.state }, onFoundLocked: { ref.manager?.lockedByProbe() }
        )
    }

    /// The last enclave verification's record in its encrypted file; the manager's ``enclaveRecord`` follows it, read when
    /// the change is taken in, so that a change told before a wipe never brings back a record the wipe erased.
    private static func enclaveRecordStore(_ config: VaultManagerConfig, _ ref: ManagerRef) -> EnclaveRecordStore {
        let records = EnclaveRecordStore(file: config.file(VaultFiles.enclaveRecord))
        records.onChange { [weak records] in Task { @MainActor in ref.manager?.enclaveRecord = records?.record } }
        return records
    }

    /// The canary manifest in its encrypted file, checked against the serial this phone used and the published manifest.
    private static func canaryManifests(_ config: VaultManagerConfig, _ api: MemberApiClient, _ ref: ManagerRef) -> CanaryManifestManager {
        CanaryManifestManager(
            store: CanaryManifestStore(file: config.file(VaultFiles.canary)), trust: config.trust,
            seen: { try await ref.manager?.manifestSerialUsed() ?? 0 },
            published: { try await api.manifest() }
        )
    }

    /// The relay kept refusing this phone's messages to the vault (``RefusalWatch``): the unlock screen, which says so.
    private func refusedOnRelay() {
        phase = .locked
        refusedByVault = true
    }

    // MARK: - Local state

    /// The first-run cleanup, then the account record (IOS-PLAN §6.1: nothing is read before the cleanup ran).
    func prepared(reads: LocalFileReads = LocalFileReads()) throws {
        try config.prepare()
        resumePendingWipe()
        removeRetiredFiles()
        try record.refuseWhileClosed()
        try record.load(read: reads.record)
        ownerChecks.loadIfNeeded()
        canary.loadIfNeeded(read: reads.canary)
        if enclaveRecords.needsLoad {
            let store = enclaveRecords
            Task.detached { store.load() }
        }
        memberVault.set(recorded: record.value.vaultID)
        if account == nil { publishAccount() }
        if !moveFlags.book.lockResumed {
            moveFlags.book.lockResumed = true
            // A lock that was pending when the process ended: locked from the start, and tried again at once.
            lockGuard.keeper.resume()
            resumeLockNotices()
        }
        resumeMoveState()
    }

    /// At the start, right after the first-run cleanup and before anything reads local files: a wipe a crash interrupted
    /// is finished; one that still cannot finish shuts the record until a wipe completes. Once per process.
    public func resumePendingWipe() {
        guard !wipeResumed, let wiper else { return }
        wipeResumed = true
        guard wiper.pending else { return }
        wiper.resumeIfPending()
        ownerChecks.clear()
        if wiper.pending { record.markEraseFailed() }
    }

    /// Protected data became available: what could not be read before (the owner check kept on the phone) is read now.
    public func reloadLocalState() { try? prepared() }

    /// A record of its own (a redeem, or none after "that is not my account").
    func resetRecord(_ a: LocalAccount, carryRule: Bool = false) throws {
        // IOS-PLAN 0.1.38 §4.9: only a new recovery's registration ([carryRule]) keeps the identities of a phone that could not
        // tell through its record; they are cleared with the completed pairing or when the vault is gone, in a save of their own.
        var a = a
        if carryRule { (a.activeIdentity, a.couldNotTell) = (record.value.activeIdentity, record.value.couldNotTell) }
        try record.reset(a)
        memberVault.set(recorded: a.vaultID)
        forgetOwnProfile() // another record: nothing of the one before (IOS-PLAN §4.7)
        recoveryOffered = ReleasePath.recoveryOffered(a.capabilities)
    }

    // MARK: - Session

    /// The session, opened once: the device keys (made when missing), the device restored from its state or created
    /// (registering its mailbox at the relay), and its collector started.
    func openSession() async throws -> VaultSession {
        if let session = session ?? takeBackTransferSession(), session.identity == record.value.activeIdentity { return session }
        if session != nil { try await dropSession(forget: false) } // a session of another identity than the record's is stale
        if let opening { return try await join(opening) }
        guard !halted else { throw VaultFailure(.other, code: "halted") }
        try prepared()
        try refuseWhileDeleting()
        let c = config
        let member = member
        let stores = SessionStores(canary: canary.store, records: enclaveRecords.sink())
        let generation = sessionGeneration
        // §11.14.9 "A lost answer": checked again under the credential lock, where a change that began after an
        // operation's own check is seen.
        let gate: @Sendable (Bool) async throws -> Void = { [weak self] carriesPin in
            try await self?.credentialGate(carriesPin: carriesPin)
        }
        let identity = record.value.activeIdentity // (more than one identity: which App Attest keys)
        let two = identity != .first || record.value.couldNotTell != nil
        let task = Task { try await Self.makeSession(c, member, stores, gate: gate, identity: (identity, two)) }
        opening = task
        defer { opening = nil }
        let s = try await task.value
        if let session { return session }
        // Dropped while it was being opened: not kept (its state may be forgotten already).
        guard generation == sessionGeneration else { throw VaultFailure(.other, code: "session_dropped") }
        session = s
        devicesMade.add(s.device)
        memberVault.set(device: s.device)
        attachPushSnapshot(s.device)
        // A phone registered for a recovery holds the key the vault bound at the register (IOS-PLAN §6.2).
        config.attestStartOver?.set(recovering: s.device.recovering)
        // Every flush of the outbox, whoever starts it (the device's start, a quota backoff's end, a fresh token for held
        // entries, the manager), and every reply the device queues while handling a vault message, asks the lock gate before
        // each entry: nothing but the lock, and a pending `call.end`, while a lock is pending (ANDROID-PLAN "While pending").
        // Only then: in "opened again" (``LockKeeper/openedAgain``, the lock already ended) the phone's replies go as before,
        // and so does the flush's `credential.ack` (only the version). None carries member data, and holding them until an
        // unlock here would let the tokens run towards expiry and hold the vault's rekeys on the `hs.confirm`.
        s.device.setFlushGate { @MainActor [weak self] in self.map { !$0.lockGuard.pending } ?? false }
        // In the background nothing starts the collection again (a lock's retry opens the session): the return to the
        // foreground does (IOS-PLAN §6.6).
        startUnlessBackground(s.device)
        beginOpeningAgain(s.device)
        observe(s)
        // A start or a reconnection: a change whose answer was lost is decided first (§11.14.9 step 2).
        kickChangeCheck()
        return s
    }

    private nonisolated static func makeSession(
        _ c: VaultManagerConfig, _ member: MemberApiClient, _ stores: SessionStores,
        gate: @escaping @Sendable (Bool) async throws -> Void,
        identity: (set: IdentitySet, twoIdentities: Bool)
    ) async throws -> VaultSession {
        let (identity, twoIdentities) = identity
        try Task.checkCancellation() // a wipe cancels an opening: nothing more is made or written
        let keys = DeviceKeys(wrapper: SeedWrapper(source: c.keys.seedWrap), store: c.keys.wrapped)
        for slot in KeySlot.slots(of: identity) where try !keys.has(slot) {
            try Task.checkCancellation()
            try keys.generate(slot)
        }
        // The App Attest keys the vault bound to this identity are in use (IOS-PLAN 0.1.38 §4.9); the app key K is the same.
        if twoIdentities { try c.attester.use(identity: identity.rawValue) } else { try? c.attester.use(identity: 0) }
        let secrets = DeviceSecrets(
            identity: try keys.ed25519(KeySlot.identity.of(identity)), kem: try keys.kem(KeySlot.kem.of(identity)),
            relay: try keys.ed25519(KeySlot.relay.of(identity)), apiKey: try c.keys.appKeys.getOrCreate().spki()
        )
        let cfg = DeviceConfig(
            name: c.deviceName, relayURL: c.relayURL, transport: c.transport,
            store: FileDeviceStateStore(file: c.file(VaultFiles.device(of: identity)), failing: c.deviceSaveFails),
            enrolledAttestation: c.enrolledAttestation, now: c.now, collectMode: c.collectMode, pollWait: c.pollWait,
            requestTimeout: c.requestTimeout, requestTimeoutOf: c.requestTimeoutOf, uptime: c.uptime
        )
        let restored = try VaultDevice.load(cfg, secrets: secrets)
        try Task.checkCancellation()
        let device = if let restored { restored } else { try await VaultDevice.create(cfg, secrets: secrets) }
        try Task.checkCancellation()
        // IOS-PLAN ID8: every vault this app holds is of release R, whose passwords are normalized to NFC (§11.14.7).
        let api = VaultApi(device: device, normalizePasswords: { true }, credentialGate: gate, changeWaitSleep: c.changeWaitSleep)
        let alt = AltChannelFlow(
            api: member, trust: c.trust, now: c.now, canary: stores.canary, verifyEnclave: c.enclaveCheck, records: stores.records
        )
        return VaultSession(identity: identity, device: device, api: api, alt: alt)
    }

    /// How long the keys of an enrollment with an unknown outcome are kept from a start-over: a provisional vault not
    /// confirmed within 24 h may be replaced (§11.3), plus an hour's margin (chosen; not in the spec).
    static let unknownEnrollmentKept: TimeInterval = 25 * 3600

    /// The refusal of a start-over (or of another vault's code) while the phone may hold a vault: kind
    /// ``FailureKind/enrollmentStarted``, code ``codeEnrollmentStarted``, and, for an unknown outcome, the seconds until
    /// the start-over becomes possible.
    func startOverRefusal(_ d: VaultDevice?) -> VaultFailure? {
        if let d, d.deviceID != nil || d.hasVault || d.vaultID != nil {
            // A move to this phone still under way has its own code, so the screens can say so.
            let code = record.value.transferStartedMs != nil ? Self.codeTransferWaiting : Self.codeEnrollmentStarted
            return VaultFailure(.enrollmentStarted, code: code)
        }
        guard let started = record.value.enrollStartedMs else { return nil }
        let left = Double(started) / 1000 + Self.unknownEnrollmentKept - config.now().timeIntervalSince1970
        guard left > 0 else { return nil }
        return VaultFailure(.enrollmentStarted, code: Self.codeEnrollmentStarted, retryAfterSeconds: Int64(left.rounded(.up)))
    }

    /// Cancels a session being opened and waits until it stopped (a wipe: nothing it writes outlives the erase); true if so.
    func cancelOpening() async -> Bool {
        guard let task = opening else { return false }
        sessionGeneration += 1
        task.cancel()
        _ = try? await task.value
        return true
    }

    /// Drops the session. [forget]: the device state goes, with fresh device keys and a new app key for the next setup
    /// (the app key is per vault, §11.12.2), and every phone key and record. Refused while the phone may hold a vault
    /// (``mayHoldVault(_:)``) unless [vaultGone]: the member API, asked again, said explicitly that it has none.
    /// [registrationOnly]: the device holds only a recovery's registration (``abandonRecovery()``), not taken for a vault.
    func dropSession(forget: Bool, vaultGone: Bool = false, registrationOnly: Bool = false) async throws {
        // IOS-PLAN 0.1.38 §4.9: never while the phone could not tell (K and every identity stay until the pairing completed), unless
        // the vault is gone: then the rule is cleared, in a save of its own, before any key is forgotten.
        if forget { try guardRule(vaultGone: vaultGone) }
        // [registrationOnly] skips the refusal only for a device with a vault id and nothing else (not pinned, not paired).
        let bare = registrationOnly && session?.device.hasVault != true && session?.device.deviceID == nil
        if forget, !vaultGone, !bare, let refusal = startOverRefusal(session?.device) { throw refusal }
        // A session still being opened is stopped and waited for, as at a wipe: no device made or written after the forget.
        if forget { _ = await cancelOpening() }
        let s = session
        session = nil
        sessionGeneration += 1
        memberVault.set(device: nil)
        stopObserving()
        guard forget else {
            s?.device.stop()
            return
        }
        if let d = s?.device { try await d.forget() }
        await forgetEveryDevice()
        try await Self.forgetKeys(config)
        try phoneSecrets.delete()
        usesPhoneSecret = false
        pinChangeOperation = nil
        renewOperation = nil
        renewSecretSuggested = false
        forgetChangeCheck()
        releaseUpdate.clear()
        forgetOwnProfile()
        unlockWindow = nil
        try record.update(since: record.generation) {
            $0.setupComplete = false
            $0.capabilities = []
            $0.timeScale = 1
            $0.activeIdentity = .first
            $0.couldNotTell = nil
            $0.couldNotTellRead = nil
        }
        // The vault is no longer this phone's: nothing to lock from here. Only once the forget succeeded: a forget that
        // failed leaves the phone holding the vault, and its pending lock with it.
        lockGuard.keeper.abandon()
    }

    /// The code of a start-over refused because the phone may hold a vault (``mayHoldVault(_:)``).
    public nonisolated static let codeEnrollmentStarted = "enrollment_started"

    /// Stops the mailbox collection (the app leaving the foreground, IOS-PLAN §6.6; the end of a test). The next
    /// operation that needs the vault starts it again.
    public func stopCollecting() {
        // Anything that stops the collection but a held background's own end (a lock, a sign-out, a dropped session) ends the open
        // vault: no event of it is replayed after.
        if !finishingBackground { clearHeldEvents() }
        ownerChecks.forgetUnlockPin()
        session?.device.stop()
        session = nil
        sessionGeneration += 1
        memberVault.set(device: nil)
        stopObserving()
    }

    // MARK: - The phase

    /// The phone's clock, in Unix ms.
    var nowMs: Int64 { Int64((config.now().timeIntervalSince1970 * 1000).rounded(.down)) }

    /// The phase, and the session it was read with (none before one is opened).
    private func evaluate() async throws -> (AppPhase, VaultSession?) {
        if record.eraseFailed {
            // "Try again" after a wipe that did not finish: it runs again, and its phase says how it ended.
            await holder?.wipeNow()
            return (phase, nil)
        }
        try await preparedOffMain()
        // IOS-PLAN §4.2: a vault being deleted, before anything else is read or opened.
        if let d = record.value.deleting { return (resumeDeleting(d), nil) }
        usesPhoneSecret = phoneSecrets.inUse
        // §11.14.9 step 5: a PIN change left unresolved by an earlier run makes the unlock ask for the previous PIN.
        refreshPinStep()
        recoveryOffered = ReleasePath.recoveryOffered(record.value.capabilities)
        let local = record.value
        // Nothing redeemed on this phone: the welcome screen.
        if local.userGuid.isEmpty && !local.transferIn { return (.signedOut, nil) }
        let s = try await openSession()
        return (try await sessionPhase(s, local), s)
    }

    /// The phase read with the open session [s].
    private func sessionPhase(_ s: VaultSession, _ local: LocalAccount) async throws -> AppPhase {
        let d = s.device
        config.attestStartOver?.set(recovering: d.recovering)
        // vault.enrolled pinned the vault: the epoch-1 secret it holds is this phone's (a crash or a lost answer
        // before the enrollment's own answer confirmed it).
        try confirmEnrolledSecret(local, d)
        let current = try await recordAfterResume(s, resumed: await resumeTransferIn(s))
        if d.deviceID == nil {
            if d.recovering { return .setup(.recovering) }
            // Enrolled, the first handshake (or the credential) not finished.
            if d.vaultID != nil { return .setup(.needsCredential) }
            // (§6.7.1, §11.14.10 rule 5) A transfer to this phone that is not finished: the device pinned to a vault whose
            // id it does not know yet (a transfer's pin), with or without a redeemed code. It waits for the old phone, is
            // being settled, or stopped on this phone untold (``VaultDevice/droppedWithoutUserGuid``, still pinned): the
            // transfer screen again, never the new vault's steps that would only be refused. Something waits for it
            // (``watchWaitingTransfer(_:)``), which may also drop one that can never complete.
            if transferWaitsHere(d) {
                await watchWaitingTransfer(d)
                if transferWaitsHere(d) { return .setup(.transferWaiting) }
            }
            // A redeemed code: enroll. The enrollment itself answers vault_exists for a vault this phone does not hold.
            return current.userGuid.isEmpty ? .signedOut : .setup(.newVault)
        }
        // (§6.7.1) A paired transfer whose take-over never ran (its device without a valid `user_guid`: a damaged record; a
        // good one was completed or failed above): never completed, never "create a credential", never an unlock with
        // another `user_guid`. Locked, and the unlock screen says this phone cannot open the vault (``userGuidUsable``).
        if current.transferStartedMs != nil, !current.movedIn { return .locked }
        return try await pairedPhase(s, current)
    }

    /// The phase of a paired phone: from the member API's status, unless a lock is pending.
    private func pairedPhase(_ s: VaultSession, _ local: LocalAccount) async throws -> AppPhase {
        let d = s.device
        let status: VaultStatus?
        let rec = record.generation
        // Taken before the status is awaited: an answer produced while an unlock ran confirms no lock (``LockKeeper``).
        let mark = lockGuard.keeper.evidenceMark
        do {
            status = try await vaultStatus()
            // The last contact, for the stuck screen: a record that cannot be written now changes nothing here.
            _ = try? record.contacted(since: rec, nowMs: nowMs)
        } catch {
            // A lock is pending and the vault cannot be reached: the unlock screen, with its notice (never the open app,
            // and not "cannot connect" either: the member has to see that the lock is not confirmed).
            if lockGuard.lockedWhatever(unlocked: nil) { return .locked }
            // The API no longer accepts this phone's app key: the unlock screen says so; only the enclave's own answer
            // erases anything.
            if let e = error as? MemberApiError, e.code == MemberApiError.unauthorized { return .locked }
            throw error
        }
        // A lock is pending: locked on this phone whatever the status says, and confirmed if it says so.
        if lockGuard.lockedWhatever(unlocked: status?.state == Self.stateUnlocked, since: mark) { return .locked }
        // The API says, explicitly, that the account has no vault: the member decides (``forgetMissingVault()``).
        guard let status else { return .unreachable(.noVault) }
        if d.recovering { return .setup(.recovering) }
        guard status.state == Self.stateUnlocked else { return .locked }
        if d.credentialVersion == nil { return .setup(.needsCredential) }
        // The open answer's own steps run once it is to be published (``refresh()``, ``openedSteps(_:)``).
        return local.setupComplete ? .unlocked : .setup(.finishing)
    }
}

// The phase read.
extension VaultManager {
    public func refresh() async throws {
        let token = await pushHooks.beforeLearning?() ?? .none
        defer {
            pushHooks.learnt?()
            pushHooks.learningEnded?(token, false)
        }
        let gen = record.generation
        let changes = phaseChanges
        let locks = lockGeneration
        let began = readStart()
        var p: AppPhase
        var session: VaultSession?
        do {
            // The session `evaluate` read with: whether the device is paired, and the open answer's steps, are its.
            (p, session) = try await guarded { try await evaluate() }
        } catch let f as VaultFailure {
            p = unreachable(f)
        }
        let paired = session?.device.deviceID != nil
        // A reset, a lock, or a newer phase set by an operation meanwhile, wins. (An unlock that a `device.unlinked`
        // reached on its way reads the phase again rather than set its own: ``rereads``.)
        // (A lock meanwhile overtakes only an open answer: Locked is right after any lock, and a lock during a paused opening
        // leaves the phase Unreachable until a read says so.)
        // A lock heard of after the read began (an event or a probe, whatever the phase) overtakes an open answer, which then
        // reads Locked (the lock is the newest word): Unlocked, and the setup steps of an open vault, as `vault.locking` itself
        // turns them. Any other answer is published as it is (never a phone left on Starting).
        func published(_ p: AppPhase) -> AppPhase? {
            let answer = lockedSince(began) && opensVault(p, paired: paired) ? AppPhase.locked : p
            return gen == record.generation && changes == phaseChanges && (locks == lockGeneration || answer == .locked)
                ? answer : nil
        }
        guard let answer = published(p) else { return }
        // The open answer's own steps, only for an answer that is published: they await, so the answer is judged again
        // after them, under the same guards (a confirmation that failed publishes its failure, as before).
        if let session, paired, answer == .unlocked || answer == .setup(.finishing) {
            do {
                try await guarded { try await openedSteps(session) }
            } catch let f as VaultFailure {
                p = unreachable(f)
            }
            // The session dropped meanwhile (a background): this read's answer is of that session, and is not published.
            // A phone still on Starting reads again in the live one (the return's own read may have ended before this), not
            // while in the background (the return reads again: nothing would be collected meanwhile); any other phase was
            // set by what came since, which reads again itself where it needs to.
            guard self.session?.device === session.device else {
                if phase == .starting, !backgrounded { try await refresh() }
                return
            }
            // A lock heard since the read began, during the steps too, is the newest word over the vault this answer opened,
            // whatever the steps returned: Locked, not "can't connect". (Judged as the read's answer is: a mailbox's old
            // `vault.locking` has expired, 60 s after it was sent, and is dropped before it is heard.)
            if lockedSince(began) { p = .locked }
            guard let after = published(p) else { return }
            phase = after
        } else {
            phase = answer
        }
    }

    /// The steps of a status read that says the paired vault is open: the owner check notes the opening, and after a
    /// restart between the credential and the confirmation (the vault still provisional, §11.3, and replaceable) the backup
    /// choice and vault.enroll.confirm are sent before anything else, by the phone whose enrollment made the vault only.
    private func openedSteps(_ s: VaultSession) async throws {
        ownerChecks.onOpened()
        let local = record.value
        if !local.enrollConfirmed, local.enrolledHere { try await confirmProvisional(s, backup: local.backupChoice) }
    }

    /// A read that failed: what the phone stores for the vault could not be read is said as that, with the way out,
    /// rather than as "cannot connect"; nothing having reached the vault service for a long time puts erase-or-recover
    /// beside "Try again".
    private func unreachable(_ f: VaultFailure) -> AppPhase {
        let kind = f.code == VaultFailures.codeKeystore ? FailureKind.localState : f.kind
        let last = [record.value.lastContactMs, record.value.lastOpenedMs].compactMap { $0 }.max()
        let long = StuckScreens.longUnreachable(kind, lastContactMs: last, nowMs: nowMs, timeScale: record.value.timeScale)
        return .unreachable(kind, longUnreachable: long)
    }
} // swiftlint:disable:this file_length
