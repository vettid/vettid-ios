import Foundation
import Observation
import VettIDAltChan
import VettIDAttestation
import VettIDData

/// TEST ONLY. An in-memory account, vault and credential for view-model tests: every call is recorded in ``calls``;
/// ``fail`` makes the next call of a name throw; the unlock outcomes are scripted in ``unlockResults``. Observable, as
/// the real repositories are, so a view model's observation of ``phase`` and the other states can be tested. (VettID's
/// vault tests have a protocol-level `FakeVault`; this one stands in for the repositories.) Mirrors vettid-android
/// `FakeVault`.
@MainActor
@Observable
public final class FakeVaultRepository: CustomStringConvertible {
    /// A string only this TEST ONLY target contains; `scripts/release-check.sh` refuses it in Release and Staging.
    public nonisolated static let testOnlyMarker = "VETTID TEST ONLY: the repository-level fake"

    /// Every call, by name, in order.
    public var calls: [String] = []
    /// A failure the next call of that name throws (once).
    public var fail: [String: VaultFailure] = [:]
    /// The next call of a name throws this error, one that is no ``VaultFailure`` (a test's), once.
    public var failOther: [String: any Error] = [:]
    /// What the unlocks answer, in order; an empty queue answers ``UnlockAttempt/success``.
    public var unlockResults: [UnlockAttempt] = []
    /// Awaited by an unlock before it answers (a long wait; a cancelled one throws).
    @ObservationIgnored public var unlockWait: (@Sendable () async throws -> Void)?
    /// Awaited by the release check before it answers, given the check's `onStarting` (a release that starts; a long
    /// wait; a cancelled one throws).
    @ObservationIgnored public var preflightWait: (@Sendable ((@Sendable (Int) -> Void)?) async throws -> Void)?
    /// Awaited by an enrollment and by a recovery open before they answer (a long wait; a cancelled one throws).
    @ObservationIgnored public var enrollWait: (@Sendable () async throws -> Void)?
    @ObservationIgnored public var recoveryOpenWait: (@Sendable () async throws -> Void)?

    // AccountRepository.
    public var phase: AppPhase
    public var account: AccountInfo?
    public let devHint: String? = nil
    public let apiOrigin = "https://account.vettid.org"
    /// MEMBER-API 1.2.0: the vault service paused (the banner).
    public var servicePaused = false
    /// What ``redeemSetupCode(_:)`` answers (`email_hint`); the phase it moves to.
    public var emailHint = "m***@example.com"
    public var phaseAfterRedeem: AppPhase = .setup(.newVault)
    public var lastRedeemed: SetupCodeInput?
    /// (IOS-PLAN §4.2) The vault being deleted, what Check again answers, and the notice on "no vault".
    public var deletion: VaultDeletion?
    public var deletionReads: [DeletionRead] = []
    public var vaultDeletedNotice = false
    /// (IOS-PLAN §4.3) The unconfirmed move, and the PINs "Return to release N" handed over.
    public var unconfirmedMove: UnconfirmedMove?
    public var returnPins: [String] = []
    public var returnStarts = true

