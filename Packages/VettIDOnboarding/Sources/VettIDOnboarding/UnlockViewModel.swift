import Foundation
import Observation
import VettIDData

/// The vault unlock (VAULT-MESSAGING §11.4): first the release check (§11.10.6: refuse an older release, announce a newer
/// one before the PIN, offer the newest active release; IOS-PLAN ID8: refuse a release before R), then the PIN, the
/// enclave's answer and its backoff (§11.8), the recovery-pending refusal (§11.11.4) and the state-rollback warning
/// (§13.2). An unlock the vault did not recognise (an unreadable result), or a phone that no longer holds the vault's keys
/// (`device_secret`), offers "Erase VettID from this phone", only after a confirmation; a phone sent here by repeated
/// relay refusals is told so, and the refusals alone offer nothing. A vault past its owner-check deadline, or locked after
/// ten failed checks, asks for the password with the PIN (§3.6.5). What's new above the offer is information only: it
/// never holds the unlock up. Mirrors vettid-android `UnlockViewModel`.
@MainActor
@Observable
public final class UnlockViewModel: UnlockActions {
    public private(set) var state: UnlockState

    @ObservationIgnored let vault: any VaultRepository
    @ObservationIgnored let account: any AccountRepository
    @ObservationIgnored private let releaseNotes: (any ReleaseNotesRepository)?
    @ObservationIgnored private var notesTask: Task<Void, Never>?
    /// One second of a countdown (a virtual clock in the tests).
    @ObservationIgnored private let tick: @Sendable () async throws -> Void
    /// The wall clock the owner check's times are judged against (a virtual one in the tests).
    @ObservationIgnored let now: @Sendable () -> Date
    /// A wait of the given length before the owner check's times are judged again (a virtual clock in the tests).
    @ObservationIgnored let recheck: @Sendable (Duration) async throws -> Void
    @ObservationIgnored let ownerRepo: (any OwnerCheckRepository)?
    /// Whether the screen is shown (``setVisible(_:)``): only then are the times judged again as time passes.
    @ObservationIgnored var visible = false
    @ObservationIgnored var judging: Task<Void, Never>?
    @ObservationIgnored private let followers = TaskBag()
    @ObservationIgnored private let countdowns = TaskBag()
    @ObservationIgnored private var ticker: Task<Void, Never>?
    @ObservationIgnored private var serviceTicker: Task<Void, Never>?
    @ObservationIgnored private var work: [Int: Task<Void, Never>] = [:]
    @ObservationIgnored private var nextWork = 0
    /// The unlock being sent, the timer that says the wait is long, and whether the member cancelled the wait.
    @ObservationIgnored private var attemptTask: Task<Void, Never>?
    @ObservationIgnored private var slowTimer: Task<Void, Never>?
    /// Counts the attempts: a task of an earlier one (cancelled, or slow to notice it) changes nothing.
    @ObservationIgnored private var attemptGeneration = 0
    /// How long an unlock waits before the screen says the vault may be starting.
    @ObservationIgnored private let slowAfter: @Sendable () async throws -> Void
    /// How long the release check may go with no sign of progress before it is given up and "Try again" is offered: a read
    /// that never answers does not leave "Checking your vault's software" on the screen with no keypad and no way on.
    /// Progress is the check's start and each `release_starting` while the routed release starts (a cold start takes 2-3
    /// minutes, VAULT-RELEASES §8.6; that wait is bounded by `MemberApiClient.maxStartTotal`), so a starting release is
    /// waited for, with the screen saying so. Longer than one request's own timeout (the system's 60 s, with up to 8 s
    /// waiting for a network), so a slow request ends with its own error first. (chosen; not in the spec)
    @ObservationIgnored private let preflightDeadline: @Sendable () async throws -> Void
    /// The release check under way and its watchdog; a check of an earlier generation (superseded, or given up) changes
    /// nothing.
    @ObservationIgnored private var preflightTask: Task<Void, Never>?
    @ObservationIgnored private var deadlineTimer: Task<Void, Never>?
    @ObservationIgnored private var preflightGeneration = 0

