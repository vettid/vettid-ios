import Foundation
import Observation
import VettIDData

/// Why the check screen is open (VAULT-MESSAGING §3.6.5). Mirrors vettid-android `OwnerCheckMode`.
public enum OwnerCheckMode: Equatable, Sendable {
    /// Past the deadline: the app is gated; never dismissible, only the check or locking the vault.
    case gated
    /// The member checks early ("check now"): resets the clock; may be cancelled.
    case voluntary
    /// Turning the hold off, which only a check may do (§3.6.7); may be cancelled.
    case holdOff
}

/// How long the hold stays off (§3.6.7: an optional end date at most 30 days ahead). Mirrors vettid-android
/// `HoldOffChoice`.
public enum HoldOffChoice: CaseIterable, Equatable, Sendable {
    case untilTurnedOn, oneDay, threeDays, oneWeek, thirtyDays

    public var days: Int? {
        switch self {
        case .untilTurnedOn: nil
        case .oneDay: 1
        case .threeDays: 3
        case .oneWeek: 7
        case .thirtyDays: 30
        }
    }
}

/// What the check screen says about the last answer. Mirrors vettid-android `OwnerCheckMessage`.
public enum OwnerCheckMessage: Equatable, Sendable {
    case badPin(checksLeft: Int?)
    case badPassword(checksLeft: Int?)
    case backoff
    /// (VAULT-MESSAGING 0.73.0, 0.73.2 §3.6.5) A check got no answer and may have counted, and the re-read of the vault's
    /// state got none either: [atLeast] tries are left, the fewest that may remain.
    case maybeCounted(atLeast: Int)
    case failed(FailureKind, code: String?)
}

/// (VAULT-MESSAGING 0.73.0 §3.6.5) The vault has probably locked itself (a failed or unanswered check left the estimate of
/// tries at 0) but the app does not know: no check is offered while the vault's state is read again. Mirrors
/// vettid-android `LockWatch`.
public enum LockWatch: Equatable, Sendable {
    /// The ordinary screen.
    case none
    /// "Probably locked, checking": no fields, the check off, "Lock vault" on; the reads run.
    case checking
    /// The reads ended with no answer: "isn't answering", with "Check again" and "Lock vault".
    case silent
}

/// What the gated check shows of what is waiting (§3.6.5). [counts] nil: the vault has not said yet (no `vault.held` and no
/// `owner_check.waiting` so far), which is never shown as zero. [held] nil: the hold is not known either. Mirrors
/// vettid-android `WaitingCardModel`.
public struct WaitingCardModel: Equatable, Sendable {
    public let counts: WaitingCounts?
    public let held: Bool?

    public init(counts: WaitingCounts?, held: Bool?) {
        self.counts = counts
        self.held = held
    }

    /// The waiting card whenever the check gates the app (``OwnerCheckMode/gated``), also while the phone's clock has
    /// passed the deadline before the vault said so (`state` still `ok`); never for a voluntary check or the hold-off.
    public static func of(_ mode: OwnerCheckMode, _ v: OwnerCheckView?, now: Date) -> WaitingCardModel? {
        guard mode == .gated else { return nil }
        let held: Bool? = switch v?.state {
        case nil: nil
        case .held?: true
        case .due?: false
        case .ok?: v?.holdOff(now) == false
        }
        return WaitingCardModel(counts: v?.waiting, held: held)
    }
}

/// (Release L, VAULT-MESSAGING §3.6.8) When the vault locks itself if no check is passed, as it last said: on the gated check
/// (held, or due with the hold off) only; nil for a vault before L, and once that time has passed (a call in progress delays
/// the lock; the line would name a time gone by). Mirrors vettid-android `idleLockAtOf`.
public func idleLockAtOf(_ mode: OwnerCheckMode, _ v: OwnerCheckView?, now: Date) -> Date? {
    guard mode == .gated, let at = v?.idleLockAt, now < at else { return nil }
    return at
}

