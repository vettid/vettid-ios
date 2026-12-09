import Foundation
import Observation
import VettIDData

/// `vault.recovery.open` (VAULT-MESSAGING 0.33.0 §11.14.6): the PIN and the password together, checked by the member before
/// they are sent (a wrong entry uses one of ten attempts), then the vault's answer. The release R recovery's one screen for
/// both secrets (ANDROID-PLAN 0.1.40, IOS-PLAN §8 I3.4). Mirrors vettid-android `RecoveryOpenViewModel`.
@MainActor
@Observable
public final class RecoveryOpenViewModel {
    static let codeWrong = "wrong"
    static let codeWrongAgain = "wrong_again"
    static let codeLost = "attempt_lost"
    static let codeWait = "wait"
    private static let codeDeviceSecretAnswer = "device_secret"
    private static let codeNoBundleAnswer = VaultManager.codeNoBundle

    public private(set) var state: RecoveryOpenState

    @ObservationIgnored private let move: any MoveRepository
    @ObservationIgnored private let account: any AccountRepository
    @ObservationIgnored private let work = Work()
    @ObservationIgnored private var openingApp = false
    /// The open being sent, the timer that says its wait is long, and whether the member stopped waiting.
    @ObservationIgnored private var sendTask: Task<Void, Never>?
    @ObservationIgnored private var slowTimer: Task<Void, Never>?
    /// Counts the sends: a task of an earlier one (cancelled, or slow to notice it) changes nothing.
    @ObservationIgnored private var sendGeneration = 0
    @ObservationIgnored private let slowAfter: @Sendable () async throws -> Void

    public init(
        move: any MoveRepository, account: any AccountRepository,
        slowAfter: @escaping @Sendable () async throws -> Void = { try await Task.sleep(for: .seconds(10)) }
    ) {
        self.slowAfter = slowAfter
        self.move = move
        self.account = account
        state = RecoveryOpenState(used: move.recoveryAttemptsUsed)
        // A recovery the vault already answered `ok` (before a restart, or whose handshake failed): finished, never opened
        // again.
        work.launch { [weak self] in
            let opened = (try? await move.recoveryOpened()) ?? false
            // Not over a step the member has moved to meanwhile.
            if opened, self?.state.step == .enter { self?.state.step = .finish }
            await self?.refreshStage(startFinish: true)
        }
    }

    /// IOS-PLAN 0.1.38 §4.9: where the rule for a phone that could not tell stands. [startFinish]: at the start, a phone for
    /// which the unlock is what is left (beside a new code, for ``CouldNotTellStage/unlockOrNewCode``) is at the PIN of the
    /// lost-ok finish.
    private func refreshStage(startFinish: Bool = false) async {
        let stage = (try? await move.couldNotTellStage()) ?? .none
        state.couldNotTell = stage
        let unlock: [CouldNotTellStage] = [.finishWithPin, .contact, .unlockOrNewCode]
        if startFinish, unlock.contains(stage), state.step == .enter { enterLostOk(fromRule: true) }
    }

    deinit { work.cancelAll() }

    public func setPin(_ v: String) {
        state.pin = String(v.filter { $0.isASCII && $0.isNumber }.prefix(RecoveryOpenState.maxPin))
    }

    public func setPassword(_ v: String) { state.password = v }

    /// The app left the foreground, or the iPhone locked (IOS-PLAN §6.3): the PIN and the password typed so far are dropped,
    /// also those of the check ("This is what will be sent"), which goes back to the fields. Nothing under way is touched, but
    /// the PIN the pairing keeps for a lost-ok unlock sent again is forgotten (IOS-PLAN 0.1.40 §4.9): it is asked for again.
    public func forgetSecrets() {
        move.forgetPairingPin()
        switch state.step {
        case .sending, .done: return
        case .check: state.step = .enter
        default: break
        }
        state.pin = ""
        state.password = ""
    }

    public func toggleShowPin() { state.showPin.toggle() }

    public func toggleShowPassword() { state.showPassword.toggle() }

    /// Continue: the check-before-sending step (never skipped).
    public func review() {
        if state.canContinue { state.step = .check }
    }

    /// "Change": back to the fields, the entries kept.
    public func change() { state.step = .enter }

    public func send() {
        let s = state
        let finishing = s.step == .finish
        let ready = finishing ? s.pinValid : s.step == .check && s.canContinue
        guard ready else { return }
        state.step = .sending
        state.failure = nil
        state.failureCode = nil
        state.slowWait = false
        sendGeneration += 1
        let generation = sendGeneration
        slowTimer?.cancel()
        let timer = Task { [weak self, slowAfter] in
            guard (try? await slowAfter()) != nil else { return }
            if let self, generation == sendGeneration, state.step == .sending { state.slowWait = true }
        }
        slowTimer = timer
        sendTask = work.launch { [weak self, move] in
            defer { timer.cancel() }
            let out: RecoveryOpenOutcome
            do {
                if finishing && s.lostOk {
                    out = try await move.resumeLostOk(pin: s.pin)
                } else {
                    out = try await move.recoveryOpen(pin: s.pin, password: s.password)
                }
            } catch {
                // No answer, or the vault said `ok` and the rest failed: then the PIN finishes it, nothing is opened again.
                let opened = (try? await move.recoveryOpened()) ?? finishing
                let e = (error as? VaultFailure) ?? VaultFailure(.other)
                guard let self, generation == sendGeneration else { return }
                state.step = opened ? .finish : .answered
                state.failure = e.kind
                state.failureCode = e.code
                state.outcome = nil
                await self.refreshStage()
                return
            }
            guard self?.sendGeneration == generation else { return }
            self?.answered(out)
            await self?.refreshStage()
        }
    }