    public init(
        vault: any VaultRepository,
        account: any AccountRepository,
        ownerCheck: (any OwnerCheckRepository)? = nil,
        releaseNotes: (any ReleaseNotesRepository)? = nil,
        now: @escaping @Sendable () -> Date = { Date() },
        tick: @escaping @Sendable () async throws -> Void = { try await Task.sleep(for: .seconds(1)) },
        recheck: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        slowAfter: @escaping @Sendable () async throws -> Void = { try await Task.sleep(for: .seconds(10)) },
        preflightDeadline: @escaping @Sendable () async throws -> Void = {
            try await Task.sleep(for: .seconds(UnlockViewModel.preflightDeadlineSeconds))
        }
    ) {
        self.slowAfter = slowAfter
        self.preflightDeadline = preflightDeadline
        self.vault = vault
        self.account = account
        self.releaseNotes = releaseNotes
        self.tick = tick
        self.now = now
        self.recheck = recheck
        ownerRepo = ownerCheck
        let hint = account.account?.emailHint
        state = UnlockState(email: hint?.isEmpty == false ? hint : nil, phoneSecret: vault.usesPhoneSecret)
        retryPreflight()
        followers.add(follow(self, read: { $0.vault.refusedByVault }, apply: { $0.state.refused = $1 }))
        followers.add(follow(self, read: { $0.vault.lockNotice }, apply: { $0.state.lock = $1 }))
        followers.add(follow(self, read: { $0.vault.transferKeptSince }, apply: { $0.state.keptTransfer = $1 != nil }))
        followers.add(follow(self, read: { $0.vault.timeScale }, apply: { $0.state.timeScale = $1 }))
        followers.add(follow(self, read: { $0.vault.finishMoveFailure }, apply: { $0.state.moveFailure = $1 }))
        // §11.14.9 "A lost answer" step 5: the previous PIN, then the new one.
        followers.add(follow(self, read: { $0.vault.unlockPinStep }, apply: { $0.state.pinStep = $1 }))
        followers.add(follow(self, read: { $0.vault.releaseUpdateHeld }, apply: { $0.state.updateHeld = $1 }))
        followers.add(follow(self, read: { $0.vault.unconfirmedMove }, apply: { $0.state.moveUnconfirmed = $1 }))
        if let ownerCheck {
            // (vettid-android #460) One judgment for this follower, the loop and the tap: ``judged(_:at:)``. A change of
            // the owner check starts the loop again (it stops when no time is ahead), once the screen is shown.
            followers.add(follow(
                ownerCheck,
                read: { Self.judged($0, at: now()) },
                apply: { [weak self] _, j in
                    self?.ownerCheck(due: j.due, lockedByChecks: j.locked, idleLocked: j.idle)
                    self?.startJudging()
                }
            ))
        }
    }

    /// ``preflightDeadline``'s length in the app.
    public nonisolated static let preflightDeadlineSeconds: Double = 90

    deinit {
        deadlineTimer?.cancel()
        judging?.cancel()
        followers.cancelAll()
        countdowns.cancelAll()
        notesTask?.cancel()
    }

    /// The owner check's state, from its repository (the vault past its deadline, locked after ten checks, or (release L,
    /// §3.6.8) locked by itself because no check was passed in time: said here, with the unlock and the check on one screen).
    func ownerCheck(due: Bool, lockedByChecks: Bool, idleLocked: IdleLocked? = nil) {
        state.checkDue = due || lockedByChecks || idleLocked != nil
        state.lockedByOwnerCheck = lockedByChecks
        state.idleLocked = idleLocked
    }

    // MARK: - Tasks

    @discardableResult
    private func launch(_ body: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let id = nextWork
        nextWork += 1
        let task = Task { [weak self] in
            await body()
            self?.work[id] = nil
        }
        work[id] = task
        return task
    }

    /// TEST ONLY: returns once the model's tasks and the reactions to the repositories' changes have run.
    func settle() async {
        for _ in 0..<50 {
            await Task.yield()
            while let (id, task) = work.first {
                await task.value
                work[id] = nil
            }
            await notesTask?.value
        }
    }

    // MARK: - The release check