/// The owner-check screen's state. The PIN is here only from the member's "Check" until the answer; the password only
/// until the answer (§3.6.5: neither entry is kept beyond it). Never printed: the description names no secret. Mirrors
/// vettid-android `OwnerCheckUiState`.
public struct OwnerCheckScreenState: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// A vault PIN is 6–32 digits (§3.6.1: `bad_request` otherwise).
    public static let minPin = 6
    public static let maxPin = 32

    public var mode: OwnerCheckMode = .gated
    public var view: OwnerCheckView?
    public var pin = ""
    public var password = ""
    public var holdOff: HoldOffChoice = .oneWeek
    public var busy = false
    public var message: OwnerCheckMessage?
    /// A running backoff's wait, when the vault said how long.
    public var waitSeconds: Int64 = 0
    /// The check passed: the screen closes.
    public var passed = false
    /// (ANDROID-PLAN 0.1.124 §4 "The owner check's progress"; IOS-PLAN §4.17) The check passed with the presence recorded:
    /// the green tick and "Check passed" are held (``passedTickHold(voiceOver:)``), then ``OwnerCheckActions/tickShown()``
    /// closes the screen.
    public var passedTick = false
    /// A check that passed had its answer dropped for the member's Lock vault, and that lock failed: the lock's failure stays
    /// in view with Lock vault and Continue (``OwnerCheckViewModel/acknowledgePresence()``), no entries.
    public var passedLockFailed = false
    /// (ANDROID-PLAN 0.1.124) The member's Lock vault failed while a check whose answer is dropped was still out: no second
    /// check goes alongside it until that one has returned.
    public var awaitingDropped = false
    public var locking = false
    /// (Release R, §11.14.5) The vault could not record that the member was here: the presence notice.
    public var presenceUnrecorded = false
    /// The check passed with the presence not recorded: the screen stays with the notice until the member goes on.
    public var passedUnrecorded = false
    /// (STAGING-TIME-SCALE §5.2) The vault's time scale: the screen shows the scaled waits, and on staging its note.
    public var timeScale: UInt64 = 1
    /// (IOS-PLAN §6.6; VAULT-MESSAGING §3.6.5 "Ask only for what is used") The unlock's PIN was accepted and the check after
    /// it failed on the password (or backed off): the PIN is kept in ``pin`` only while this screen is in front, and only the
    /// password is asked for, with "Check in".
    public var pinKept = false
    /// The tries left after the wrong password that followed the unlock (``pinKept``): the approved line under the counts.
    public var unlockedWrong: Int?
    /// The check after the unlock ran into a backoff (``pinKept``): the vault is open, the password is asked for.
    public var unlockedOpen = false
    /// The vault locked after ten wrong checks (§3.6.4): the lock text, and no check is sent.
    public var locked = false
    /// (VAULT-MESSAGING 0.73.0 §3.6.5) ``locked`` was found by a read, and the cause is not known: the locked line, not the
    /// ten-checks text.
    public var lockCauseUnknown = false
    /// (VAULT-MESSAGING 0.73.0 §3.6.5) The vault has probably locked itself and the app is checking.
    public var watch: LockWatch = .none

    public init(mode: OwnerCheckMode = .gated, view: OwnerCheckView? = nil, timeScale: UInt64 = 1) {
        self.mode = mode
        self.view = view
        self.timeScale = timeScale
    }

    /// What the member waits between checks: the interval (real units) at the vault's time scale.
    public var intervalText: String {
        TimeScales.text(TimeInterval(view?.intervalSeconds ?? OwnerCheckView.maxIntervalSeconds), by: timeScale)
    }

    /// The presence notice's quiet period (§11.14.5) at the vault's time scale on a scaled vault ("3 hours" on staging);
    /// nil in real time, where the notice says the approved "three days" (the owner's decision of 2026-10-19).
    public var scaledQuietText: String? { TimeScales.scaledText(TimeScales.recoveryQuiet, by: timeScale) }

    /// "Staging: 1 day = 1 hour" on a staging vault; nil otherwise.
    public var stagingNote: String? { TimeScales.stagingNote(timeScale) }

    /// Whether the check may be sent now (the PIN's length is the keypad's, checked by the screen).
    public var entriesAllowed: Bool {
        !busy && !locking && !locked && watch == .none && waitSeconds == 0 && !passedTick && !awaitingDropped
            && !passedLockFailed
    }

    /// (ANDROID-PLAN 0.1.124) A check is with the vault: "Checking with your vault…" in place of the entries, no Check and no
    /// Cancel (Lock vault, where offered, stays enabled), and the back gestures are off (the request cannot be taken back).
    /// Also while a check whose answer is dropped is still out after a failed Lock vault (``awaitingDropped``): no second
    /// check can go, and the screen says why rather than leaving Check off without a word.
    public var checking: Bool { (busy || awaitingDropped) && !locked && watch == .none }

    /// (ANDROID-PLAN 0.1.124) A check is out or its tick shows: a check coming due waits for this one
    /// (``OwnerCheckViewModel/onOut``).
    public var out: Bool { checking || passedTick }

    /// "Lock vault" is the secondary action when gated, and in every mode while the vault is probably locked
    /// (VAULT-MESSAGING 0.73.0 §3.6.5).
    public var lockOffered: Bool { mode == .gated || watch != .none }

    /// A check that can be left (not gated) keeps its "Cancel", in the navigation bar, beside "Lock vault" while the reads
    /// run.
    public var cancelBesideLock: Bool { mode != .gated && watch != .none }

    public var submitAllowed: Bool { entriesAllowed && !locked && pin.count >= Self.minPin && !password.isEmpty }

    /// The checks left before the vault locks, to show: from the last answer, else from what the vault said. None on the held
    /// failure after a dropped pass (``passedLockFailed``): the vault recorded that pass, so a count is from before it.
    public var checksLeft: Int? {
        if passedLockFailed { return nil }
        switch message {
        case .badPin(let left), .badPassword(let left): return left
        default: return view.flatMap { $0.failures > 0 ? $0.checksLeft : nil }
        }
    }

    public var description: String {
        "OwnerCheckScreenState(mode: \(mode), busy: \(busy), message: \(message.map { "\($0)" } ?? "nil"), "
            + "wait: \(waitSeconds), passed: \(passed), tick: \(passedTick))"
    }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [:]) }
}