    // VaultRepository.
    /// Set by a test: the open app was sent to the unlock screen after repeated relay refusals.
    public var refusedByVault = false
    public var lockNotice: LockNotice = .none
    public var pendingDeletion: DeletionView?
    public var preflightInfo = PreflightInfo(routed: release(3), lastNumber: 3, softwareUpdated: false, rollback: false, offer: nil)
    public var overviewValue = VaultOverview(
        vaultID: "0123456789abcdef0123456789abcdef",
        state: "unlocked",
        release: nil,
        lastRelease: 3,
        recoveryState: nil,
        provisional: false,
        devices: 1,
        connections: 0
    )
    public var recoveryValue: RecoveryView?
    /// Set: ``overview()`` waits for it (a status read still under way).
    public var overviewGate: TestDeferred<Void>?
    /// What the next ``credentialKey()`` answers (`credential.version`); a failure is `fail["credentialKey"]`. The answer
    /// is the one set when asked, whatever is set before [credentialKeyGate] opens.
    public var credentialKeyAnswer = CredentialKeyAnswer(exists: true, fingerprint: nil)
    /// When set, ``credentialKey()`` waits for it (after recording the call), to hold an ask open.
    public var credentialKeyGate: TestDeferred<Void>?
    public var credentialKeyChange: CredentialKeyChange?
    /// The record of the last enclave verification (``EnclaveRecordSource``).
    public var enclaveRecord: EnclaveRecord?
    /// What ``attestationInfo()`` answers: an Android phone's, by default.
    public var attestationValue = AttestationInfo(
        environment: "test",
        keyPresent: true,
        keyLevel: "STRONG_BOX",
        strongBoxAvailable: true,
        attestationVersion: 300,
        verifiedBoot: "SelfSigned",
        deviceLocked: true,
        bootKeyFingerprint: "4e8e e8f7",
        lastRelease: 3,
        lastReleaseFingerprint: "aaaa bbbb"
    )
    public var lastPin: String?
    public var lastPassword: String?
    public var lastBackup: Bool?
    public var lastApproved: ReleaseView?
    public var lastCancelRecovery = false
    /// (iPhone, IOS-PLAN §6.3 item 5) Whether a replaced phone-secret record exists for the earlier-secret step.
    public var earlierSecretOffered = false
    public var releaseUpdateHeld = false