    public func retryPreflight() {
        if state.serviceWaitSeconds > 0 { return }
        // The result of an earlier check goes too: no PIN is asked for until this one has verified the vault's software.
        // So does an open erase confirmation: it does not come back by itself.
        let ticked = state.preflight?.offer
        state.loading = true
        state.preflightError = nil
        state.preflight = nil
        state.checkStarting = false
        // §6.7.1: a phone without a usable user_guid is told that it cannot open the vault (recover or erase) as soon as
        // the release check has answered (an ended release or a rollback wins), with no PIN asked; nothing will ever add
        // one.
        state.noUserGuid = !vault.userGuidUsable
        // On a phone with no usable user_guid the only message is a failed erase's (no keypad clears it): not kept past a new
        // check, which may offer no erase.
        if state.noUserGuid { state.message = nil }
        state.keysGone = false
        state.earlierSecret = false
        state.eraseConfirm = false
        preflightGeneration += 1
        let generation = preflightGeneration
        preflightTask?.cancel()
        startDeadline(generation)
        preflightTask = launch { [self] in
            let result: Result<PreflightInfo, any Error>
            do {
                result = .success(try await vault.preflight(onStarting: startingHeard(generation)))
            } catch {
                result = .failure(error)
            }
            // Superseded by a new check, or given up by the watchdog: its answer changes nothing.
            guard generation == preflightGeneration else { return }
            deadlineTimer?.cancel()
            state.checkStarting = false
            // Whatever the check's answer: the erase is offered only once it is known whether recover-only wins.
            defer { state.keysGone = state.keysGone || state.noUserGuid }
            do {
                let p = try result.get()
                state.loading = false
                state.preflight = p
                // A tick is for the offer it was given on: another release or PCR0 (or none) clears it; the same offer
                // read again keeps it.
                if ticked == nil || p.offer != ticked || p.rollback { state.approveOffer = false }
                state.notes = nil
                loadNotes(p)
            } catch let e as VaultFailure {
                state.loading = false
                state.preflightError = e.kind
                state.approveOffer = false
                if e.kind == .servicePaused { startServiceWait(e.retryAfterSeconds) }
            } catch {
                // Any other failure is a check that did not answer too: "Try again" (never a screen with no way on).
                state.loading = false
                state.preflightError = .other
                state.approveOffer = false
            }
        }
    }