/// What the check screen can ask for: ``OwnerCheckViewModel``, or ``NoOwnerCheckActions`` in previews and the screen
/// catalog. Mirrors vettid-android `OwnerCheckActions`.
@MainActor
public protocol OwnerCheckActions: AnyObject, Sendable {
    /// The PIN from the keypad, handed over once, right before ``submit()``.
    func setPin(_ v: String)
    func setPassword(_ v: String)
    func setHoldOff(_ choice: HoldOffChoice)
    func submit()
    func lockVault()
    /// After a check that passed with the presence notice: the member read it; the screen closes.
    func acknowledgePresence()
    /// (ANDROID-PLAN 0.1.124) The "Check passed" tick was held for its time: the screen closes.
    func tickShown()
    /// The app left the foreground or the iPhone is locking: typed secrets are dropped.
    func forgetSecrets()
    /// (VAULT-MESSAGING 0.73.0 §3.6.5) "Check again" after "isn't answering": the same reads, no check sent.
    func checkAgain()
}

/// Actions that do nothing: the screen rendered with sample states.
@MainActor
public final class NoOwnerCheckActions: OwnerCheckActions {
    public init() {}

    public func setPin(_ v: String) {}
    public func setPassword(_ v: String) {}
    public func setHoldOff(_ choice: HoldOffChoice) {}
    public func submit() {}
    public func lockVault() {}
    public func acknowledgePresence() {}
    public func tickShown() {}
    public func forgetSecrets() {}
    public func checkAgain() {}
}

