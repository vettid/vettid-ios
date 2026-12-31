import Foundation
import Observation
import VettIDCrypto
import VettIDKeys
import VettIDVault

/// The vault operations the owner check needs (``VaultOwnerCheckOps`` in the app; a fake in tests). Mirrors
/// vettid-android `OwnerCheckOps`.
public protocol OwnerCheckOps: Sendable {
    /// `vault.status`'s `owner_check` and (release R) `recovery`, from one read.
    func statusAndRecovery() async throws -> (OwnerCheckStatus?, RecoveryStatus?)

    func check(pin: String, password: String, hold: Bool?, holdOffUntil: String?) async throws -> OwnerCheckPassed

    func settingsGet() async throws -> VaultSettings

    func settingsSet(version: UInt64, set: [(key: String, json: String)]) async throws
}

/// The app's side of the daily owner check (VAULT-MESSAGING 0.13.0 §3.6): follows the vault's deadline and hold, sends
/// the check, changes the interval and the hold, and keeps what it learnt through [persist] (an encrypted file of the
/// app) so that a locked vault past its deadline asks for the PIN and the password together. Gating the screens (when to
/// show the check, never over an action in progress) is the UI's part (§3.6.5). The feed's `owner_check.*` notices come
/// with the Notifications screen (IOS-PLAN §8 I2.3). Mirrors vettid-android `OwnerCheckManager`.
@MainActor
@Observable
public final class OwnerCheckManager: OwnerCheckRepository {
    public nonisolated static let reasonOwnerCheck = "owner_check"
    public nonisolated static let keyInterval = "owner_check.interval_seconds"
    public nonisolated static let keyHold = "owner_check.hold"
    /// (Release L, §3.6.8) `vault.locking`'s reason for the idle lock.
    public nonisolated static let reasonIdle = "idle"
    /// (Release L, §10.8) The idle lock's setting.
    public nonisolated static let keyIdle = "idle_lock.after_seconds"
    nonisolated static let codeBadPin = "bad_pin"
    nonisolated static let codeBadPassword = "bad_password"
    nonisolated static let codeBackoff = "backoff"
    /// How long a failed check waits for the status that says how many checks are left (the tenth locks the vault, and
    /// then nothing answers).
    nonisolated static let statusAfterFailure: Duration = .seconds(5)
    /// The margin under the 30 days a hold may stay off, for the clocks of the phone and the enclave.
    nonisolated static let holdOffMargin: TimeInterval = 600

