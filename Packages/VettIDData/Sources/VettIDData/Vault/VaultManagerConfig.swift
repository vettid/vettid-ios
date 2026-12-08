import Foundation
import VettIDAltChan
import VettIDAttestation
import VettIDKeys
import VettIDRelay
import VettIDVault

/// The keys behind their protocols (IOS-PLAN §6.1): the Secure Enclave and App Attest on the iPhone, software
/// keys in tests.
public struct VaultKeys: Sendable {
    /// The app key (VAULT-MESSAGING §11.12.2), which signs every member API request.
    public var appKeys: any AppKeyStore
    /// The key the device seeds are wrapped under, and where the wrapped seeds are kept.
    public var seedWrap: any SeedWrapKeySource
    public var wrapped: any WrappedKeyStore
    /// The phone keys of the unlock secret (§11.14.1 "On an iPhone").
    public var phone: any PhoneSecretSource
    /// The key of the encrypted files.
    public var files: any FileKeyHolder

    public init(
        appKeys: any AppKeyStore,
        seedWrap: any SeedWrapKeySource,
        wrapped: any WrappedKeyStore,
        phone: any PhoneSecretSource,
        files: any FileKeyHolder
    ) {
        self.appKeys = appKeys
        self.seedWrap = seedWrap
        self.wrapped = wrapped
        self.phone = phone
        self.files = files
    }
}

/// The vault manager's files in the app's data directory (`Application Support/VettID`, excluded from backups, IOS-PLAN
/// §6.1): the account record, the device state, the phone-secret records and the lock's record. Their presence refuses the first-run
/// cleanup (``FirstRunCleanup``'s `dataFiles`).
public enum VaultFiles {
    public static let account = "account"
    public static let device = "vault-device"
    public static let phoneSecrets = "phone-secrets"
    public static let lock = "lock-record"
    /// The owner check as this phone last learnt it (``OwnerCheckManager``).
    public static let ownerCheck = "owner-check"
    /// The canary manifest installed out of band (``CanaryManifestManager``). Not one of ``all(in:)``: it holds nothing
    /// of a vault, so its presence alone does not refuse the first-run cleanup (chosen; not in the spec).
    public static let canary = "canary-manifest"
    /// The last enclave verification's record (``EnclaveRecordStore``, IOS-PLAN §6.9): public material only. Not one of
    /// ``all(in:)``, for the same reason as the canary's; a wipe erases it with the data directory.
    public static let enclaveRecord = "enclave-record"
    /// The last attempt at each vote's results (VAULT-MESSAGING 0.83.6 §10.19.6): times and hashes, never a choice, a row or
    /// a proof (``ResultsAttempts``). Not one of ``all(in:)`` for the same reason as the canary's; a wipe erases it with the
    /// data directory and ``VotesManager/forgetStored()`` empties it.
    public static let voteAttempts = "vote-attempts"
    /// When the recheck on open (or a results check) last downloaded `rows.json` per vote (vettid-android #321): a key and a
    /// time, no choice and no verdict. Same standing as ``voteAttempts``.
    public static let voteRechecks = "vote-rechecks"
    /// Retired: what only this phone learnt of connection requests (``ConnectionsManager``), written by earlier builds.
    /// The requests, their names and the declines now live in memory only; the file is deleted at the start.
    public static let connections = "connections"
    /// Retired: the approvals that arrived only as events (``ApprovalsManager``), written by earlier builds. They now live
    /// in memory only; the file is deleted at the start.
    public static let approvals = "approvals"
    /// The files earlier builds wrote and this one never writes or reads: deleted at the start
    /// (``VaultManager/removeRetiredFiles()``). Still among ``all(in:)`` while one may be left: its presence refuses the
    /// first-run cleanup as before, and a wipe erases it with the data directory.
    public static let retired = [connections, approvals]