    // Release R.
    /// This phone holds a phone secret (a vault of release R).
    public var phoneSecret = false
    /// The vault came here by a direct transfer (``movedIn``).
    public var movedInFlag = false
    /// (§11.10.9) Whether the vault's release offers recovery.
    public var recoveryOfferedValue = true
    /// (STAGING-TIME-SCALE §5.2) The vault's time scale (``VaultRepository/timeScale``, ``OwnerCheckRepository/timeScale``).
    public var timeScale: UInt64 = 1
    /// The PIN the last `credential.create` and `credential.password.change` carried (release R).
    public var lastCredentialPin: String?
    public var lastPasswordChangePin: String?
    /// The password the last unlock that cancelled a recovery sent with its owner check (release R).
    public var lastCancelCheckPassword: String?
    /// The PIN and password of the last `vault.secret.renew` (release R).
    public var lastRenew: (pin: String, password: String)?
    /// (iPhone, IOS-PLAN §6.3 item 5) The earlier-secret step opened the vault: the prompt for a new phone secret.
    public var renewSecretSuggested = false
    /// What ``checkVaultDeleted()`` finds after a deletion whose answer was lost.
    public var deletionCheck = DeletionCheck.undecided
    public var transferKeptSince: Date?
    public var finishMovePending = false
    /// Which PIN the vault expects (``VaultRepository/pinGeneration``), moved by the test.
    public var pinGeneration = 0
    /// "Finish the move" is held (``VaultRepository/finishMoveHold``): nothing is sent.
    public var finishMoveHold: FailureKind?
    /// The `taken` of every ``finishMove(pin:taken:)`` that was sent (nil: read now), in order.
    public var finishMoveTaken: [Int?] = []
    public var finishingMove = false
    /// The end of a kept transfer is due and has no definite answer (``VaultRepository/keptCheckPending``).
    public var keptCheckPending = false
    public var finishMoveFailure: MoveFailure?
    /// This phone holds a `user_guid` it can unlock with (``VaultRepository/userGuidUsable``); a test clears it.
    public var userGuidUsable = true
    public var movedBack = false
    public var rotateOffered = false
    /// (0.84.0) The latest `vault.status` has `relay: "refused"`, set by a test.
    public var relayRefused = false
    public var movedAway = false
    public var transferEnd: TransferEnd?
    /// The stored start of the transfer to this phone (``TransferInBackground/transferStartedAt``).
    public var transferStartedAt: Date?
    /// ``TransferInBackground/abandonClosed``.
    public var abandonClosed = false
    /// ``TransferInBackground/transferChecking``, when it differs from ``abandonClosed`` (an adopted start).
    public var checksTransfer: Bool?
    public var transferChecking: Bool { checksTransfer ?? abandonClosed }
    /// The codes ``TransferInBackground/isOpenTransferCode(_:)`` says are the open transfer's.
    public var openTransferCodes: Set<String> = []
    /// When set, ``refresh()`` waits for it (a read of the phase still on its way).
    public var refreshGate: TestDeferred<Void>?
    /// A test's hook: what a ``refresh()`` finds (an approval that landed meanwhile).
    public var refreshEffect: (@MainActor () -> Void)?
    /// When set, ``abandonTransferIn()`` waits for it after it is called (an abandon still on its way).
    public var abandonGate: TestDeferred<Void>?
    /// What a completed ``abandonTransferIn()`` leaves behind (a test's: the transfer dropped, or an approval that landed).
    public var abandonEffect: (@MainActor () -> Void)?
    /// When set, ``transferIn(code:)`` starts a new transfer: the stored start becomes this.
    public var transferInStartsAt: Date?
    public func isOpenTransferCode(_ text: String) -> Bool { openTransferCodes.contains(text) }
    /// What ``TransferInBackground/transferInWaiting()`` answers (a transfer not finished, as a restart finds it); a
    /// ``TransferInWaiting/stopped`` is answered once.
    public var waitingTransfer: TransferInWaiting?
    /// Set: ``transferInWaiting()`` fails with it, once.
    public var waitingTransferFailure: VaultFailure?
    /// Set: ``transferInWaiting()`` answers only once it completes.
    public var waitingTransferHold: TestDeferred<Void>?
    public func transferPairedMeanwhile() async -> Bool {
        do { try await refresh() } catch { return false }
        return phase == .setup(.finishing)
    }
    public func transferInWaiting() async throws -> TransferInWaiting? {
        // As the manager's: answered only while the phase says a transfer waits or a start is stored (a transfer started in this
        // session leaves the phase as it was).
        guard phase == .setup(.transferWaiting) || transferStartedAt != nil else { return nil }
        if let hold = waitingTransferHold { try await hold.value() }
        if let f = waitingTransferFailure {
            waitingTransferFailure = nil
            throw f
        }
        defer { if waitingTransfer == .stopped { waitingTransfer = nil } }
        return waitingTransfer
    }
    /// (VAULT-MESSAGING §11.14.9 "A lost answer") Where the decision of a lost change stands, set by a test.
    public var changeCheck: ChangeCheck?
    /// Which PIN the unlock asks for; ``UnlockAttempt/newPinNeeded`` moves it to ``UnlockPinStep/new``.
    public var unlockPinStep: UnlockPinStep = .pin
    /// The change screen waiting for the decision (held weakly).
    @ObservationIgnored public weak var changeCheckWaiter: AnyObject?