    /// Called just before the check is sent: a passed check tells the app the vault is open and not held (IOS-PLAN §6.9, 0.1.98).
    @ObservationIgnored public var beforeLearning: (@MainActor () async -> PushLearningToken)?
    /// Called once for each ``beforeLearning``, when the check is over; true when it passed (its learned write follows).
    @ObservationIgnored public var learningEnded: (@MainActor (PushLearningToken, Bool) -> Void)?
    public private(set) var ownerCheck: OwnerCheckView? {
        didSet {
            // Read first: a value set from within ``onHeldChange`` (nested) clears it.
            let pass = passing
            let (was, now) = ((oldValue?.state ?? .ok) != .ok, (ownerCheck?.state ?? .ok) != .ok)
            if was != now { onHeldChange(now) }
            if let pass, OwnerCheckView.replayDue(from: oldValue, to: ownerCheck, at: self.now()) {
                onReplayDue(pass, was != now)
            }
        }
    }
    /// Told when the vault becomes held or due (true) and when it is no longer (false), as the state says (§3.6.3).
    @ObservationIgnored public var onHeldChange: @MainActor (_ held: Bool) -> Void = { _ in }
    /// Told when a counted check ends the held or due state (``OwnerCheckView/replayDue(from:to:at:)``), with where it
    /// passed; [stateEnded]: the state was held or due (``onHeldChange`` was told false just before), not only the clock.
    @ObservationIgnored public var onReplayDue: @MainActor (OwnerCheckPass, _ stateEnded: Bool) -> Void = { _, _ in }
    /// The checks counted in ``OwnerCheckView/passes``, and the one being set.
    @ObservationIgnored private var passCount = 0
    /// Every check passed, here or on another device (an unlock's own included): a `vault.status` read sent before the
    /// latest pass says nothing of the state after it (``readStatus()``).
    @ObservationIgnored var checkPasses = 0
    /// When the latest pass known was, on the vault's clock (nil: none known); only moves forward (``before(_:)``).
    @ObservationIgnored private var passedAt: Date?
    /// Status reads sent, the newest applied (an older one answering later is dropped), and answers handled.
    @ObservationIgnored var readsSent = 0
    @ObservationIgnored var readsApplied = 0
    /// What the newest read applied knew: the passes, gates and spent tries (``StatusKnown``). A read answering later that
    /// was sent before it is then said by it (no read again).
    @ObservationIgnored var appliedKnew = StatusKnown()
    /// The times the vault said it is held or due (a `vault.held` taken, an `owner_check_required`); the `vault.held`
    /// notices taken; the changes to the tries (a try spent, a failed check, a count begun anew); the tries spent in the
    /// estimate. A read answering after one of them is judged by what the vault said (``StatusKnown``, §3.6.5).
    @ObservationIgnored var gates = 0
    @ObservationIgnored var heldNotices = 0
    @ObservationIgnored var spends = 0
    @ObservationIgnored var triesSpent = 0
    @ObservationIgnored var readsHandled = 0
    @ObservationIgnored private var passing: OwnerCheckPass?
    public internal(set) var lockedByOwnerCheck = false
    /// (VAULT-MESSAGING 0.73.0 §3.6.5) ``lockedByOwnerCheck`` came from a read that found the vault locked without a known
    /// cause.
    public internal(set) var lockCauseUnknown = false
    /// How many times the relay connection came back (``onRelayReconnected()``).
    public internal(set) var relayReconnects = 0
    public internal(set) var unlockCheckOutcome: OwnerCheckOutcome?
    /// The app is in front or not (the app, not a screen); ``setForeground(_:)``.
    public internal(set) var inFront = true
    /// How many times the app left the front: an answer compares it with the count at its request, so that a quick
    /// out-and-back is not missed.
    public internal(set) var leftFront = 0
    public private(set) var notices: [OwnerCheckNotice] = []
    public internal(set) var presenceUnrecorded = false
    public internal(set) var checkAfterCancel = false
    /// (Release L) The vault locked itself (kept on the phone until it opens again); the idle-lock setting (nil before it was
    /// read, and for a vault that does not list it).
    public private(set) var idleLocked: IdleLocked?
    public private(set) var idleLockSetting: IdleLockSetting?