    /// Every data file of the vault manager in [directory].
    public static func all(in directory: URL) -> [URL] {
        ([account] + IdentitySet.all.map(device(of:)) + [phoneSecrets, lock, ownerCheck] + retired)
            .map { directory.appendingPathComponent($0) }
    }

    /// (IOS-PLAN 0.1.38 §4.9) The device state of identity [set]: the first is `vault-device`, the others (a phone that could not
    /// tell) `vault-device-2`, `vault-device-3`, …
    public static func device(of set: IdentitySet) -> String { set.rawValue == 0 ? device : "\(device)-\(set.rawValue + 1)" }
}

/// How the member's lock waits (VAULT-LOCK as vettid-android implements it): the app's values by default; the tests
/// shorten them.
public struct LockTiming: Sendable {
    /// How long the relay's `vault.lock` waits for the vault's answer.
    public var relayAnswer: TimeInterval
    /// How long after it was asked a `vault.lock` may still be acted on (its `exp`).
    public var relayValid: TimeInterval
    /// How long a lock through the member API waits for its slot (vettid-android: 12 s).
    public var memberWait: TimeInterval
    /// Added to a relay lock's validity before an unlock may follow it.
    public var relayMargin: Duration
    /// "Lock it now" (release L): how long the status read that names the opening running now may take; then the lock goes
    /// out unconditional.
    public var lockStatusWait: TimeInterval
    /// The wait before each retry of a pending lock.
    public var backoff: @Sendable (Int) -> Duration
    /// How the lock waits (``realLockSleep`` in the app).
    public var sleep: LockSleep
    /// TEST ONLY: when set, read at each relay `vault.lock` in place of ``relayAnswer`` (nil in the app). The tests wait
    /// long for an answer their vault will give and short for one it will not.
    package var relayAnswerOf: (@Sendable () -> TimeInterval)?

    public init(
        relayAnswer: TimeInterval = VaultApi.lockAnswer,
        relayValid: TimeInterval = VaultApi.lockValid,
        memberWait: TimeInterval = 12,
        lockStatusWait: TimeInterval = 5,
        relayMargin: Duration = LockKeeper.relayMargin,
        backoff: @escaping @Sendable (Int) -> Duration = LockKeeper.defaultBackoff,
        sleep: @escaping LockSleep = realLockSleep
    ) {
        self.relayAnswer = relayAnswer
        self.relayValid = relayValid
        self.memberWait = memberWait
        self.lockStatusWait = lockStatusWait
        self.relayMargin = relayMargin
        self.backoff = backoff
        self.sleep = sleep
    }
}