    // OwnerCheckRepository.
    public var ownerCheck: OwnerCheckView?
    public var lockedByOwnerCheck = false
    public var unlockCheckOutcome: OwnerCheckOutcome?
    public private(set) var inFront = true
    public private(set) var leftFront = 0
    /// A test's hook: what happens while a check is on its way.
    public var onCheck: (@MainActor () async -> Void)?
    var unlockPin: String?
    public var notices: [OwnerCheckNotice] = []
    public var presenceUnrecorded = false
    public var checkAfterCancel = false
    /// (VAULT-MESSAGING 0.73.0 §3.6.5) A lock found by a read, cause unknown; the relay reconnects (``reconnectRelay()``).
    public var lockCauseUnknown = false
    public private(set) var relayReconnects = 0
    /// Scripted answers to ``probeVault(lockCauseKnown:)`` (default: no answer); a ``VaultProbe/locked`` sets the lock flags
    /// as the manager does.
    public var probeResults: [VaultProbe] = []
    /// A test's hook: what happens while the member's lock is on its way.
    public var onLock: (@MainActor () async -> Void)?
    /// A test's hook: the member's lock fails with this once ``onLock`` has returned (a lock that fails late), once.
    public var lockFailsAfterHook: VaultFailure?
    /// A test's hook: what happens while a read of the vault's state is on its way.
    public var onProbe: (@MainActor () async -> Void)?
    /// The most reads of the vault's state that ran at once.
    public private(set) var maxConcurrentProbes = 0
    @ObservationIgnored private var probing = 0
    /// (Release L) The vault locked itself; the idle-lock setting (nil: a vault before L).
    public var idleLocked: IdleLocked?
    /// How long past the deadline the vault locks itself as last read before the deadline; locked for another reason.
    public var idleAfterKnown: Int64?
    public var lockedHere = false
    public var idleLockSetting: IdleLockSetting?
    /// Scripted answers to ``check(pin:password:holdOff:)`` (default: passed).
    public var checkResults: [OwnerCheckOutcome] = []
    public var lastHoldOff: HoldOff?
    public var lastInterval: Int64?
    /// The wall clock a passed check's next deadline is counted from; a test on a virtual clock sets it to that clock.
    @ObservationIgnored public var clock: @Sendable () -> Date = { Date() }
    /// What ``clearAppData()`` answers.
    public var clearAppDataResult = true

    // CredentialRepository.
    public var alarm: CredentialAlarm?
    public var unlockWindow: Date?
    public var credential = CredentialStatus(
        exists: true,
        version: 2,
        keyFingerprint: "abc",
        updatedAt: "2026-10-04T12:00:00Z",
        alarm: nil,
        backup: true,
        unlockTtlSeconds: 300,
        criticalItems: 0
    )
    public var lastNewPassword: String?
    /// The answer of the last ``confirmAlarm(mine:)``.
    public var lastAlarmMine: Bool?
    /// The last release R `pin.change`: the current PIN and the password (``lastPin`` is the new PIN).
    public var lastPinChange: (pin: String, password: String)?

    // ProfileRepository.
    /// Scripted answers to ``changeName(pin:password:firstName:lastName:)`` (default: a pending request with the next seq).
    public var nameResults: [NameChangeOutcome] = []
    /// Set: ``changeName(pin:password:firstName:lastName:)`` waits for it after it is called (an `account.name.set` still
    /// on its way).
    public var changeNameGate: TestDeferred<Void>?
    public var lastNames: (first: String, last: String)?
    var nameSeq: Int64 = 0
    /// The member's own profile (`profile.get`); nil until set.
    public var profile: OwnProfile?
    /// The photo last sent with ``setPhoto(_:)`` ("" removes it); nil until one was sent.
    public var lastPhoto: String?

    // MoveRepository: recovery.
    public var recoveryStageValue: RecoveryStage = .code
    /// What the registrations answer, in order; an empty queue answers ``RecoveryRegistration/registered(emailHint:)``.
    public var registrations: [RecoveryRegistration] = []
    public var lastRegistered: RecoveryCode?
    /// The typed code last given to ``registerTypedRecovery(_:)``, and the recovery its claim "named" for a refusal.
    public var lastTyped: TypedRecoveryCode?
    public var typedRecoveryID: String? = "01JA0RECVERY0000000000001X"
    public var recoveryUnlockResults: [UnlockAttempt] = []
    public var recoverOutcome: RecoverOutcome = .recovered
    /// The recovery unlock's `credential_backup` (nil: an older vault that does not send it).
    public var recoveryCredentialBackupValue: Bool?
    /// What ``recoveryOpen(pin:password:)`` answers, in order; an empty queue answers `ok`.
    public var recoveryOpenOutcomes: [RecoveryOpenOutcome] = []
    public var recoveryOpenedValue = false
    /// What ``couldNotTellStage()`` answers (IOS-PLAN 0.1.38 §4.9), and what ``checkCouldNotTell()`` answers, in order; an empty
    /// queue answers ``couldNotTellValue``, and the answer stays as the stage after it.
    public var couldNotTellValue = CouldNotTellStage.none
    public var couldNotTellChecks: [CouldNotTellStage] = []
    public var recoveryAttemptsUsed: Int?
    /// What ``resumeLostOk(pin:)`` answers, in order; an empty queue answers `ok`.
    public var lostOkOutcomes: [RecoveryOpenOutcome] = []
    /// ``finishRecoveryOpen()`` leaves the phone at ``SetupStage/finishing`` (the onboarding ignores that phase under the
    /// recovery screen): the screen's hand-over to ``finishSetup()`` opens the app.
    public var recoveryOpenLeavesFinishing = false
    /// A lock asked for after the `ok` is pending: ``finishRecoveryOpen()`` leaves the phone locked and says so.
    public var recoveryLockPending = false
    /// ``finishRecoveryOpen()`` throws this, not a ``VaultFailure`` (the account record's write).
    public var recoveryFinishError: (any Error)?