    @ObservationIgnored let ops: @MainActor () async throws -> any OwnerCheckOps
    @ObservationIgnored private let load: @MainActor () throws -> [UInt8]?
    @ObservationIgnored private let persist: @MainActor ([UInt8]) throws -> Void
    /// What was kept on the phone has been read (or replaced by something newer).
    @ObservationIgnored private var loaded = false
    /// Bumped by every ``clear()``: an answer to a request sent before it is not kept.
    @ObservationIgnored var clears = 0
    @ObservationIgnored private let onPassed: @MainActor () -> Void
    @ObservationIgnored let onRecoveryStatus: @MainActor (RecoveryStatus?, Int) -> Void
    @ObservationIgnored let now: @Sendable () -> Date
    @ObservationIgnored let mark: @MainActor () -> Int
    @ObservationIgnored let sleep: LockSleep
    /// The vault's time scale now (STAGING-TIME-SCALE §5.2; ``LocalAccount/timeScale``).
    @ObservationIgnored let scaleNow: @MainActor () -> UInt64
    /// What a failure shows beyond the check's screen (``VaultManager/noted(_:since:resend:)``: `credential_required`'s root
    /// screen).
    @ObservationIgnored private let notes: FailureNotes
    /// (Release R) When the check whose presence was not recorded passed, on the vault's clock (its answer's deadline less
    /// its interval), so that only a presence recorded since then ends the notice; nil when the answer did not say.
    @ObservationIgnored var presenceCheckAt: Date?
    /// The `ts` of the newest `vault.held` applied (an older one never overwrites newer counts).
    @ObservationIgnored private(set) var heldTs: Date?
    /// (Release L) The lowest idle-lock value set since the last check, when one was set; nil: the set value is in force.
    @ObservationIgnored private var idleInForce: Int64?
    /// (Release L) How long past the deadline the vault locks itself, as read while the check was not yet due (then
    /// `idle_lock_at` less `deadline` is the value in force; past the deadline an unlock's extra hour or a call can move
    /// `idle_lock_at`, and the difference no longer says how long the member was away). Nil: never read.
    @ObservationIgnored private var idleAfterKnown: Int64?
    /// (Release L) The vault locked for a reason other than the idle lock since it last opened (the member locked it on this
    /// phone, or a notice named another reason): the time of `idle_lock_at` does not say why it is locked then.
    @ObservationIgnored private var lockedHere = false
    /// (IOS-PLAN §6.6; VAULT-MESSAGING §3.6.5 "Ask only for what is used") The PIN the unlock had accepted when its check
    /// failed on the password (or backed off): kept in memory only for the password-only retry on the check screen, taken
    /// once (``takeUnlockPin()``). A Swift `String` cannot be zeroized: it is dropped, not wiped.
    @ObservationIgnored var unlockPin: String?
    /// Bumped by everything that ends the kept PIN (the app leaving the front, any `vault.locking`, a lock made here, a
    /// wipe, another check): a PIN is kept only if it did not move between the unlock's start and its answer.
    @ObservationIgnored var pinEpoch = 0
    /// Bumped by another unlock, a lock made here and a wipe: the answer of an unlock's check sent before it is dropped.
    @ObservationIgnored var unlockEpoch = 0
    /// (VAULT-MESSAGING 0.73.0 §3.6.5) The tries left as the app counts them: the count of the last `vault.status` read, less
    /// one for each failed check answered since and for each check sent since that got no answer. With no count read since
    /// the unlock or since the app started it is 0 (it never assumes tries it did not read). Memory only.
    @ObservationIgnored var estimate = 0
    /// Bumped by a lock made here, a wipe and an unlock: a read of the vault's state that finishes after one is dropped.
    @ObservationIgnored var probeEpoch = 0
    /// The unlock under way read the status before the vault opened (``onOpened(afterUnlock:)`` keeps its count); every
    /// unlock attempt starts with it false (``VaultManager``), so it never outlives the unlock that set it.
    @ObservationIgnored var countReadAtUnlock = false
    /// (VAULT-MESSAGING 0.73.0) The member API's `GET /api/vault/status` `state`; nil: no answer.
    @ObservationIgnored let memberState: @MainActor () async -> String?
    /// (VAULT-MESSAGING 0.73.0) A read found the vault locked: the app moves to its locked screen, as for a `vault.locking`.
    @ObservationIgnored let onFoundLocked: @MainActor () -> Void

    /// [ops] the vault's operations, opened when needed; [load] and [persist] the kept state, read by ``loadIfNeeded()``
    /// (never before the first-run cleanup and a pending wipe); [onPassed] the catch-up after a passed check (§3.6.3);
    /// [onRecoveryStatus] each status's `recovery`, with the [mark] read before it.
    public init(
        ops: @escaping @MainActor () async throws -> any OwnerCheckOps,
        load: @escaping @MainActor () throws -> [UInt8]?,
        persist: @escaping @MainActor ([UInt8]) throws -> Void,
        onPassed: @escaping @MainActor () -> Void = {},
        onRecoveryStatus: @escaping @MainActor (RecoveryStatus?, Int) -> Void = { _, _ in },
        now: @escaping @Sendable () -> Date = { Date() },
        mark: @escaping @MainActor () -> Int = { 0 },
        sleep: @escaping LockSleep = realLockSleep,
        timeScale: @escaping @MainActor () -> UInt64 = { 1 },
        notes: FailureNotes = .none,
        memberState: @escaping @MainActor () async -> String? = { nil },
        onFoundLocked: @escaping @MainActor () -> Void = {}
    ) {
        self.ops = ops
        self.load = load
        self.persist = persist
        self.onPassed = onPassed
        self.onRecoveryStatus = onRecoveryStatus
        self.now = now
        self.mark = mark
        self.sleep = sleep
        scaleNow = timeScale
        self.notes = notes
        self.memberState = memberState
        self.onFoundLocked = onFoundLocked
    }

    /// The vault's time scale as this phone last learnt it (STAGING-TIME-SCALE §5.2), for the screens.
    public var timeScale: UInt64 { scaleNow() }

