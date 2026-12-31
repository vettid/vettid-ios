import Foundation
import VettIDAltChan
import VettIDCrypto
import VettIDRelay

/// Checks vault.enrolled's attestation document (§11.3): nonce = the app's enroll nonce, user_data over the vault
/// bundle, the enrollment's measurements (PCR0, PCR1, PCR2) and freshness at [now]. The app passes VettIDAttestation's
/// `EnclaveVerifier.verifyEnrolled` with the pinned Nitro root; throws when the document does not pass.
public typealias EnrolledAttestationCheck = @Sendable (
    _ attestation: [UInt8], _ vaultBundle: [UInt8], _ nonce: [UInt8], _ pcrs: EnrolledPCRs, _ now: Date
) throws -> Void

/// PCR0–PCR2 of the enclave an enrollment was sealed to (lowercase hex).
public struct EnrolledPCRs: Equatable, Sendable {
    public let pcr0: String
    public let pcr1: String
    public let pcr2: String
}

/// How vault.enrolled's attestation is checked (§11.3). Required, without a default: an app that forgot it would accept
/// a vault.enrolled built by anyone who knows its KEM public key.
public enum EnrolledAttestation: Sendable {
    /// The app and the dev stack: VettIDAttestation's `EnclaveVerifier.verifyEnrolled` with the pinned Nitro root.
    case verify(EnrolledAttestationCheck)
    #if DEBUG
    /// TEST ONLY (debug builds): in-process tests without an enclave.
    case skipForTests
    #endif
}

/// One owner device of a vault (VAULT-MESSAGING §6.7, §9.1, §11.3), the counterpart of vettid-vault's reference
/// `client.Device` and vettid-android `VaultDevice`.
///
/// - ``start()`` runs the collector on the device's own mailbox: every message is deduplicated by msg_id, classified
///   only by sender and recipient kid (§13.6), decrypted, applied and persisted before the relay ack (§8.3).
/// - Responses complete the request that awaits them; events go to ``events()`` and to an inbox that
///   ``awaitEvent(_:timeout:match:)`` searches first.
/// - Outgoing messages are sealed in the current epoch. A request is deposited from memory and re-sent with the same
///   inner id at most twice when it gets no answer (§8.6); only the standing tokens (``outboxTypes``) are kept in a
///   persisted outbox until the relay accepts them.
/// - Tokens are refreshed in both directions (§7.2), vault-initiated rekeys answered (§6.5) and identity rotations
///   followed (§3.4).
///
/// Persisted with the device state: the keyring, the outbox and the vault's rekeys awaiting their `hs.fin`. Not
/// persisted: an in-flight first handshake (a restart before device.paired repeats ``completeEnrollment(timeout:)``).
///
/// Concurrency: ``lock`` serializes every operation on the state across suspension points (as Android's `Mutex`);
/// ``mem`` guards the in-memory fields for the short synchronous reads and writes, never across a suspension.
public final class VaultDevice: @unchecked Sendable {
    static let typeHsInit = "hs.init"
    static let typePairRejected = "device.pair.rejected"
    /// §10.1 (0.13.0): the vault is past its owner-check deadline (§3.6.3).
    public static let codeOwnerCheckRequired = "owner_check_required"
    static let inboxMax = 500
    static let pcrHex = 96
    static let appRetries = 2
    static let openTokenTTL: TimeInterval = 600
    public static let awaitDefault: TimeInterval = 90
    static let seenRetention: TimeInterval = 16 * 86_400
    /// How long a rekey waits for its hs.fin (vettid-vault `HandshakeTTL`).
    static let handshakeTTL: TimeInterval = 16 * 86_400
    static let maxAwaiting = 8
    static let issueBefore: TimeInterval = 10 * 86_400
    static let refreshBefore: TimeInterval = 3 * 86_400