/// Where the vault manager talks to and what it trusts and holds, from the build's environment (IOS-PLAN §5). Nothing
/// here is printed.
public struct VaultManagerConfig: Sendable {
    /// The member API origin (`https://account.vettid.org`), also the identifier setup codes name (§11.12.1).
    public var apiOrigin: String
    /// Where the release manifest is served (§11.10.1).
    public var manifestURL: String
    /// This device's relay base URL (RELAY-PROTOCOL).
    public var relayURL: String
    /// The pinned Nitro root and manifest keys (§11.2, §11.10.1).
    public var trust: AltTrust
    public var transport: HTTPTransport
    /// The app's data directory.
    public var directory: URL
    public var keys: VaultKeys
    /// The device attestation (§11.7): App Attest on the iPhone, the TEST attester on the dev stack (VettIDAltChanTesting).
    public var attester: any Attester
    public var protectedData: any ProtectedData
    /// How `vault.enrolled`'s attestation is checked (§11.3): ``EnrolledAttestation/nitro(roots:)`` in the app.
    public var enrolledAttestation: EnrolledAttestation
    /// The check of a routed enclave (§11.2); nil: VettIDAttestation's verifier with [trust]'s Nitro roots. Tests only.
    public var enclaveCheck: EnclaveCheck?
    /// The name the vault shows for this device (`profile.name`).
    public var deviceName: String
    /// Runs before anything touches a key or a data file: the first-run cleanup (IOS-PLAN §6.1, ``FirstRunGate``).
    /// Throws while it cannot run yet (``KeysError/unavailable(_:)``: protected data is not available).
    public var prepare: @Sendable () throws -> Void
    public var collectMode: MailboxCollector.Mode
    public var pollWait: TimeInterval
    public var requestTimeout: TimeInterval
    /// TEST ONLY. ``DeviceConfig/requestTimeoutOf``: a request timeout by request type instead of [requestTimeout].
    public var requestTimeoutOf: (@Sendable (String) -> TimeInterval)?
    /// TEST ONLY. How the owner check waits for the `vault.status` read after a failed check or a probe
    /// (``OwnerCheckManager/statusAfterFailure``) instead of ``LockTiming/sleep``: a test lengthens the wait while the vault
    /// answers, so that a loaded machine does not turn a slow answer into the app's estimate.
    public var ownerCheckSleep: LockSleep?
    /// How long an enrollment waits for a `vault.enrolled` that a request whose answer was lost may have caused, before
    /// it sends another or reports `vault_exists` as another phone's vault (chosen; not in the spec: 15 s, a relay
    /// round trip with margin).
    public var enrolledGrace: TimeInterval
    /// How the member's lock waits.
    public var lockTiming: LockTiming
    /// What a wipe of this phone erases (``LocalWipe``); nil: this build cannot wipe (``AccountRepository/eraseThisPhone()``
    /// refuses with ``FailureKind/notSupported``).
    public var wipeTargets: (any WipeTargets)?
    /// The build's environment as Settings → Attestation names it (`production`, `staging`, …).
    public var environment: String
    public var now: @Sendable () -> Date
    /// (iPhone) The background time the lock of a vote's unlock window asks iOS for (``BackgroundTasks``); nil where there is none.
    public var backgroundTasks: (any BackgroundTasks)?
    /// (iPhone) Told whether no vault made or being made here can hold an App Attest key of this phone, from the account
    /// record (``AttestStartOver``); nil where nothing listens.
    public var attestStartOver: AttestStartOver?
    /// (ANDROID-PLAN 0.1.124, VAULT-RELEASES §5.2) The signed tag prefix of this build's channel, `release/prod/` or
    /// `release/staging/`; nil where no tag names the vault's releases (the dev stack, the tests).
    public var releaseTagPrefix: String?
    /// TEST ONLY. Whether the device state's write fails now (a full or locked disk); false in the app.
    public var deviceSaveFails: @Sendable () -> Bool = { false }
    /// TEST ONLY. Whether the phone secrets' records write fails now (a full or locked disk); false in the app.
    public var phoneSecretsWriteFails: @Sendable () -> Bool = { false }
    /// The release update's waits: for the member API to see the vault locked, and for the API to route an unlock to the
    /// release a vault just moved to (a virtual clock in the tests).
    public var releaseUpdateSleep: LockSleep = realLockSleep
    /// (IOS-PLAN §4.2) The waits between the re-reads of a vault being deleted (a virtual clock in the tests).
    public var deletionSleep: LockSleep = realLockSleep
    /// How the one re-read of a refused relay waits (``VaultManager/relayRecheckSeconds``).
    public var relaySleep: LockSleep = realLockSleep
    /// The pause before a change whose answer was lost is checked again (VAULT-MESSAGING §11.14.9 "A lost answer": 30 s,
    /// doubling up to 5 minutes), in seconds.
    public var changeCheckSleep: @Sendable (TimeInterval) async throws -> Void
    /// How long "Finish the move" holds the screen that asked for it at most (``FinishMoveRunner``; as vettid-android's
    /// 90 s hold, chosen; not in the spec).
    public var finishMoveHold: Duration = .seconds(90)
    /// The new phone's wait for the vault's `hs.resp` after its transfer `hs.init` (``MoveCodes/hsRespWait``; a pause the tests
    /// release).
    public var transferSleep: LockSleep = realLockSleep
    /// The new phone's wait for the deadline of its transfer (VAULT-MESSAGING §11.14.10 rule 5; a pause the tests release).
    public var transferDeadlineSleep: LockSleep = realLockSleep
    /// The bound of each collect before the drop (its `wait` + ``VaultManager/collectSlack``; a pause the tests release).
    public var transferCollectSleep: LockSleep = realLockSleep
    /// The window of collects before the drop (``VaultManager/settleWindow(visibility:)``, 90 s for a relay's 60 s; a pause
    /// the tests release).
    public var transferWindowSleep: LockSleep = realLockSleep
    /// The pauses between the collects of that window: after a failure (1 s, doubled, at most 8 s), between `wait=0`
    /// collects while the collector long-polls (1 s), and while waiting for the collector's round at the end (50 ms).
    public var transferRetrySleep: LockSleep = realLockSleep
    /// The pause before a background wait for a transfer to this phone that failed before its deadline is started again
    /// (``VaultManager/waitRetryPause``; a pause the tests release).
    public var transferWaitRetrySleep: LockSleep = realLockSleep
    /// The tick of a settlement window's heartbeat (1 s, ``VaultManager/freezeGap``).
    public var transferHeartbeatSleep: LockSleep = realLockSleep
    /// The pause between the collects of a settlement window kept alive in the background (15 s).
    public var transferBackgroundSleep: LockSleep = realLockSleep
    /// The limit of the day-7 check's wait for `device.list` (``keptEndCheck``; a pause the tests release).
    public var keptEndSleep: LockSleep = realLockSleep
    /// The wait to the end of a kept transfer (``VaultManager/checkKeptTransfer()``; a pause the tests release).
    public var keepSleep: LockSleep = realLockSleep
    /// How long the end-of-keep check of a transfer's old phone waits for the vault's `device.list` (vettid-android
    /// `KEPT_END_CHECK_MS`: 60 s).
    public var keptEndCheck: Duration = .seconds(60)
    /// How long a recovered phone waits for the vault's `hs.resp` after its `hs.init` (90 s after `ok`, 30 s when resuming):
    /// when set, the tests' wait for both.
    public var pairingWait: TimeInterval?
    /// The monotonic clock the vault's clock is counted on between its answers (seconds; tests move it).
    public var uptime: @Sendable () -> TimeInterval = DeviceConfig.monotonicNow
    /// How a change of PIN or password waits for the credential operations before it (VAULT-MESSAGING §11.14.9 step 1:
    /// at most 30 s): a sleep of the given length (tests pass their own).
    public var changeWaitSleep: @Sendable (TimeInterval) async throws -> Void = VaultApi.sleep
    /// The public votes site the app reads for the vault (IOS-PLAN §4.16 "The site"); nil where the build has none (the
    /// dev stack, the tests that do not set one): nothing is fetched or sent.
    public var votesSite: (any VoteSite)?
    /// Whether the network is unmetered (``PathNetworkMeter`` on the iPhone): after 7 days a `gave_up` vote's `rows.json` is
    /// downloaded on an unmetered network, and at most weekly on any other (owner decision a, 2026-11-06). The default
    /// cannot tell, which counts as metered.
    public var networkMeter: any NetworkMeter = UnknownNetworkMeter()
    /// The waits of the hourly work with the votes site (a sleep the tests release).
    public var votesSleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }

    public init(
        apiOrigin: String,
        manifestURL: String,
        relayURL: String,
        trust: AltTrust,
        transport: HTTPTransport,
        directory: URL,
        keys: VaultKeys,
        attester: any Attester,
        protectedData: any ProtectedData,
        enrolledAttestation: EnrolledAttestation,
        enclaveCheck: EnclaveCheck? = nil,
        deviceName: String,
        prepare: @escaping @Sendable () throws -> Void,
        collectMode: MailboxCollector.Mode = .longPoll,
        pollWait: TimeInterval = RelayClient.defaultWait,
        requestTimeout: TimeInterval = DeviceConfig.defaultTimeout,
        enrolledGrace: TimeInterval = 15,
        lockTiming: LockTiming = LockTiming(),
        wipeTargets: (any WipeTargets)? = nil,
        environment: String = "",
        now: @escaping @Sendable () -> Date = { Date() },
        changeCheckSleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
    ) {
        self.apiOrigin = apiOrigin.hasSuffix("/") ? String(apiOrigin.dropLast()) : apiOrigin
        self.manifestURL = manifestURL
        self.relayURL = relayURL
        self.trust = trust
        self.transport = transport
        self.directory = directory
        self.keys = keys
        self.attester = attester
        self.protectedData = protectedData
        self.enrolledAttestation = enrolledAttestation
        self.enclaveCheck = enclaveCheck
        self.deviceName = deviceName
        self.prepare = prepare
        self.collectMode = collectMode
        self.pollWait = pollWait
        self.requestTimeout = requestTimeout
        self.enrolledGrace = enrolledGrace
        self.lockTiming = lockTiming
        self.wipeTargets = wipeTargets
        self.environment = environment
        self.now = now
        self.changeCheckSleep = changeCheckSleep
    }

    /// An encrypted file of the vault manager in [directory].
    func file(_ name: String) -> EncryptedFileStore {
        EncryptedFileStore(
            url: directory.appendingPathComponent(name), purpose: name, keys: keys.files, protectedData: protectedData
        )
    }
}