    /// Reads what was kept on the phone, once. A locked iPhone (protected data not available yet) reads nothing and is
    /// tried again by the next call; a file that does not read is no state.
    public func loadIfNeeded() {
        guard !loaded else { return }
        let bytes: [UInt8]?
        do {
            bytes = try load()
        } catch KeysError.unavailable {
            return
        } catch {
            bytes = nil
        }
        loaded = true
        guard let b = bytes, !b.isEmpty, let saved = try? JSONDecoder().decode(Saved.self, from: Data(b)) else { return }
        if saved.viewless != true { ownerCheck = saved.view }
        presenceUnrecorded = saved.presenceUnrecorded
        presenceCheckAt = saved.presenceCheckAt
        heldTs = saved.heldTs
        idleLocked = saved.idleLocked == true ? IdleLocked(afterSeconds: saved.idleAfter) : nil
        idleInForce = saved.idleInForce
        idleAfterKnown = saved.idleAfterKnown
        lockedHere = saved.lockedHere == true
    }

    public func consumeCheckAfterCancel() { checkAfterCancel = false }

    public func consumeUnlockCheckOutcome() { unlockCheckOutcome = nil }

    public func dismissNotices() async throws { notices = [] }

    // MARK: - What the vault tells

    /// Events the manager follows: `vault.held`, `sync.event{owner_check}`, `vault.locking{reason: "owner_check"}`.
    func onEvent(_ m: VaultMessage) {
        // A lock of any reason ends the kept PIN and drops a read finishing after it (VAULT-MESSAGING §3.6.5, 0.73.0).
        if m.type == "vault.locking" {
            forgetUnlockPin()
            probeEpoch += 1
        }
        switch m.type {
        case "vault.held": onHeld(m)
        case "sync.event":
            switch VaultJSON.string(m.object, "kind") {
            // Another device saw a check pass (§3.6.3); the holder learns it from its own answer.
            case "owner_check":
                // A passed check: the idle lock's time moved with the deadline (the vault says it again), and a longer
                // idle-lock value set before it is in force now (§3.6.8).
                checkPassedForIdleLock()
                // Without a new deadline the passed one is not kept: the pass ends the gate, and the status says the next.
                let deadline = Self.instant(VaultJSON.string(m.object, "deadline"))
                notePass(at: m.ts)
                // The event may be older than a try spent here since: it gives none back, in the estimate or on screen (the
                // failures stay), until the status, read after it, says the count.
                update(pass: .elsewhere) { v in
                    v.state = .ok
                    v.deadline = deadline
                    v.waiting = nil
                    v.idleLockAt = nil
                }
                refreshQuietly()
            case "settings.changed": refreshQuietly()
            default: break
            }
        case "vault.locking": locking(reason: VaultJSON.string(m.object, "reason"))
        default: break
        }
    }

    private func locking(reason: String?) {
        // What was kept is read first: it must not replace what is changed here.
        loadIfNeeded()
        switch reason {
        case Self.reasonOwnerCheck:
            markLocked(causeKnown: true)
            lockedHere = true
            saveFlags()
        // (Release L, §3.6.8) It locked itself: said on the unlock screen, with how long past the deadline that was, as the
        // vault last said.
        case Self.reasonIdle:
            idleLocked = IdleLocked(afterSeconds: idleAfterKnown)
            saveFlags()
        // Locked for another reason (the member's own lock, a recovery, a vault that names none): the time of `idle_lock_at`
        // is no reason to say it locked itself.
        default:
            lockedHere = true
            saveFlags()
        }
    }

    private func onHeld(_ m: VaultMessage) {
        guard let n = try? VaultJSON.decode(HeldNotice.self, m.body) else { return }
        // A device keeps the newest by ts (§3.6.3); one from before the latest pass (here or elsewhere) is over.
        if heldTs.map({ m.ts < $0 }) == true || before(m.ts) { return }
        heldTs = m.ts
        gates += 1
        heldNotices += 1
        let base = ownerCheck ?? Self.unknownHeld()
        var v = base
        v.state = base.holdOff(now()) ? .due : .held
        v.deadline = Self.instant(n.deadline) ?? base.deadline
        v.waiting = Self.counts(n.waiting) ?? WaitingCounts()
        // (Release L) A `vault.held` from a release before L says nothing of the idle lock: what was read stays.
        v.idleLockAt = Self.instant(n.idleLockAt) ?? base.idleLockAt
        set(v)
    }