    /// "Cancel" on the long wait: stops waiting for the vault's answer. The PIN and the password go; the open may still have
    /// been taken (it may have used an attempt), and what the vault holds is read again (VAULT-MESSAGING §11.14.6): an `ok`
    /// it already gave goes to the finish, as at the start.
    public func cancelSend() {
        guard state.step == .sending else { return }
        sendGeneration += 1
        sendTask?.cancel()
        slowTimer?.cancel()
        move.forgetPairingPin()
        state.slowWait = false
        state.step = .enter
        state.pin = ""
        state.password = ""
        work.launch { [weak self, move] in
            let opened = (try? await move.recoveryOpened()) ?? false
            if opened, self?.state.step == .enter { self?.state.step = .finish }
            await self?.refreshStage(startFinish: true)
        }
    }

    /// The vault's answer (or this phone's own unlock while finishing an `ok` recovery).
    private func answered(_ out: RecoveryOpenOutcome) {
        if out.code == VaultManager.codePinNeeded {
            // IOS-PLAN 0.1.40 §4.9: the pairing needs the lost-ok unlock again and the PIN kept for it was forgotten: the PIN
            // step again, with nothing said beside it (its text already asks for the PIN; chosen; not in the spec).
            state.step = .finish
            state.outcome = nil
            state.failure = nil
            state.failureCode = nil
            state.pin = ""
            state.password = ""
            return
        }
        if out.code == UnlockEpoch.transferIncomplete {
            // IOS-PLAN 0.1.38 §4.9: the state is still under `DEK_0`; only an open repeats the recovery. While its recovery shows
            // `registered` the phone opens again (the fields come back); otherwise the rule applies (``refreshStage()``).
            state.step = .enter
            state.outcome = nil
            state.failure = nil
            state.failureCode = nil
            state.lostOk = false
            state.pin = ""
            return
        }
        if out.ok {
            var s = RecoveryOpenState(step: .done, used: out.used ?? state.used)
            s.outcome = out
            state = s
        } else if out.opened {
            // This phone's own unlock while finishing an `ok` recovery (a wrong PIN, a wait): nothing of the recovery used.
            // Resuming a lost `ok`, the vault's `device_secret`: this phone is not in its unlock keys, the recovery did not
            // complete onto it (as without a bundle): said so, with the way back.
            var shown = out
            if state.lostOk && out.code == Self.codeDeviceSecretAnswer { shown.code = Self.codeNoBundleAnswer }
            state.step = .finish
            state.outcome = shown
            state.failure = nil
            state.pin = ""
        } else {
            state.step = .answered
            state.outcome = out
            state.used = out.used ?? state.used
            state.rightButIncomplete = out.afterUnanswered && (out.code == Self.codeWait || out.code == Self.codeLost)
            // A wrong pair is changed before the next try; anything that used nothing keeps the entries.
            if out.code == Self.codeWrong || out.code == Self.codeWrongAgain { state.password = "" }
        }
    }

    /// From an answer: back to the fields for another try (the PIN kept).
    public func again() {
        state.step = .enter
        state.outcome = nil
        state.failure = nil
        state.failureCode = nil
        state.lostOk = false
        state.lostOkFromRule = false
    }

    /// (0.34.0) The open's answer was lost or unreadable, or the recovery ended after such an open: the PIN may finish a
    /// recovery that completed on the way (an unlock with this phone's secret; no attempt is used).
    public func finishLostOk() { enterLostOk(fromRule: false) }

    /// (IOS-PLAN §4.9) The rule as the recovery flow read it last (a return to the foreground, an answer): the new-code action
    /// beside the PIN follows it.
    public func adopt(rule: CouldNotTellStage) { state.couldNotTell = rule }

    private func enterLostOk(fromRule: Bool) {
        state.step = .finish
        state.lostOk = true
        state.lostOkFromRule = fromRule
        state.outcome = nil
        state.failure = nil
        state.failureCode = nil
        state.password = ""
    }

    public func askErase() {
        if state.canErase { state.confirmErase = true }
    }

    public func dismissErase() { state.confirmErase = false }

    /// Confirmed: VettID is erased from this phone; the phase becomes signed out and the welcome screen follows.
    public func erase() {
        guard state.confirmErase else { return }
        state.confirmErase = false
        state.pin = ""
        state.password = ""
        work.launch { [account] in try? await account.eraseThisPhone() }
    }

    /// After the `ok` text: the app opens. Then ``RecoveryOpenState/opened``, for the screen to finish setup if the app is not
    /// open yet (the `ok` text is the recovered phone's last setup screen). Continue may be pressed again after a failure; it
    /// opens nothing twice. A failure never opens anything: a lock asked for meanwhile (``MoveCodes/lockPending``) keeps the
    /// phone locked and is said as the unlock screen says it.
    public func openApp() {
        guard state.step == .done, !openingApp else { return }
        if state.opened {
            state.finishRequests += 1
            return
        }
        openingApp = true
        state.openingApp = true
        work.launch { [weak self, move] in
            defer {
                self?.openingApp = false
                self?.state.openingApp = false
            }
            var failure: VaultFailure?
            do {
                try await move.finishRecoveryOpen()
            } catch is CancellationError {
                return
            } catch let f as VaultFailure {
                failure = f
            } catch {
                // Anything else (the account record's write): not opened, said as a failure, and the screen stays.
                failure = VaultFailure(.other, code: MoveCodes.notOpened)
            }
            guard let self else { return }
            if let failure {
                state.failure = failure.kind
                state.failureCode = failure.code
                state.opened = false
            } else {
                state.failure = nil
                state.failureCode = nil
                state.opened = true
            }
        }
    }

    /// TEST ONLY: returns once what the model started has run as far as it can.
    func settle() async {
        for _ in 0..<100 { await Task.yield() }
        await work.settle()
    }
}