public extension EnrolledAttestation {
    /// The app's check of `vault.enrolled` (§11.3): VettIDAttestation's verifier with the pinned Nitro [roots].
    static func nitro(roots: [[UInt8]]) -> EnrolledAttestation {
        let verifier = EnclaveVerifier(nitro: NitroVerifier(roots: roots))
        return .verify { doc, bundle, nonce, p, now in
            try verifier.verifyEnrolled(
                attestation: doc, vaultBundle: bundle, nonce: nonce,
                expected: Measurements(pcr0: p.pcr0, pcr1: p.pcr1, pcr2: p.pcr2), now: now
            )
        }
    }
}

/// The app key as the member API client signs with it: the key the store holds at each request, so that a new key for a
/// new vault (``AppKeyStore/regenerate()``) is used from the next request on. It never makes one: a setup, a recovery's
/// claim and a device make the key before their first request, and a request still on its way after a wipe must fail
/// rather than leave a new key on a phone left as freshly installed (``KeysError/missing(_:)``).
struct StoredAppKeySigner: AppKeySigner {
    let store: any AppKeyStore

    func spki() throws -> [UInt8] { try key().spki() }
    func sign(_ message: [UInt8]) throws -> [UInt8] { try key().sign(message) }

    private func key() throws -> any AppSigningKey { try store.lookup().get("app key") }
}

/// The device state in the encrypted file store (secret: it holds session keys).
struct FileDeviceStateStore: DeviceStateStore {
    let file: EncryptedFileStore
    var failing: @Sendable () -> Bool = { false }

    func load() throws -> [UInt8]? { try file.load() }
    func save(_ state: [UInt8]) throws {
        if failing() { throw KeysError.unavailable("device state write") }
        try file.save(state)
    }
    func clear() throws { try file.clear() }
}

/// The vault id the member API signature names (§11.12.2): the paired device's, else the account record's; nil before
/// a redeem. Read by the client on any thread.
final class MemberVaultID: @unchecked Sendable {
    private let lock = NSLock()
    private var device: VaultDevice?
    private var recorded: String?

    func set(device: VaultDevice?) { lock.withLock { self.device = device } }
    func set(recorded: String?) { lock.withLock { self.recorded = recorded?.isEmpty == true ? nil : recorded } }

    var current: String? {
        let d = currentDevice()
        return d?.vaultID ?? currentRecorded()
    }

    private func currentDevice() -> VaultDevice? {
        lock.lock()
        defer { lock.unlock() }
        return device
    }

    private func currentRecorded() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }
}