    /// A request was answered `owner_check_required` (§3.6.3): the vault is past its deadline. [answeredAt]: when the vault
    /// answered, on its clock; one from before the latest pass says nothing of the state since.
    func onRequired(answeredAt: Date? = nil) {
        if let answeredAt, before(answeredAt) {
            refreshQuietly()
            return
        }
        // The vault said it is past its deadline: a read of the state sent before, that says open, is stale, whether or not
        // held is shown already. It carries no counts and no deadline: nothing of it is merged into a later answer.
        gates += 1
        if ownerCheck == nil || ownerCheck?.state == .ok {
            var v = ownerCheck ?? Self.unknownHeld()
            v.state = v.holdOff(now()) ? .due : .held
            set(v)
        }
        refreshQuietly()
    }

    /// [ts], on the vault's clock, is before the latest pass known (``passedAt``).
    func before(_ ts: Date) -> Bool { passedAt.map { ts < $0 } == true }

    /// A check passed, here or on another device (an unlock's own included): ``readStatus()`` drops the answers sent before
    /// it. [at]: when, on the vault's clock (nil: not known).
    private func notePass(at: Date?) {
        checkPasses += 1
        if let at, passedAt.map({ at > $0 }) != false { passedAt = at }
    }

    /// The vault opened (an unlock, or the app started with it unlocked): the check is read again. [afterUnlock] false: a
    /// return to the foreground, which keeps the estimate of tries left.
    func onOpened(afterUnlock: Bool = true) {
        // The unlock's own status read (``afterUnlock(pin:password:left:)``) counts: the vault opens after it.
        if afterUnlock, !countReadAtUnlock { forgetEstimate() }
        countReadAtUnlock = false
        endIdleLocked()
        refreshQuietly()
    }

    /// The vault is open again: it no longer is locked by itself.
    func endIdleLocked() {
        loadIfNeeded()
        if idleLocked == nil, !lockedHere { return }
        idleLocked = nil
        lockedHere = false
        saveFlags()
    }

    // MARK: - OwnerCheckRepository

    public func refreshOwnerCheck() async throws { _ = try await readStatus() }

    /// A read that nobody waits for. It takes the ``clears`` of whoever starts it: after a sign-out or a wipe it does nothing.
    func refreshQuietly() {
        let starter = clears
        Task { [weak self] in _ = try? await self?.readStatus(starter: starter) }
    }

    public func check(pin: String, password: String, holdOff: HoldOff?) async throws -> OwnerCheckOutcome {
        forgetUnlockPin()
        return await checkOutcome(pin: pin, password: password, holdOff: holdOff)
    }

    /// [forUnlock]: an unlock's own check (``afterUnlock(pin:password:left:)``, a cancelled recovery's): not counted.
    func checkOutcome(pin: String, password: String, holdOff: HoldOff?, forUnlock: Bool = false) async -> OwnerCheckOutcome {
        let until = holdOff?.until.map(clampHoldOff)
        let cleared = clears
        let spentAtSend = triesSpent
        let token = await beforeLearning?() ?? .none
        var learnedWrite = false
        defer { learningEnded?(token, learnedWrite) }
        // A sign-out or a wipe during the wait: this PIN and password go to no session that stands now.
        guard cleared == clears else { return .failed(.other, code: nil) }
        do {
            let r = try await vault {
                // Opening the session waits too: the PIN and password go only to the session of the one who sent them.
                let o = try await self.ops()
                guard cleared == self.clears else { throw VaultFailure(.other, code: "session_dropped") }
                return try await o.check(
                    pin: pin, password: password, hold: holdOff == nil ? nil : false, holdOffUntil: until.map(Self.format)
                )
            }
            guard cleared == clears else { return .failed(.other, code: nil) }
            // When it passed, on the vault's clock: its deadline less its interval on this vault (scaled; unknown without both).
            let deadline = Self.instant(r.deadline)
            notePass(at: r.intervalSeconds.flatMap { i in
                deadline?.addingTimeInterval(-TimeScale.scaled(Double(i), by: scaleNow()))
            })
            markOpen()
            // A passed check ends the run of failures, but a try spent while it was out (a check that got no answer, a counted
            // operation) may have counted at the vault after it: it is not given back.
            estimate = max(OwnerCheckView.maxFailures - (triesSpent - spentAtSend), 0)
            heldTs = nil
            idleLocked = nil
            lockedHere = false
            checkPassedForIdleLock()
            presenceFromCheck(r)
            set(OwnerCheckView(
                state: .ok,
                deadline: deadline,
                intervalSeconds: r.intervalSeconds ?? ownerCheck?.intervalSeconds ?? OwnerCheckView.maxIntervalSeconds,
                failures: 0,
                hold: r.hold ?? true,
                holdOffUntil: Self.instant(r.holdOffUntil)
            ), pass: forUnlock ? nil : .here)
            onPassed()
            learnedWrite = true
            // A try was spent while it was out: the failures it wrote are the vault's from before, the status says the count.
            if triesSpent != spentAtSend { refreshQuietly() }
            return .passed
        } catch let e as VaultFailure {
            return await failed(e, cleared: cleared)
        } catch {
            return .failed(.other, code: nil)
        }
    }