    // MoveRepository: transfer.
    public var transferSas = "042817"
    /// Drives ``transferInRelayBusyUpdates()``: yield to it.
    public let relayBusy = RelayBusyFeed()
    /// When set, the new phone's wait for the vault's `hs.resp` (and so the SAS) lasts until it completes.
    public var transferHsResp: TestDeferred<String>?
    public var lastTransferCode: String?
    /// Completes (or fails) the new phone's wait for the old phone's approval.
    public var transferApproval = TestDeferred<Void>()
    public var offer = TransferOfferView(
        transferID: "01JTRANSFER000000000000000",
        qrPayload: #"{"v":2,"t":"p"}"#,
        link: "eyJ2Ijoy",
        expiresAt: FakeVaultRepository.date("2026-10-05T12:10:00Z")
    )
    /// Completes the old phone's wait for `device.transfer.pending` (nil: the code expired).
    public var pendingTransfer = TestDeferred<TransferPendingView?>()
    public var lastTransferApproved: String?
    /// When set, ``transferCreate()`` waits for it (a `device.transfer.create` still on its way).
    public var transferCreateGate: TestDeferred<Void>?
    /// When set, ``transferApprove(transferID:pin:password:signer:)`` waits for it (an approval still on its way).
    public var transferApproveGate: TestDeferred<Void>?
    public var lastTransferRejected: String?
    /// Whether the vault's `device.unlinked{transferred}` follows an approval (and wipes this phone).
    public var transferConfirmed = true
    /// The class the vault wants confirmed (`device.transfer.pending.signer_changed`, VAULT-MESSAGING §11.7.1): as
    /// vettid-vault, an approval that does not name it is answered `signer_unconfirmed` before anything is checked or
    /// counted, and one that names a class the new app does not have is refused the same way.
    public var transferSignerRequired: String?
    /// The new app's class when the vault names one without requiring it (same signer).
    public var transferSignerClass: String?
    /// The `signer` of every approval sent, in order (nil: the member was absent).
    public var transferSigners: [String?] = []

    public nonisolated var description: String { Self.testOnlyMarker }

    public init(_ initial: AppPhase = .signedOut) {
        phase = initial
    }

    /// Records [name] and throws its scripted failure, if any.
    func call(_ name: String) throws {
        calls.append(name)
        if let f = fail.removeValue(forKey: name) { throw f }
        if let e = failOther.removeValue(forKey: name) { throw e }
    }

    /// A release whose PCR0 is its number, two digits at least, repeated.
    public nonisolated static func release(_ n: UInt64, status: String = "active") -> ReleaseView {
        let digits = String(n)
        let pcr0 = String(repeating: digits.count < 2 ? "0" + digits : digits, count: 48)
        return ReleaseView(number: n, pcr0: pcr0, status: status, endsAt: nil, notes: "https://vettid.org/releases/\(n)")
    }