/// The daily owner check (VAULT-MESSAGING §3.6.5): the PIN and the credential password on one screen, sent together in
/// one `vault.owner-check`, both dropped from memory once the vault answered. Shows which entry was wrong, the checks left
/// before the vault locks (10 − `failures`) and a running backoff; while the vault is held, only the `vault.held` counts
/// and the lock action besides (the held screen). Turning the hold off rides on a check (§3.6.7). Mirrors vettid-android
/// `OwnerCheckViewModel`.
@MainActor
@Observable
public final class OwnerCheckViewModel: OwnerCheckActions {
    public internal(set) var state: OwnerCheckScreenState {
        // Told in the same change that sends the check, with no update in between; on the answer, with its message; and
        // when the message changes while no check is out (the member typing again clears it).
        didSet {
            if state.out != oldValue.out || (!state.out && state.message != oldValue.message) { onOut?(state.out) }
        }
    }
    /// (ANDROID-PLAN 0.1.124) Called when ``OwnerCheckScreenState/out`` changes, and when the message changes while no check
    /// is out: the shell holds a check coming due back while an asked check is out, and keeps its last failure.
    @ObservationIgnored public var onOut: (@MainActor (Bool) -> Void)?

    @ObservationIgnored let repo: any OwnerCheckRepository
    @ObservationIgnored private let vault: any VaultRepository
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored let tick: @Sendable () async throws -> Void
    /// The monotonic clock a wait's countdown reads (``WaitDeadline``); tests move it.
    @ObservationIgnored let waitNow: @Sendable () -> ContinuousClock.Instant
    @ObservationIgnored private let followers = TaskBag()
    @ObservationIgnored var ticker: Task<Void, Never>?
    @ObservationIgnored private var work: [Int: Task<Void, Never>] = [:]
    @ObservationIgnored private var nextWork = 0
    /// How many times the app had left the front when the screen last looked (``OwnerCheckRepository/leftFront``).
    @ObservationIgnored private var leftFrontSeen = 0
    /// (VAULT-MESSAGING 0.73.0 §3.6.5) The waits between the reads while the vault is probably locked.
    @ObservationIgnored let readWait: @Sendable (Duration) async throws -> Void
    /// The schedule of reads; a read started by a reconnect or a return to the foreground; the one re-read after an
    /// unanswered check from the unlock.
    @ObservationIgnored var watchTask: Task<Void, Never>?
    @ObservationIgnored var triggerTask: Task<Void, Never>?
    @ObservationIgnored var followUpTask: Task<Void, Never>?
    /// The read running or last started: the next waits for it (one read at a time).
    @ObservationIgnored var lastRead: Task<Void, Never>?
    /// (ANDROID-PLAN 0.1.124) Counts what ends the screen's interest in a check sent: the member's Lock vault, the screen
    /// leaving (``cancel()``) and a new start (``start(_:carried:wait:)``). A check's answer is applied only while the count
    /// is the one taken when it was sent.
    @ObservationIgnored var checkSeq = 0
    /// How many checks were sent and have not returned (their answers used or dropped): more than one once a check whose
    /// answer is dropped is still out when the screen sends another (after leaving and coming back, say).
    @ObservationIgnored var checksOut = 0
    /// Counts the member's presses of Lock vault, and the screen's starts and ends: each lock's number ties a pass it dropped
    /// to that lock's failure, and a lock's failure is shown only while its number is the last (a lock from before a new
    /// start or a cancel writes nothing into the fresh screen).
    @ObservationIgnored var lockSeq = 0
    /// The lock whose press drops the answers coming now (nil once the screen left or started again).
    @ObservationIgnored var droppingLock: Int?
    /// The lock that dropped a check which passed: the vault recorded the pass.
    @ObservationIgnored var passDroppedBy: Int?
    /// The lock that failed last (the vault is still open).
    @ObservationIgnored var failedLock: Int?
    /// Counts the trigger reads started (``readNowIfWatching()``).
    @ObservationIgnored var triggers = 0
    /// The reconnects seen (``OwnerCheckRepository/relayReconnects``).
    @ObservationIgnored private var reconnectsSeen = 0