    let cfg: DeviceConfig
    let secrets: DeviceSecrets
    let st: DeviceState
    let lock = AsyncLock()
    #if DEBUG
    var beforeFinalSave: (@Sendable () async -> Void)? // TEST ONLY: before the write that ends a handling
    var beforeRespDeposit: (@Sendable () async -> Void)? // TEST ONLY: after a handling, before its hs.resp's deposit
    var beforeStartResend: (@Sendable () async -> Void)? // TEST ONLY: a start's work, before its hs.resp re-send
    var flushSeen: (@Sendable (Bool) -> Void)? // TEST ONLY: a flush reached an entry (true: it left it alone)
    var flushWaits: (@Sendable () -> Void)? // TEST ONLY: a flush waits for a running one to end
    #endif
    var flushing = false // a flush of the outbox runs (``flushOutbox()``); read and written under ``mem``
    /// Completed when the running flush ends: the flushes that wait for it wake up. Under ``mem``.
    var flushEnded: OneShot<Bool>?
    /// When a pending `credential.ack` was last tried (the device's uptime). Under ``mem``.
    var lastAckTry: TimeInterval?
    /// The ids of outbox entries being deposited now (``deliver(_:keepOnFailure:since:)``). Under ``mem``.
    var outboxInFlight: Set<String> = []
    var quotaBackoff: [String: (until: TimeInterval, last: TimeInterval)] = [:] // §8.6, VaultDevice+Quota; under ``mem``
    /// Whether an outbox entry may be deposited now (``flushMayGo(_:since:)``), or a request be sent (``requestMayGo(_:)``):
    /// the manager's lock gate, nothing but the lock while one is pending. Nil: always. Under ``mem``.
    var flushGate: (@Sendable () async -> Bool)?
    /// How the device waits out a quota backoff before its flush (TEST ONLY: replaced to run it at once).
    var quotaSleep: @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(for: .seconds($0)) }
    /// Orders the writes of the state to the store (``save()``).
    let saveOrder = NSLock()
    /// Serializes the credential operations (§3.5.3): one UTK taken, sealed and answered at a time.
    let credentialLock = AsyncLock()
    /// The changes and renews this device sent (``CredentialOps``), counted under ``credentialLock`` as each goes out:
    /// an operation that began before one went out is refused (§11.14.9 step 2). Read and written under ``mem``.
    private var secretsSentCount = 0
    /// The `allowed_after` of the last `too_soon` to a UTK resync (``CredentialOps``), on the vault's clock; in memory
    /// only. Read and written under ``mem``.
    private var utkResyncAfter: Date?
    let mem = NSLock()
    /// The push snapshot's observer, what it was last told (``setPushSnapshotObserver(_:)``) and the invalidation observer: read and
    /// written under ``pushLock``, a lock of its own, since the opening's name changes while ``mem`` is held.
    let pushLock = NSLock()
    var pushObserver: (@Sendable () -> Void)?
    var pushFingerprint: [UInt8]?
    /// Told, before the relay message is acked, of every `vault.held` and `vault.locking` collected (``setInvalidationObserver(_:)``).
    var invalidationObserver: (@Sendable () -> Bool)?
    let own: RelayClient
    var relays: [String: RelayClient] = [:]
    var keyring: Keyring
    var ini: Initiator?
    /// TEST ONLY: runs in ``sendInit(_:)`` after a failed deposit, before the handshake is dropped.
    #if DEBUG
    var initRaceHook: (@Sendable (Initiator) -> Void)?
    /// TEST ONLY: runs in ``storeFin`` once the fin is stored, with its id.
    var finStoredHook: (@Sendable (String) -> Void)?
    /// TEST ONLY: runs in ``prepareInit`` before the new handshake replaces the old one.
    var beforePrepareInitHook: (@Sendable () -> Void)?
    /// TEST ONLY: runs after a fin deposit was counted, just before it is sent.
    var finSendHook: (@Sendable () -> Void)?
    /// TEST ONLY: runs before a fin deposit is counted, after the flush chose the entry.
    var finCountHook: (@Sendable () -> Void)?
    #endif
    /// The handshake whose `hs.resp` was handled last (``VaultDevice/sendInit(_:)`` reads it). Under ``mem``.
    var answeredInit: ObjectIdentifier?
    /// Counts the handshakes started (``prepareInit``): what an after-lock closure compares to know that its handshake is still
    /// the current one (an object identity could be reused). Under ``mem``.
    var handshakeGeneration: UInt64 = 0
    /// The `hs.fin` of the handshake was refused for good (``notifyFinFailed(ifOwed:)``). Under ``mem``.
    var finFailed = false

    /// A vault rekey this device answered (`hs.resp` sent), awaiting its `hs.fin` (§6.5): the `hs.init`'s inner id, and its
    /// `hs.resp` bytes until the relay has accepted them (nil after: a redelivered `hs.init` sends them again only while
    /// they may not have arrived, §6.3, and is dropped otherwise, §6.5). Both nil in a record written before.
    struct Awaiting {
        let resp: Responder
        let createdMs: Int64
        var initID: String?
        var respBytes: [UInt8]?
        /// After a `quota_exceeded` the re-send waits (``noteRespQuota(_:)``), on ``DeviceConfig/uptime``. Memory only.
        var quotaUntil: TimeInterval = 0
        var quotaBackoff: TimeInterval = 0
        /// A deposit of its `hs.resp` was begun (``depositResp(_:_:)``): a later one is a re-send, whose refusal does not end
        /// the responder, since an earlier copy may be at the vault. True for one restored from the file. Memory only.
        var attempted = false
    }

    var awaiting: [Awaiting] = []
    /// Responders a handling added that no successful ``save()`` has written yet: their `hs.resp` is never deposited before
    /// a save holds them (§8.3). Under ``mem``.
    var unsavedResps: Set<ObjectIdentifier> = []
    /// Responders whose `hs.resp` is being deposited just now: a re-send does not overlap it. Under ``mem``.
    var respsInFlight: Set<ObjectIdentifier> = []
    /// The unlock built and not yet answered (§11.4): what its result is opened and applied with.
    var pendingUnlock: PendingUnlock?
    /// The unlock last built (its request id), the standing token's recorded expiry before it and the one its build
    /// minted (``abandonPreparedUnlock(_:)``). Read and written under ``mem``.
    var preparedUnlock: PreparedUnlock?

    struct PreparedUnlock {
        let requestID: String
        let before: Int64
        let minted: Int64
    }
    var pending: [String: OneShot<Inner>] = [:]
    var inbox: [VaultMessage] = []
    /// What the handling and the inbox remember between calls (``EventMemory``). Under ``mem``.
    var memory = EventMemory()
    var inboxWaiters: [OneShot<Bool>] = []
    let eventBroadcast = Broadcast<VaultMessage>()
    let timeDropBroadcast = Broadcast<String>()
    let ownerCheckBroadcast = Broadcast<OwnerCheckRefusal>()
    let refusalBroadcast = Broadcast<Int>(), keyBroadcast = Broadcast<CredentialKeySeen>()
    let sasBroadcast = Broadcast<String>()
    let pairingHeldBroadcast = Broadcast<Bool>()
    /// The id of the pairing `hs.fin` the relay holds for a quota (``pairingHeldByRelay``), and the value last emitted. Under ``mem``.
    var pairingHeldFin: String?
    var pairingHeldEmitted = false
    let countedBroadcast = Broadcast<String>()
    let reconnectBroadcast = Broadcast<Int>(), keysNoticeBroadcast = Broadcast<Void>(), keysProbe = KeysProbe(), replaceUndo = ReplaceUndo()
    /// How many times the collection came back (``relayReconnects()``).
    var reconnects = 0, collectCuts: (count: Int, sent: CollectSent?) = (0, nil), collectStreaming = false
    /// When the latest cut was noticed (uptime).
    var collectCutNoticed: TimeInterval?
    var isPaired: Bool
    var sas: String?
    var sasRestored = true // a saved ``DeviceState/transferSas`` is the store's until a handshake here: shown as it is
    var refusals = 0
    var collector: Task<Void, Never>?
    var collectEnded: String?
    var collectSince: (at: Date, sent: CollectSent?)?, collectLastSent: CollectSent?, collectRound = 0, collectFresh = false
    /// The collection is a long poll while a call holds the background (``collectsLongPoll(_:)``).
    var collectLongPoll = false, collectUnsure: TimeInterval = 0 // the latter: ``keysJudged(sentAt:bound:)``
    /// When the collector's last request ended (uptime).
    var collectLastEnded: TimeInterval?
    var stopped = true
    /// How many times ``stop()`` ran (``stopMark``).
    var stops = 0
    /// Set by ``forget()``: nothing is written to the store any more.
    var forgotten = false
    /// Set by ``halt()``: nothing is sent or written to the store any more, and the stored state stays as it was.
    var halted = false
    /// Set by ``quiet()``: nothing is sent to the vault any more; the store is still written.
    var quieted = false
    /// The newest `ts` of a message from the vault and the monotonic time it arrived (in memory only).
    var vaultClock: (ts: Date, at: TimeInterval)?
    /// The opening under way (``beginOpening(began:onMark:)``), in memory only: when it began on the monotonic clock, the ids
    /// of the fresh requests sent since that still wait (one leaves as it ends), and whom to tell the opening's moment on the
    /// vault's clock once one of them is answered (nil once told, and before any opening).
    var opening: Opening?

    /// An opening under way: see ``opening``.
    struct Opening {
        let began: TimeInterval
        var requests: Set<String>
        let onMark: @Sendable (Date) -> Void
    }
    /// The newest verified `ts` of a handshake message from the vault and the monotonic time it arrived (in memory only):
    /// the keys' clock reads it besides ``vaultClock`` (``keyClockLocked()``).
    var keyStamp: (ts: Date, at: TimeInterval)?
    /// The newest `ts` the vault stamped on an **answer** (in memory only): only answers settle a request (VAULT-MESSAGING
    /// 0.46.0 §11.14.9 step 1).
    var answerTs: Date?
    /// (VAULT-MESSAGING 0.56.4 §10.2 "Locks", release L) The name of the vault's current opening as this device last
    /// learned it, and the count of changes of opening (``VaultDevice/unlockID``). In memory only. Read and written
    /// under ``openingLock``.
    var openingID: String?
    var openings = 0
    let openingLock = NSLock()

    init(cfg: DeviceConfig, secrets: DeviceSecrets, st: DeviceState) throws {
        self.cfg = cfg
        self.secrets = secrets
        self.st = st
        own = RelayClient(baseURL: cfg.relayURL, key: secrets.relay, transport: cfg.transport, now: cfg.now)
        if let s = st.vault?.sessions, !s.isEmpty {
            keyring = try Keyring.import(try Base64s.decodeStd(s))
        } else {
            keyring = Keyring()
        }
        isPaired = st.deviceID != nil
        awaiting = restoreAwaiting()
    }

    /// A new device with fresh state; registers its mailbox on its relay.
    public static func create(_ cfg: DeviceConfig, secrets: DeviceSecrets) async throws -> VaultDevice {
        let d = try VaultDevice(cfg: cfg, secrets: secrets, st: DeviceState(role: cfg.role, name: cfg.name, relayURL: cfg.relayURL))
        let limits = try await d.own.register().limits
        d.mem.withLock { d.st.relayVisibilitySeconds = limits.visibilityTimeoutSeconds }
        try d.save()
        return d
    }

    /// Restores a device from its store; nil if the store is empty.
    public static func load(_ cfg: DeviceConfig, secrets: DeviceSecrets) throws -> VaultDevice? {
        guard let b = try cfg.store.load() else { return nil }
        let st: DeviceState
        do {
            st = try JSONDecoder().decode(DeviceState.self, from: Data(b))
        } catch let e as DecodingError {
            // Not a failure of the network: the file this phone keeps. Only the kind of error is kept, never the data.
            throw StoredStateUnreadable(underlying: String(describing: type(of: e)))
        }
        // Requests an earlier version kept in the outbox are dropped unsent: the member was told they failed. A credential
        // request among them stays unsettled until its `exp` (§11.14.9 step 1), as it was recorded before its send.
        let before = st.outbox.count
        st.outbox.removeAll { !outboxTypes.contains($0.type) }
        let d = try VaultDevice(cfg: cfg, secrets: secrets, st: st)
        // Saved with the next change if this write fails: the outbox in memory is already clean.
        if st.outbox.count != before { try? d.save() }
        return d
    }

    // MARK: - Observed state

    /// Every event from the vault (no responses), as it arrives.
    public func events() -> AsyncStream<VaultMessage> { eventBroadcast.stream() }

    /// The types of authenticated messages dropped for their time by this phone's clock (expired, or from the future).
    public func droppedForTime() -> AsyncStream<String> { timeDropBroadcast.stream() }

    /// The requests the vault answered `owner_check_required` (§3.6.3, 0.13.0), with the types and the answers' `ts`.
    public func ownerCheckRequired() -> AsyncStream<OwnerCheckRefusal> { ownerCheckBroadcast.stream() }

    /// Each change of ``vaultRefusals``: a new count after a refusal, 0 when the vault spoke to this device or a sealed
    /// unlock result cleared it (vettid-android's `vaultRefusals` flow).
    public func vaultRefusalCounts() -> AsyncStream<Int> { refusalBroadcast.stream() }

    /// How many changes and renews went out (``CredentialOps``; VAULT-MESSAGING 0.47.0 §11.14.9 step 2).
    public var secretsSent: Int { mem.withLock { secretsSentCount } }

    /// A change or a renew goes out now. Callers hold ``credentialLock``.
    func secretSent() { mem.withLock { secretsSentCount += 1 } }

    /// No UTK resync is sent before this instant on the vault's clock (VAULT-MESSAGING 0.52.0 §3.5.4 "Resync").
    var utkResyncAllowedAfter: Date? {
        get { mem.withLock { utkResyncAfter } }
        set { mem.withLock { utkResyncAfter = newValue } }
    }

    /// True once device.paired arrived: the session with the vault is up.
    public var paired: Bool { mem.withLock { isPaired } }
    public var vaultID: String? { mem.withLock { st.vaultID } }
    public var deviceID: String? { mem.withLock { st.deviceID } }
    public var name: String { mem.withLock { st.name } }
    /// True when the device has pinned a vault (enrolled, recovering after its unlock, or pairing).
    public var hasVault: Bool { mem.withLock { st.vault != nil } }
    /// True while this app recovers a vault (§11.11).
    public var recovering: Bool { mem.withLock { st.recovery != nil } }
    /// The SAS of the pairing handshake in progress (§6.3): set once the vault's `hs.resp` checked out.
    public var pairingSas: String? { mem.withLock { sas } }
    /// Deposits to the vault's mailbox under the vault's current token that the relay refused with `token_revoked`
    /// since the vault last spoke to this device (§7.4: a vault that removed this device denylists it). Not
    /// authenticated (the relay says so): never proof of anything.
    public var vaultRefusals: Int { mem.withLock { refusals } }
    /// The relay error code that ended the last collection, or nil while it runs or never ended.
    public var collectionEnded: String? { mem.withLock { collectEnded } }
    /// Whether the mailbox collector runs.
    public var collecting: Bool { mem.withLock { collector != nil && collectEnded == nil && !stopped } }
    /// When the collection's current relay request went out, nil while none is out.
    public var collectRequestSince: Date? { mem.withLock { collectSince?.at } }
    /// This device's relay address (§6.2).
    public var relayAddr: RelayAddr {
        RelayAddr(url: cfg.relayURL, mailbox: RelayAuth.mailboxID(secrets.relay.publicKey), pk: secrets.relay.publicKey)
    }
    /// The device's identity public key.
    public var identityKey: [UInt8] { secrets.identity.publicKey }
    public var kemKey: KemPublicKey { secrets.kem.publicKey }
    /// A copy of the alternate-channel state.
    public var altState: AltState { mem.withLock { alt() } }
    /// UTKs held (tests, diagnostics).
    public var utkCount: Int { mem.withLock { st.utks.count } }
    /// The credential version this app holds, or nil.
    public var credentialVersion: Int64? { mem.withLock { st.credential?.version } }
    /// The credential blob this app holds (§3.5.3), sent with every credential operation; nil before one.
    var credentialBlob: String? { mem.withLock { st.credential?.blob } }

    /// Starts [vaultRefusals] again (after a sealed unlock result: the enclave knows this device).
    public func clearVaultRefusals() { resetRefusals() }

    /// Sets the refusal count back to 0, and says so when it was not.
    func resetRefusals() {
        let was: Int = mem.withLock {
            defer { refusals = 0 }
            return refusals
        }
        if was != 0 { refusalBroadcast.emit(0) }
    }

    // MARK: - Helpers (callers hold ``mem`` where they touch state)

    func now() -> Date { cfg.now() }

    static func ms(_ t: Date) -> Int64 { Int64((t.timeIntervalSince1970 * 1000).rounded(.down)) }

    func relayFor(_ url: String) -> RelayClient {
        let key = url.hasSuffix("/") ? String(url.dropLast()) : url
        if key == cfg.relayURL { return own }
        return mem.withLock {
            if let r = relays[key] { return r }
            let r = RelayClient(baseURL: key, key: secrets.relay, transport: cfg.transport, now: cfg.now)
            relays[key] = r
            return r
        }
    }

    func alt() -> AltState {
        guard let s = st.alt, let o = try? StrictJson.parseObject(Array(s.utf8)), let a = try? AltState.parse(o) else { return AltState() }
        return a
    }

    func setAlt(_ a: AltState) { st.alt = a.marshal() }

    func requireVault() throws -> VaultRecord {
        guard let v = st.vault else { throw VaultStateError(message: "not paired with a vault") }
        return v
    }

    // MARK: - Persistence

    /// Writes the state (with the keyring and the awaiting rekeys) to the store. Callers hold ``lock``: what follows a deposit
    /// that ended outside it is saved through ``withLockSaving(_:)``.
    func save() throws {
        // One write at a time, in the order of the snapshots: an older snapshot must not be stored after a newer one.
        try saveOrder.withLock {
            let snap: (Data, Set<ObjectIdentifier>)? = try mem.withLock {
                if forgotten { return nil }
                if halted { throw Self.haltedError }
                if st.vault != nil {
                    st.vault?.sessions = Base64s.encodeStd(try keyring.export())
                    st.vault?.awaiting = awaiting.compactMap { a in
                        // A responder that is done (aborted) has nothing left to keep.
                        (try? a.resp.export()).map {
                            AwaitingRekey(
                                createdMs: a.createdMs, state: Base64s.encodeStd($0), initId: a.initID,
                                resp: a.respBytes.map(Base64s.encodeStd)
                            )
                        }
                    }
                }
                return (try JSONEncoder().encode(st), Set(awaiting.map { ObjectIdentifier($0.resp) }))
            }
            guard let (data, held) = snap else { return }
            try cfg.store.save(Array(data))
            // Every responder of the snapshot is in the file now.
            mem.withLock { unsavedResps.subtract(held) }
            pushStateSaved()
        }
    }

    // MARK: - Lifecycle

    /// Starts collecting from the device's mailbox and flushes the outbox; does nothing while a collection runs. A
    /// terminal relay error ends the collection (``collectionEnded``); start it again to go on.
    public func start() {
        let begin: (round: Int, mark: Int)? = mem.withLock {
            // A quieted device collects nothing again (``quiet()``): its answers could not be sent.
            if quieted { return nil }
            stopped = false
            if collector != nil, collectEnded == nil { return nil }
            collectEnded = nil
            (collectRound, collectUnsure) = (collectRound + 1, cfg.uptime()); keysProbe.reset() // begun again
            return (collectRound, stops)
        }
        guard let (round, mark) = begin else { return }
        // Never a lock-time call's (``lockTimeSend``), whoever starts it: its work asks the lock gate as any.
        let task = Task { [weak self] in
            guard let self else { return }
            await Self.$lockTimeSend.withValue(false) {
                // An hs.resp that may not have reached the relay (ungated, as a handling's), then (0.88.1) hs.confirm again
                // after 12 days, then the outbox through the lock gate; none of them after a stop since this start. Accepted
                // trade-offs: the re-send can hold up the confirmation and the flush while it waits (a `rate_limited`'s
                // retries), and a cancel between its claim and its request leaves it attempted with nothing sent, which errs
                // towards no second answer.
                let flush = Task {
                    #if DEBUG
                    await self.beforeStartResend?()
                    #endif
                    await self.resendResps(since: mark)
                    await self.tickConfirm(since: mark)
                    await self.flushOutbox(since: mark)
                }
                defer { flush.cancel() }
                do {
                    try await collector(of: round).run { m in try await self.handle(m) }
                } catch is CancellationError {
                    return
                } catch {
                    // A terminal relay error, or anything else, ends the collection; the next start() collects again.
                    collectionEnded(error, of: round)
                }
            }
        }
        // A stop() since the start above wins: the collection it would have stopped is cancelled at once.
        let cancel: Bool = mem.withLock {
            if stopped { return true }
            collector = task
            return false
        }
        if cancel { task.cancel() } else { scheduleKeysProbe() }
    }

    /// A collect round succeeded after failed ones: the relay connection is back.
    func relayCameBack() {
        let n: Int = mem.withLock {
            reconnects += 1
            return reconnects
        }
        reconnectBroadcast.emit(n)
    }

    /// Starts the collection again if it is not running (it ended, or never ran) after a ``start()``; nothing after
    /// ``stop()``. Returns whether it started one.
    @discardableResult
    public func ensureCollecting() -> Bool {
        let restart: Bool = mem.withLock { !stopped && (collector == nil || collectEnded != nil) }
        if restart { start() }
        return restart
    }

    /// Stops collecting.
    public func stop() {
        let task: Task<Void, Never>? = mem.withLock {
            stopped = true
            stops += 1
            // A request out is cut: what the relay handed it may stay leased (``collectorCuts``).
            if let out = collectSince {
                collectCuts = (collectCuts.count + 1, collectStreaming ? (cfg.uptime(), 0) : out.sent)
                collectCutNoticed = cfg.uptime()
                (collectLastEnded, collectUnsure) = (cfg.uptime(), cfg.uptime())
            }
            defer { (collector, collectSince, collectRound, collectStreaming) = (nil, nil, collectRound + 1, false) }
            return collector
        }
        (task?.cancel(), keysProbe.cancel())
    }

    /// One long-poll round (tests and background refreshes).
    public func pollOnce() async throws -> Int {
        try await MailboxCollector(source: RelayMailbox(client: own, transport: cfg.transport), wait: cfg.pollWait, uptime: cfg.uptime)
            .pollOnce { m in try await self.handle(m) }
    }

    /// The limits this device's relay advertises (RELAY-PROTOCOL §6.1; register is idempotent).
    public func relayLimits() async throws -> RelayLimits { try await registered() }

    /// A fresh inner id (a ULID by this device's clock), for a request the member may retry as the same one.
    public func newRequestID() -> String { Ulid.new(now()) }

    /// Forgets the vault and every key's state on this device (sign-out, transfer away). The device is unusable after:
    /// nothing is written to the store again, and it holds no vault. Refused on a halted device (``halt()``), whose store
    /// the next process uses.
    public func forget() async throws {
        defer { publishPairingHeld() }
        try await lock.withLock {
            try refuseHalted()
            stop()
            mem.withLock {
                forgotten = true
                handshakeGeneration &+= 1
                forgetEventMemory()
                keyring.destroy()
                ini?.abort()
                ini = nil
                for a in awaiting { a.resp.abort() }
                awaiting.removeAll()
                unsavedResps.removeAll()
                st.vault = nil
                st.outbox.removeAll()
                st.utks.removeAll()
                st.credential = nil
            }
            opened(nil)
            try cfg.store.clear()
        }
    }

    /// Halts the device of an app process that is going away: it waits for what it is sending, stops collecting, ends the
    /// requests and event waits that await an answer, aborts its handshake in flight and the rekeys awaiting their
    /// `hs.fin` (in memory), and from then on sends nothing, uploads nothing, writes nothing to the store and never clears
    /// it (``forget()`` and ``deleteMailbox()`` are refused). Unlike ``forget()``, the stored state stays as it was: the
    /// next process restores the device from it. The device is unusable after (a process that goes on loads a new one).
    public func halt() async {
        await lock.withLock {
            stop()
            let (shots, waiters): ([OneShot<Inner>], [OneShot<Bool>]) = mem.withLock {
                halted = true
                handshakeGeneration &+= 1
                ini?.abort()
                ini = nil
                for a in awaiting { a.resp.abort() }
                awaiting.removeAll()
                unsavedResps.removeAll()
                defer { inboxWaiters.removeAll() }
                return (Array(pending.values), inboxWaiters)
            }
            for s in shots { s.abort() }
            for w in waiters { w.abort() }
        }
    }

    static let haltedError = VaultStateError(message: "device halted")

    /// Throws once the device is halted (``halt()``): nothing is sent from then on.
    func refuseHalted() throws {
        if mem.withLock({ halted }) { throw Self.haltedError }
    }

    /// Quiets the device of a vault being deleted (IOS-PLAN §4.2 point 1): it stops collecting, ends the requests that
    /// await an answer (their callers throw, and nothing is sent again), and from then on deposits nothing to the vault,
    /// neither a new message nor one the outbox holds. Unlike ``halt()``, the store is still written, and ``forget()``
    /// and ``deleteMailbox()`` still work (the wipe after the deletion forgets the device). For the rest of the
    /// device's life: a session opened later uses a new device, restored from the store, which sends again.
    public func quiet() {
        stop()
        let shots: [OneShot<Inner>] = mem.withLock {
            quieted = true
            return Array(pending.values)
        }
        for s in shots { s.abort() }
    }

    static let quietedError = VaultStateError(message: "device quieted")

    /// Throws once the device is halted (``halt()``) or quieted (``quiet()``): nothing is sent to the vault from then on.
    func refuseSending() throws {
        try mem.withLock {
            if halted { throw Self.haltedError }
            if quieted { throw Self.quietedError }
        }
    }

    /// Stops collecting and deletes the device's own mailbox at its relay with everything in it (RELAY-PROTOCOL
    /// §6.10; idempotent): a replaced app erasing itself.
    public func deleteMailbox() async throws {
        try refuseHalted()
        stop()
        try await own.deleteMailbox()
    }
}

/// A request the vault answered `owner_check_required` (§3.6.3): its type, and when the vault answered (the vault's clock).
public struct OwnerCheckRefusal: Sendable, Equatable {
    public let type: String
    public let ts: Date

    public init(type: String, ts: Date) {
        self.type = type
        self.ts = ts
    }
}