    public nonisolated static func failure(_ kind: FailureKind, code: String? = nil, retry: Int64 = 0) -> VaultFailure {
        VaultFailure(kind, code: code, retryAfterSeconds: retry)
    }

    /// An ISO 8601 instant of the fixtures.
    public nonisolated static func date(_ iso: String) -> Date {
        (try? Date(iso, strategy: .iso8601)) ?? Date(timeIntervalSince1970: 0)
    }
}

extension FakeVaultRepository: AccountRepository {
    public func refresh() async throws {
        try call("refresh")
        if let refreshGate { try await refreshGate.value() }
        refreshEffect?()
    }

    public func redeemSetupCode(_ code: SetupCodeInput) async throws -> String {
        try call("redeemSetupCode")
        lastRedeemed = code
        account = AccountInfo(emailHint: emailHint)
        phase = phaseAfterRedeem
        return emailHint
    }

    public func forgetSetupCode() async throws {
        try call("forgetSetupCode")
        account = nil
        phase = .signedOut
    }

    public func forgetMissingVault() async throws {
        try call("forgetMissingVault")
        phase = .signedOut
    }

    public func eraseThisPhone() async throws {
        try call("eraseThisPhone")
        account = nil
        phase = .signedOut
    }

    public func checkDeletionAgain() async -> DeletionRead {
        calls.append("checkDeletionAgain")
        return deletionReads.isEmpty ? .listed : deletionReads.removeFirst()
    }

    public func dismissVaultDeletedNotice() {
        calls.append("dismissVaultDeletedNotice")
        vaultDeletedNotice = false
    }

    public func returnToPreviousRelease(pin: String) -> Bool {
        calls.append("returnToPreviousRelease")
        returnPins.append(pin)
        return returnStarts
    }

    public func clearAppData() async -> Bool {
        calls.append("clearAppData")
        if clearAppDataResult {
            account = nil
            phase = .signedOut
        }
        return clearAppDataResult
    }
}

extension FakeVaultRepository: OwnerCheckRepository {
    private func passed() -> OwnerCheckOutcome {
        if var v = ownerCheck {
            v.state = .ok
            v.deadline = clock().addingTimeInterval(86_400)
            v.failures = 0
            v.waiting = nil
            ownerCheck = v
        }
        return .passed
    }

    public func refreshOwnerCheck() async throws { try call("refreshOwnerCheck") }

    public func check(pin: String, password: String, holdOff: HoldOff?) async throws -> OwnerCheckOutcome {
        try call("check")
        await onCheck?()
        lastPin = pin
        lastPassword = password
        lastHoldOff = holdOff
        let r = checkResults.isEmpty ? passed() : checkResults.removeFirst()
        if r == .passed, let holdOff, var v = ownerCheck {
            v.hold = false
            v.holdOffUntil = holdOff.until
            ownerCheck = v
        }
        return r
    }

    public func setCheckInterval(seconds: Int64) async throws {
        try call("setCheckInterval")
        lastInterval = seconds
        ownerCheck?.intervalSeconds = seconds
    }

    public func turnHoldOn() async throws {
        try call("turnHoldOn")
        ownerCheck?.hold = true
        ownerCheck?.holdOffUntil = nil
    }

    public func refreshIdleLockSetting() async throws { try call("refreshIdleLockSetting") }

    /// As the vault: a shorter value at once, a longer one after the next check (the lowest since then in force).
    public func setIdleLockAfter(seconds: Int64) async throws {
        try call("setIdleLockAfter")
        guard let before = idleLockSetting else { return }
        idleLockSetting = IdleLockSetting(seconds: seconds, inForceSeconds: min(before.inForceSeconds, seconds))
    }

    /// As the manager: the notice, else past `idle_lock_at` unless locked here, with the time as last read before the deadline
    /// (``idleAfterKnown``), not `idle_lock_at` less the deadline.
    public func idleLockedNow(_ now: Date) -> IdleLocked? {
        if let idleLocked { return idleLocked }
        guard !lockedHere, let at = ownerCheck?.idleLockAt, now >= at else { return nil }
        return IdleLocked(afterSeconds: idleAfterKnown)
    }