    public init(
        repo: any OwnerCheckRepository,
        vault: any VaultRepository,
        now: @escaping @Sendable () -> Date = { Date() },
        tick: @escaping @Sendable () async throws -> Void = { try await Task.sleep(for: .seconds(1)) },
        readWait: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        waitNow: @escaping @Sendable () -> ContinuousClock.Instant = { .now }
    ) {
        self.repo = repo
        self.vault = vault
        self.now = now
        self.tick = tick
        self.readWait = readWait
        self.waitNow = waitNow
        state = OwnerCheckScreenState(view: repo.ownerCheck, timeScale: repo.timeScale)
        followers.add(follow(self, read: { $0.repo.ownerCheck }, apply: { $0.state.view = $1 }))
        followers.add(follow(self, read: { $0.repo.presenceUnrecorded }, apply: { $0.state.presenceUnrecorded = $1 }))
        // IOS-PLAN §6.6: the PIN kept for the password-only retry is forgotten when the app leaves the front (the app, not
        // this screen); then the same screen asks for both. Counted, so that a quick out-and-back is not missed.
        leftFrontSeen = repo.leftFront
        followers.add(follow(self, read: { $0.repo.leftFront }, apply: { vm, n in
            if n != vm.leftFrontSeen || !vm.repo.inFront { vm.dropKeptPin() }
            vm.leftFrontSeen = n
        }))
        // VAULT-MESSAGING §3.6.4: the tenth failed check locks the vault, whether or not `vault.locking` has arrived.
        followers.add(follow(
            self, read: { $0.repo.lockedByOwnerCheck }, apply: { if $1 { $0.enterLocked() } else { $0.leaveLocked() } }
        ))
        followers.add(follow(self, read: { $0.repo.lockCauseUnknown }, apply: { $0.state.lockCauseUnknown = $1 }))
        // (VAULT-MESSAGING 0.73.0 §3.6.5) A relay reconnect and a return to the foreground read the vault's state again
        // while it is probably locked.
        reconnectsSeen = repo.relayReconnects
        followers.add(follow(self, read: { $0.repo.relayReconnects }, apply: { vm, n in
            if n != vm.reconnectsSeen { vm.readNowIfWatching() }
            vm.reconnectsSeen = n
        }))
        followers.add(follow(self, read: { $0.repo.inFront }, apply: { if $1 { $0.readNowIfWatching() } }))
    }

    /// The accepted PIN, the password and the lines that depend on them go; the screen asks for both again (not once
    /// locked: the screen then keeps its button's label, off).
    private func dropKeptPin() {
        state.pin = ""
        state.password = ""
        if !state.locked { state.pinKept = false }
        state.unlockedOpen = false
    }

    /// Locked by failed checks: only the lock text shows, never "Your vault is unlocked" beside it, and no check is sent.
    /// The entries go; "Check in" stays, off (§3.6.5).
    func enterLocked() {
        stopReads()
        state.watch = .none
        state.locked = true
        // No "Try again in …" beside the lock: a backoff's countdown ends with it (``startBackoff(_:)`` starts none while
        // locked).
        ticker?.cancel()
        state.waitSeconds = 0
        // Nothing passed is left to go on from: the presence notice and a held pass go with the lock.
        state.passedUnrecorded = false
        state.passedLockFailed = false
        // A pass whose tick was showing is not a success any more: the tick goes (the flow's timer, keyed on it, ends with
        // it), and its end closes nothing (``tickShown()``).
        state.passedTick = false
        dropKeptPin()
        state.unlockedWrong = nil
        state.message = nil
    }

    /// Open again: nothing kept from before the lock.
    private func leaveLocked() {
        guard state.locked else { return }
        state.locked = false
        state.pinKept = false
    }

    deinit {
        followers.cancelAll()
        ticker?.cancel()
        watchTask?.cancel()
        triggerTask?.cancel()
        followUpTask?.cancel()
    }

    @discardableResult
    func launch(_ body: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let id = nextWork
        nextWork += 1
        let t = Task { [weak self] in
            await body()
            self?.work[id] = nil
        }
        work[id] = t
        return t
    }