    public func setCheckInterval(seconds: Int64) async throws {
        guard (OwnerCheckView.minIntervalSeconds...OwnerCheckView.maxIntervalSeconds).contains(seconds) else {
            throw VaultFailure(.other, code: "bad_request")
        }
        try await setSetting(Self.keyInterval, String(seconds))
        // Shortening may move the deadline at once, and may hold the vault (§3.6.2).
        _ = try? await readStatus()
    }

    // MARK: - The idle lock (release L, §3.6.8)

    public func idleLockedNow(_ now: Date) -> IdleLocked? {
        if let idleLocked { return idleLocked }
        guard !lockedHere, let at = ownerCheck?.idleLockAt, now >= at else { return nil }
        return IdleLocked(afterSeconds: idleAfterKnown)
    }

    public func onLockedHere() {
        forgetUnlockPin()
        unlockEpoch += 1
        // A read that finishes after the member's own lock does not mark it.
        probeEpoch += 1
        countReadAtUnlock = false
        loadIfNeeded()
        lockedHere = true
        saveFlags()
    }

    public func refreshIdleLockSetting() async throws {
        let cleared = clears
        let st = try await vault { try await self.ops().settingsGet() }
        // A wipe meanwhile: the setting of the old vault is not kept.
        guard cleared == clears else { return }
        idleLockSetting = st.values[Self.keyIdle].flatMap { Int64($0) }.map(settingOf)
    }

    public func setIdleLockAfter(seconds: Int64) async throws {
        guard IdleLockSetting.choices.contains(seconds) else { throw VaultFailure(.other, code: "bad_request") }
        let cleared = clears
        if idleLockSetting == nil { try? await refreshIdleLockSetting() }
        guard cleared == clears else { return }
        guard idleLockSetting != nil else { throw VaultFailure(.notSupported) }
        try await setSetting(Self.keyIdle, String(seconds), cleared: cleared)
        guard cleared == clears else { return }
        // What is in force is read after the write: a check that passed meanwhile put a longer value in force.
        guard let before = idleLockSetting else { return }
        // The vault keeps the lowest value since the last check (owner decision 2026-10-23): a longer one waits for it.
        let inForce = min(before.inForceSeconds, seconds)
        idleInForce = inForce < seconds ? inForce : nil
        idleLockSetting = IdleLockSetting(seconds: seconds, inForceSeconds: inForce)
        if let v = ownerCheck { set(v) }
        // A shorter value moves the idle lock's time at once.
        _ = try? await readStatus()
    }

    private func settingOf(_ seconds: Int64) -> IdleLockSetting {
        IdleLockSetting(seconds: seconds, inForceSeconds: min(seconds, idleInForce ?? seconds))
    }

    /// A check passed: the value set is the one in force from now on.
    private func checkPassedForIdleLock() {
        // The value set is in force from now on (a longer one set before the check included): the time said at an idle lock
        // is that value as it runs on this vault.
        if let setting = idleLockSetting {
            idleAfterKnown = Int64(TimeScale.scaled(TimeInterval(setting.seconds), by: max(scaleNow(), 1)))
        } else if idleInForce != nil {
            // A longer value waited for this check, but its value is not loaded (a new process that has not read the
            // setting): the time is not known, so the notice says so rather than the shorter value read before.
            idleAfterKnown = nil
        }
        idleInForce = nil
        if let setting = idleLockSetting { idleLockSetting = IdleLockSetting(seconds: setting.seconds) }
    }