    public func onLockedHere() { lockedHere = true }

    /// The relay connection came back.
    public func reconnectRelay() { relayReconnects += 1 }

    public func probeVault(lockCauseKnown: Bool) async -> VaultProbe {
        _ = try? call("probeVault")
        probing += 1
        maxConcurrentProbes = max(maxConcurrentProbes, probing)
        await onProbe?()
        probing -= 1
        let r = probeResults.isEmpty ? VaultProbe.noAnswer : probeResults.removeFirst()
        if r == .locked {
            lockCauseUnknown = !lockCauseKnown
            lockedByOwnerCheck = true
        }
        return r
    }

    public func consumeUnlockCheckOutcome() { unlockCheckOutcome = nil }

    public func consumeCheckAfterCancel() { checkAfterCancel = false }

    public func dismissNotices() async throws {
        try call("dismissNotices")
        notices = []
    }

    /// The outcome of the check an unlock past the deadline sent (``unlockWithCheck(pin:password:approve:cancelRecovery:)``).
    func checkAfterUnlock(pin: String) {
        let o = checkResults.isEmpty ? passed() : checkResults.removeFirst()
        unlockCheckOutcome = o
        // As the manager: the tenth failed check locks the vault, whether or not `vault.locking` has arrived.
        // Only from the vault's own count, never from the app's estimate (VAULT-MESSAGING 0.73.0 §3.6.5).
        let left: Int? = switch o {
        case .badPassword(let n, false), .badPin(let n, false): n
        default: nil
        }
        if left == 0 { lockedByOwnerCheck = true }
        unlockPin = OwnerCheckManager.keepsPin(o) && inFront && !lockedByOwnerCheck ? pin : nil
    }

    public func takeUnlockPin() -> String? {
        defer { unlockPin = nil }
        return unlockPin
    }

    public func setForeground(_ front: Bool) {
        inFront = front
        if !front {
            leftFront += 1
            unlockPin = nil
        }
    }
}

extension FakeVaultRepository: CredentialRepository {
    public func status() async throws -> CredentialStatus {
        try call("status")
        var c = credential
        c.alarm = alarm
        return c
    }

    public func openUnlockWindow(password: String) async throws {
        try call("openUnlockWindow")
        lastPassword = password
        unlockWindow = Self.date("2026-10-04T12:05:00Z")
    }

    public func closeUnlockWindow() async throws {
        try call("closeUnlockWindow")
        unlockWindow = nil
    }

    public func changePassword(_ password: String, newPassword: String) async throws {
        try call("changePassword")
        lastPassword = newPassword
    }

    public func changePassword(_ password: String, newPassword: String, pin: String?) async throws {
        lastPasswordChangePin = phoneSecret ? pin : nil
        try await changePassword(password, newPassword: newPassword)
        if phoneSecret { rotateOffered = true } // as the real one (ANDROID-PLAN "Transfer")
    }

    public func rotate(password: String) async throws {
        try call("rotate")
        lastPassword = password
        alarm = nil
        rotateOffered = false
        unlockWindow = nil
    }

    public func newCredential(pin: String, password: String, newPassword: String) async throws {
        try call("newCredential")
        lastPin = pin
        lastPassword = password
        lastNewPassword = newPassword
    }

    public func setBackup(_ on: Bool) async throws {
        try call("setBackup")
        lastBackup = on
        credential.backup = on
    }

    public func setUnlockTtl(seconds: Int) async throws {
        try call("setUnlockTtl")
        credential.unlockTtlSeconds = seconds
    }

    public func confirmAlarm(mine: Bool) async throws {
        try call("confirmAlarm")
        lastAlarmMine = mine
        guard alarm != nil else { throw VaultFailure(.notFound) }
        alarm?.state = CredentialAlarm.stateRotationRequired
    }
}

extension FakeVaultRepository: EnclaveRecordSource {}