    /// TEST ONLY: returns once the model's tasks have run.
    func settle() async {
        for _ in 0..<50 {
            await Task.yield()
            while let (id, task) = work.first {
                await task.value
                work[id] = nil
            }
        }
    }

    /// Opens the screen for [mode], with nothing entered; a check sent right after an unlock says how it went.
    /// [carried]: the last answer of the check the member had asked for, which this gated one replaced while it was out
    /// (said here, since the asked screen that would have said it is gone).
    /// [wait]: the deadline of a backoff the asked check ran into (the shell keeps it on the monotonic clock): the gated
    /// check counts down to the same moment rather than from zero, however late it appears; at most
    /// ``VaultFailures/maxRetryAfterSeconds`` from now. (chosen; not in the spec: how the iPhone's two flows keep Android's
    /// one view model's backoff)
    public func start(_ mode: OwnerCheckMode, carried: OwnerCheckMessage? = nil, wait: WaitDeadline? = nil) {
        // A check sent before this start is not this screen's any more: its answer is dropped.
        checkSeq += 1
        lockSeq += 1
        droppingLock = nil
        passDroppedBy = nil
        failedLock = nil
        ticker?.cancel()
        stopReads()
        let after = repo.unlockCheckOutcome
        repo.consumeUnlockCheckOutcome()
        state = OwnerCheckScreenState(mode: mode, view: repo.ownerCheck, timeScale: repo.timeScale)
        state.message = after.flatMap(Self.message) ?? carried
        state.presenceUnrecorded = repo.presenceUnrecorded
        // A check that failed on the password right after the unlock: the PIN is kept, the password asked (§3.6.5).
        let retry = mode == .gated && (after.map(Self.isRetry) ?? false)
        let kept = retry ? repo.takeUnlockPin() : nil
        if let kept {
            state.pin = kept
            state.pinKept = true
            if case .badPassword(let left, _)? = after, let left, left > 0 {
                state.unlockedWrong = left
                state.message = nil
            }
            if case .backoff? = after { state.unlockedOpen = true }
        }
        if repo.lockedByOwnerCheck {
            // The unlock's check locked it: its "Check in", off, under the lock text (§3.6.5).
            if after != nil { state.pinKept = true }
            enterLocked()
        }
        if case .backoff(let seconds)? = after {
            startBackoff(seconds)
        } else if let wait {
            startBackoff(until: wait)
        }
        if mode == .gated, let after { followUp(after) }
        launch { [repo] in try? await repo.refreshOwnerCheck() }
    }

    /// Leaves the screen without a check (not while gated): forgets what was entered.
    public func cancel() {
        // A check still out keeps ``checkOut`` until it returns: a lock that fails meanwhile still waits for it.
        checkSeq += 1
        lockSeq += 1
        droppingLock = nil
        passDroppedBy = nil
        failedLock = nil
        ticker?.cancel()
        stopReads()
        let s = state
        state = OwnerCheckScreenState(mode: s.mode, view: s.view)
        state.presenceUnrecorded = s.presenceUnrecorded
    }

    /// The member goes on from a pass that is not closed by itself: the presence notice, or a failed Lock vault after a
    /// dropped pass (``OwnerCheckScreenState/passedLockFailed``). Never once the vault locked: there is no pass to go on
    /// from; nor while the member's Lock vault is on its way: the screen waits for what that lock does.
    public func acknowledgePresence() {
        guard !state.locked, !state.locking else { return }
        if state.passedUnrecorded || state.passedLockFailed { state.passed = true }
    }

    public func tickShown() {
        if state.passedTick { state.passed = true }
    }

    public func setPin(_ v: String) {
        state.pin = String(v.filter { $0.isASCII && $0.isNumber }.prefix(OwnerCheckScreenState.maxPin))
        state.message = nil
    }

    public func setPassword(_ v: String) {
        state.password = v
        state.message = nil
    }

    public func setHoldOff(_ choice: HoldOffChoice) { state.holdOff = choice }

    public func forgetSecrets() { dropKeptPin() }