    public func turnHoldOn() async throws {
        let cleared = clears
        try await setSetting(Self.keyHold, "true")
        guard cleared == clears else { return }
        update { v in
            v.hold = true
            v.holdOffUntil = nil
        }
        _ = try? await readStatus()
    }

    /// [cleared]: the ``clears`` of the call that asked; a setting is written only to the session it was chosen in.
    private func setSetting(_ key: String, _ json: String, cleared asked: Int? = nil) async throws {
        let cleared = asked ?? clears
        guard cleared == clears else { return }
        // `settings.set` carries no secret and sets the same value again: "Try again" on the root screen resends it.
        try await vault(resend: .setting(key: key, json: json)) {
            let o = try await self.ops()
            guard cleared == self.clears else { return }
            let current = try await o.settingsGet()
            if current.values[key] != json { try await o.settingsSet(version: current.version, set: [(key, json)]) }
        }
    }

    /// Forgets everything (a wipe, a deleted vault); an answer on its way is not kept.
    func clear() {
        forgetUnlockPin()
        unlockEpoch += 1
        clears += 1
        probeEpoch += 1
        countReadAtUnlock = false
        estimate = 0
        loaded = true
        ownerCheck = nil
        markOpen()
        unlockCheckOutcome = nil
        notices = []
        heldTs = nil
        passedAt = nil
        presenceUnrecorded = false
        presenceCheckAt = nil
        checkAfterCancel = false
        idleLocked = nil
        idleInForce = nil
        idleAfterKnown = nil
        lockedHere = false
        idleLockSetting = nil
        try? persist([])
    }

    // MARK: - State

    private static func unknownHeld() -> OwnerCheckView { OwnerCheckView(state: .held, deadline: nil) }

    private func update(pass: OwnerCheckPass? = nil, _ f: (inout OwnerCheckView) -> Void) {
        guard var v = ownerCheck else { return }
        f(&v)
        set(v, pass: pass)
    }

    /// Keeps the idle-lock flags on the phone, with or without a view of the check: a restart before any view was read must
    /// not forget that the vault locked for another reason or by itself.
    private func saveFlags() {
        if let v = ownerCheck { set(v); return }
        loadIfNeeded()
        // A file that cannot be read yet (the iPhone is locked) is not written over.
        guard loaded else { return }
        if let v = ownerCheck { set(v); return }
        persistSaved(Self.unknownHeld(), viewless: true)
    }

    private func persistSaved(_ v: OwnerCheckView, viewless: Bool = false) {
        var saved = Saved(view: v, heldTs: heldTs, presenceUnrecorded: presenceUnrecorded, presenceCheckAt: presenceCheckAt)
        saved.viewless = viewless ? true : nil
        saved.idleLocked = idleLocked != nil
        saved.idleAfter = idleLocked?.afterSeconds
        saved.idleInForce = idleInForce
        saved.idleAfterKnown = idleAfterKnown
        saved.lockedHere = lockedHere
        if let b = try? JSONEncoder().encode(saved) { try? persist(Array(b)) }
    }

    /// [pass]: [view] is the OK of a check counted in ``OwnerCheckView/passes``. The count is stamped here, in the same
    /// step that publishes, so a value built earlier (a slow status read) never publishes a lower one.
    func set(_ view: OwnerCheckView, pass: OwnerCheckPass? = nil) {
        var v = view
        if pass != nil { passCount += 1 }
        v.passes = passCount
        // STAGING-TIME-SCALE §5.2: a new deadline's early warning takes the scale known now; the same deadline keeps the
        // scale it was learnt with.
        let same = v.deadline != nil && v.deadline == ownerCheck?.deadline
        v.timeScale = same ? ownerCheck?.timeScale ?? scaleNow() : scaleNow()
        // Newer than what the file held: the file is not read over it.
        loaded = true
        passing = pass
        ownerCheck = v
        passing = nil
        // Before the deadline the idle lock's time is the deadline plus the value in force (§3.6.8).
        if v.state == .ok, let d = v.deadline, now() < d, let after = v.idleAfterSeconds { idleAfterKnown = after }
        persistSaved(v)
    }

    /// Runs [body] and turns every failure into a ``VaultFailure``.
    func vault<T>(resend: Resend? = nil, _ body: () async throws -> T) async throws -> T {
        try await notes.run(resend: resend, body)
    }
}