    /// A routed release that starts, heard by the release check of [generation]: progress, so the deadline starts again, and
    /// the screen says the vault is starting.
    private func startingHeard(_ generation: Int) -> @Sendable (Int) -> Void {
        { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, generation == preflightGeneration, state.loading else { return }
                state.checkStarting = true
                startDeadline(generation)
            }
        }
    }

    /// (Re)starts the watchdog of the release check of [generation]: with no progress for ``preflightDeadline``, the check is
    /// given up as one that did not answer ("Try again"; a retry starts a new check, which waits again), and its late answer
    /// changes nothing. The check stops being waited for; what it waits on (a session opening shared with other callers)
    /// may go on.
    private func startDeadline(_ generation: Int) {
        deadlineTimer?.cancel()
        deadlineTimer = Task { [weak self, preflightDeadline] in
            guard (try? await preflightDeadline()) != nil, !Task.isCancelled else { return }
            guard let self, generation == preflightGeneration, state.loading else { return }
            preflightGeneration += 1
            preflightTask?.cancel()
            state.loading = false
            state.checkStarting = false
            // As a check that did not answer (not mapped to a clock off: nothing answered to say so).
            state.preflightError = .noResponse
            state.approveOffer = false
            state.keysGone = state.keysGone || state.noUserGuid
        }
    }

    /// What's new for the offer: information only, it never holds the unlock up.
    private func loadNotes(_ p: PreflightInfo) {
        guard let offer = p.offer, !p.rollback, let repo = releaseNotes else { return }
        notesTask?.cancel()
        notesTask = Task { [weak self] in
            let n = await repo.whatsNew(target: offer, between: p.between)
            guard !Task.isCancelled, let self, self.state.preflight?.offer == offer else { return }
            self.state.notes = n
        }
    }

    public func acknowledgeUpdate() { state.updateAcknowledged = true }

    public func setApproveOffer(_ approve: Bool) { state.approveOffer = approve }

    // MARK: - The PIN and the password

    public func setPin(_ v: String) {
        if state.cancelPinNeeded, !v.isEmpty { state.cancelPinTyped = true }
        state.pin = String(v.filter { $0.isASCII && $0.isNumber }.prefix(UnlockState.maxPin))
        state.message = nil
    }

    public func setPassword(_ v: String) {
        state.password = v
        state.message = nil
    }

    public func forgetSecrets() {
        state.pin = ""
        state.password = ""
    }

    public func submit() {
        if state.returnAsksPin { return returnWithPin() }
        // While a recovery is pending only its cancel is sent (``cancelRecoveryAndUnlock()``): a plain unlock would only be
        // answered `recovery_pending` again, and nothing should turn into the cancel without the member choosing it.
        guard !state.recoveryPending else { return }
        attempt(.unlock(cancelRecovery: false))
    }

    public func cancelRecoveryAndUnlock() {
        // Refused here: a PIN typed for it does not stay in memory (the kept one does, for the next tap).
        guard state.cancelAllowed else {
            if state.cancelPinNeeded { state.pin = "" }
            return
        }
        attempt(.unlock(cancelRecovery: true))
    }

    public func submitEarlierSecret() {
        guard state.keysGone, state.earlierSecretOffered else {
            state.pin = ""
            return
        }
        attempt(.earlierSecret)
    }

    public func showSignerHelp(_ show: Bool) { state.signerHelp = show && state.signerRefused }

    // MARK: - The erase

    public func askErase() {
        if state.eraseOffered && !state.erasing { state.eraseConfirm = true }
    }

    public func dismissErase() { state.eraseConfirm = false }

    public func confirmErase() {
        let s = state
        guard s.eraseConfirm, s.eraseOffered, !s.erasing else { return }
        // A failure of this attempt is new, and said again.
        state.message = nil
        state.eraseConfirm = false
        state.erasing = true
        state.pin = ""
        // The phase becomes signed out at the end: the root shows the welcome screen and drops this screen.
        launch { [self] in
            do {
                try await account.eraseThisPhone()
            } catch let e as VaultFailure {
                // (iPhone) A failed erase is said here; the screen stays as it was.
                state.erasing = false
                state.message = .failed(e.kind, code: e.code)
            } catch {
                // Never a silent failure: any other one is said too.
                state.erasing = false
                state.message = .failed(.other, code: nil)
            }
        }
    }

    // MARK: - The way back to release N (IOS-PLAN §4.3)

    public func askReturn() {
        if state.returnOffered && !state.busy { state.returnConfirm = true }
    }

    public func dismissReturn() { state.returnConfirm = false }

    public func cancelReturn() {
        state.returnAsksPin = false
        state.pin = ""
    }

    public func confirmReturn() {
        state.returnConfirm = false
        guard state.returnOffered, !state.busy else {
            state.pin = ""
            return
        }
        if state.pin.count >= UnlockState.minPinLength {
            returnWithPin()
        } else {
            state.pin = ""
            state.returnAsksPin = true
        }
    }

    /// The PIN goes to release N only here, on the member's confirmed tap: the release update's way back, which the root
    /// shows over this screen.
    private func returnWithPin() {
        let pin = state.pin
        state.pin = ""
        // Not now (a backoff's countdown runs, or a step is busy): the keypad keeps asking, and says why with its countdown.
        guard pin.count >= UnlockState.minPinLength, state.pinAllowed else {
            state.returnAsksPin = true
            return
        }
        state.returnAsksPin = false
        state.message = nil
        // Refused before anything was sent (an update running, the owner check or a change first).
        if !vault.returnToPreviousRelease(pin: pin) { state.message = .failed(.other, code: nil) }
    }

    // MARK: - The lock and the move

    public func retryLock() { vault.retryLock() }

    public func dismissLockNotice() { vault.dismissLockNotice() }

    public func lockAgain() {
        Task { [vault] in await vault.lockAgain() }
    }

    public func dismissMoveFailure() { vault.acknowledgeFinishMoveFailure() }

    // MARK: - One unlock

    private enum Kind {
        case unlock(cancelRecovery: Bool)
        case earlierSecret
    }

    private func attempt(_ kind: Kind) {
        let s = state
        guard s.submitAllowed, !s.erasing else {
            // Refused here: the PIN handed over for it does not stay in memory, unless it is the one kept for the cancel.
            if !s.recoveryPending || s.cancelPinNeeded { state.pin = "" }
            return
        }
        // Judged again at the tap: a check that came due since the screen last judged asks for the password first, and
        // nothing is sent (the PIN stays for the next tap).
        if !s.checkDue, let repo = ownerRepo {
            let j = Self.judged(repo, at: now())
            if j.due || j.locked || j.idle != nil {
                ownerCheck(due: j.due, lockedByChecks: j.locked, idleLocked: j.idle)
                return
            }
        }
        state.busy = true
        state.slowUnlock = false
        state.message = nil
        attemptGeneration += 1
        let generation = attemptGeneration
        slowTimer?.cancel()
        let timer = Task { [weak self, slowAfter] in
            guard (try? await slowAfter()) != nil else { return }
            if let self, generation == attemptGeneration, state.busy { state.slowUnlock = true }
        }
        slowTimer = timer
        attemptTask = launch { [self] in
            let r = await send(kind, s)
            timer.cancel()
            // The member stopped waiting (``cancelUnlock()``) or went on to another attempt: nothing is said of this one's
            // outcome (the request may still apply; the next start reads the phase, VAULT-MESSAGING §11.5).
            guard generation == attemptGeneration else { return }
            // §3.6.5: the password is not kept beyond the unlock and the check that follows it.
            state.password = ""
            state.notRecognised = Self.notRecognised(after: r, before: state.notRecognised)
            state.signerRefused = Self.signerRefused(after: r, before: state.signerRefused)
            state.keysGone = Self.keysGone(after: r, before: state.keysGone)
            state.earlierSecret = state.keysGone && vault.earlierSecretOffered && Self.earlierSecretHelps(r)
            apply(r, keptTransfer: s.keptTransfer)
        }
    }

    /// The request [kind] asks for; every failure is an ``UnlockAttempt``.
    private func send(_ kind: Kind, _ s: UnlockState) async -> UnlockAttempt {
        // (§11.14.9; chosen; not in the spec) No approval while a PIN or password change is undecided.
        let offer = s.approveOffer && !vault.releaseUpdateHeld ? s.preflight?.offer : nil
        do {
            switch kind {
            case .earlierSecret:
                return try await vault.unlockWithEarlierSecret(pin: s.pin)
            case .unlock(let cancelRecovery) where cancelRecovery && s.phoneSecret:
                // Release R: after a cancel from the app, the owner check at once, which records the member's presence.
                return try await vault.unlockCancellingRecovery(pin: s.pin, password: s.password, approve: offer)
            case .unlock(let cancelRecovery) where s.checkDue:
                return try await vault.unlockWithCheck(pin: s.pin, password: s.password, approve: offer, cancelRecovery: cancelRecovery)
            case .unlock(let cancelRecovery):
                return try await vault.unlock(pin: s.pin, approve: offer, cancelRecovery: cancelRecovery)
            }
        } catch let e as VaultFailure {
            return .failed(e.kind, code: e.code, retryAfterSeconds: e.retryAfterSeconds)
        } catch {
            return .failed(.other, code: nil)
        }
    }

    /// "Cancel" on the long wait: stops waiting for the vault's answer. The request may still apply at the vault (a slow
    /// "Cancel the recovery and unlock" too); the next start reads the phase (VAULT-MESSAGING §11.5).
    public func cancelUnlock() {
        guard state.busy else { return }
        attemptGeneration += 1
        attemptTask?.cancel()
        slowTimer?.cancel()
        // The keypad is free and the typed secrets go at once, not when the task notices the cancel.
        state.busy = false
        state.slowUnlock = false
        state.pin = ""
        state.password = ""
    }

    private func apply(_ r: UnlockAttempt, keptTransfer: Bool) {
        state.busy = false
        state.slowUnlock = false
        switch r {
        // §11.7.1: not a PIN failure: no "wrong PIN" text, no count, no backoff. The notice says what to do.
        case .signerRefused:
            state.pin = ""
        case .success:
            state.pin = ""
            state.recoveryPending = false
            state.cancelPinWrong = false
            state.cancelPinTyped = false
        // §11.14.9 step 5: the vault holds the PIN change's candidate; the new PIN is asked for (nothing was counted).
        case .newPinNeeded:
            state.pin = ""
            state.pinStep = .new
        case .badPin(let wait):
            pinRefused(wait, badPin: true)
        case .backoff(let wait):
            pinRefused(wait, badPin: false)
        // The PIN stays in memory so that "Cancel the recovery and unlock" can send it again.
        case .recoveryPending:
            recoveryStillPending()
        case .stateRollback:
            state.pin = ""
            state.stateRollback = true
        case .updateRefused(let code):
            state.pin = ""
            state.message = .updateRefused(code: code)
        case .failed(let kind, let code, let wait):
            state.pin = ""
            state.message = UnlockMessage.of(kind, code: code, keptTransfer: keptTransfer)
            // A paused service (503, never proof of anything): wait as it asked, no automatic retry.
            if kind == .servicePaused { startServiceWait(wait) }
        }
    }

    /// `recovery_pending`: the PIN stays in memory so that "Cancel the recovery and unlock" can send it, unless it was typed
    /// for a cancel so answered (not expected: the cancel skips that answer). Then another is typed.
    private func recoveryStillPending() {
        state.recoveryPending = true
        if state.cancelPinNeeded { state.pin = "" }
    }

    /// An unreadable answer: the vault may not know this phone. A sealed answer shows that it does; other failures say
    /// nothing either way. The member API refusing this phone's app key (`401`) is no proof either, but the member may then
    /// erase VettID here too.
    static func notRecognised(after r: UnlockAttempt, before: Bool) -> Bool {
        guard case .failed(let kind, let code, _) = r else { return false }
        // A sealed `unknown_device` is not here: it is the proof of a replacement, and the phone was wiped already
        // (``HolderPolicy``).
        return code == UnlockState.codeUnreadable || kind == .unauthorized || before
    }

    /// The keys-gone offer: set by `device_secret`, and by the unlock's own `no_user_guid` refusal (§6.7.1: nothing will
    /// ever add a `user_guid`, so this phone cannot unlock; owner decision a, 2026-11-18), kept through failures that never
    /// reached the vault, cleared by any other answer of the vault.
    static func keysGone(after r: UnlockAttempt, before: Bool) -> Bool {
        guard case .failed(let kind, let code, _) = r else { return false }
        if kind == .deviceSecret || UnlockAttempt.isNoUserGuid(kind, code) { return true }
        return UnlockMessage.transientFailures.contains(kind) ? before : false
    }

    /// Whether an earlier phone secret could help (IOS-PLAN §6.3 item 5): not when the App Attest key is gone (§6.2),
    /// which no secret replaces.
    static func earlierSecretHelps(_ r: UnlockAttempt) -> Bool {
        guard case .failed(let kind, let code, _) = r else { return true }
        // Nor without a usable `user_guid`, which no secret adds: the unlock refuses before anything is sent.
        return code != VaultFailure.codeAppAttestKeyGone && !UnlockAttempt.isNoUserGuid(kind, code)
    }

    /// The `signer_refused` notice: set by that answer, cleared by any other sealed answer, kept through failures.
    static func signerRefused(after r: UnlockAttempt, before: Bool) -> Bool {
        switch r {
        case .signerRefused: true
        case .failed: before
        default: false
        }
    }

    // MARK: - Countdowns

    /// `bad_pin` (`badPin`) or `backoff`: the PIN goes and the wait starts. Only the cancel is sent while a recovery is
    /// pending: its PIN was refused, and another is asked for (``UnlockState/cancelPinWrong``).
    private func pinRefused(_ wait: Int64, badPin: Bool) {
        state.pin = ""
        if badPin { state.message = .badPin }
        if state.recoveryPending { state.cancelPinWrong = true }
        startBackoff(wait)
    }

    private func startBackoff(_ seconds: Int64) {
        guard seconds > 0 else { return }
        ticker?.cancel()
        state.waitSeconds = seconds
        ticker = countdown(\.waitSeconds)
    }

    /// Counts ``UnlockState/serviceWaitSeconds`` down; the member tries again when it reaches 0.
    private func startServiceWait(_ seconds: Int64) {
        guard seconds > 0 else { return }
        serviceTicker?.cancel()
        state.serviceWaitSeconds = seconds
        serviceTicker = countdown(\.serviceWaitSeconds)
    }

    private func countdown(_ field: WritableKeyPath<UnlockState, Int64> & Sendable) -> Task<Void, Never> {
        let tick = tick
        let task = Task { @MainActor [weak self] in
            while (self?.state[keyPath: field] ?? 0) > 0 {
                do {
                    try await tick()
                } catch {
                    return
                }
                guard let self else { return }
                state[keyPath: field] = max(state[keyPath: field] - 1, 0)
            }
        }
        countdowns.add(task)
        return task
    }
}