    public func submit() {
        let s = state
        guard s.submitAllowed else {
            // Refused here: a PIN handed over for it does not stay in memory (the one kept for the retry stays).
            if !s.pinKept { state.pin = "" }
            return
        }
        let holdOff: HoldOff? = s.mode == .holdOff
            ? HoldOff(until: s.holdOff.days.map { now().addingTimeInterval(Double($0) * 86_400) }) : nil
        state.busy = true
        state.message = nil
        // §3.6.5: the entries are not kept past the send (the unlock's kept PIN stays for another password-only try).
        state.password = ""
        if !s.pinKept { state.pin = "" }
        let away = repo.leftFront
        let seq = checkSeq
        checksOut += 1
        launch { [self] in
            let r = await checkOutcome(pin: s.pin, password: s.password, holdOff: holdOff)
            checksOut -= 1
            // (ANDROID-PLAN 0.1.124) The member locked the vault (or the screen left) while the check was out: its answer is
            // dropped, and nothing that follows from it runs; a check held back for it may go now.
            // A dropped answer takes everything that follows from it, its backoff's countdown and the probably-locked
            // watch included: the member chose to lock, or left, and a check after it reads the vault's state afresh.
            guard seq == checkSeq else {
                if checksOut == 0 { state.awaitingDropped = false }
                if r == .passed, let lock = droppingLock {
                    passDroppedBy = lock
                    holdAfterDroppedPass()
                }
                return
            }
            let probe = await rereadIfUnanswered(r)
            guard seq == checkSeq else { return }
            answered(r, probe, away: away)
        }
    }

    public func lockVault() {
        guard !state.locking, !state.passedTick else { return }
        // (ANDROID-PLAN 0.1.124) Lock vault stays enabled while a gated check is with the vault: that check's answer, when it
        // comes, is dropped (the member chose to lock).
        checkSeq += 1
        // The check no longer counts as with the vault: the lock is what the screen waits for now (as vettid-android).
        state.busy = false
        state.locking = true
        lockSeq += 1
        let lock = lockSeq
        droppingLock = lock
        // The kept PIN goes with the lock; a lock that fails leaves the screen asking for both again.
        dropKeptPin()
        // The member's lock ends the reads: a result that came after it must not say the vault locked for another reason.
        stopReads()
        let watching = state.watch != .none
        launch { [self] in
            do {
                try await vault.lock()
            } catch {
                // A lock from before a new start or a cancel: the screen it was pressed on is gone.
                guard lock == lockSeq else { return }
                // One change of the state (the shell is told once).
                var s = state
                // The lines that went with the kept PIN go too: the screen asks for both, with "Check" on once they are typed.
                s.locking = false
                s.unlockedWrong = nil
                // (ANDROID-PLAN 0.1.124: "A vault.lock that fails shows today's notice and retry") Never silent: the failure's
                // notice, with Lock vault offered again.
                let f = error as? VaultFailure
                s.message = .failed(f?.kind ?? .other, code: f?.code)
                // A check still out (its answer dropped) holds back a second one until it returns.
                s.awaitingDropped = checksOut > 0
                state = s
                failedLock = lock
                holdAfterDroppedPass()
                // Still probably locked: the reads go on.
                if watching, !state.locked, !state.passedLockFailed { runReads() }
            }
        }
    }

    /// A check that passed had its answer dropped for the member's Lock vault, and that same lock failed (in either order):
    /// the vault recorded the pass and is open. The screen no longer asks for the PIN and the password the vault does not
    /// need, and keeps the lock's failure in view, with Lock vault again and Continue to go on; never closed by itself, so
    /// the failure is never silent. No tick: the member asked to lock, not to be told the check passed. (chosen; not in the
    /// spec)
    private func holdAfterDroppedPass() {
        guard let lock = passDroppedBy, lock == failedLock, !state.locking, !state.locked else { return }
        passDroppedBy = nil
        stopReads()
        var s = state
        s.awaitingDropped = false
        s.watch = .none
        s.passedLockFailed = true
        state = s
    }
}
