import Foundation
import Observation
import VettIDData

/// Which PIN the keypad takes now. On the iPhone the three PINs are typed one after the other on the in-app keypad
/// (IOS-PLAN §6.5), where vettid-android shows three fields on one screen; the credential password goes with the
/// confirmation (chosen; not in the spec).
public enum ChangePinStep: Equatable, Sendable {
    case current
    case new
    /// The new PIN again, and the credential password (release R).
    case confirm
}

/// The PIN change's state. The PINs are here from their keypad's "Continue" until the answer, the password until the
/// answer: dropped after it, and on leaving. Never printed: the description names no secret. Mirrors vettid-android
/// `ChangePinUiState`, with the step of the iPhone's keypad.
public struct ChangePinState: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var step: ChangePinStep = .current
    public var current = ""
    public var pin = ""
    public var confirm = ""
    public var problem: PinPolicy.Problem?
    public var mismatch = false
    public var same = false
    public var busy = false
    public var error: FailureKind?
    /// The end of the wait the failure asked for (`retry_after`), or nil (``WaitText``).
    public var errorRetryAt: WaitDeadline?
    /// The wait runs: the send is held back until it ends (VAULT-MESSAGING §10.1: the app does not resend before it ends).
    public var waiting: Bool { errorRetryAt?.isRunning() == true }
    /// (§6.7.1) "Lock and unlock now" was refused, with nothing locked: this phone has no usable `user_guid`, so it could
    /// never unlock again. The unlock screen's recover-or-erase words are shown, and the action is no longer offered.
    public var noUserGuid = false

    /// Clears the failure, except while its wait runs (the notice says why the send is held back).
    public mutating func clearError() { if !waiting { error = nil } }
    public var done = false
    /// The one-time question after an applied change, shown over the success screen: "Also replace your vault's keys?"
    /// (IOS-PLAN §4.11). Never stored: put away by ``ChangePinViewModel/putAwayReplaceKeys()``.
    public var askReplaceKeys = false
    /// (Release R, VAULT-MESSAGING §11.14.9) `pin.change` is a credential operation: the password too, and the phone's next
    /// secret. Its answer gives the recovery 10 new attempts.
    public var withPassword = false
    public var password = ""
    /// Opened from a notice about recovery attempts ("if that was not you"): the screen says first that changing only the
    /// PIN gives whoever is guessing ten new tries at the same password (ANDROID-PLAN "Change PIN").
    public var fromAttempts = false
    /// (VAULT-MESSAGING §11.14.9 "A lost answer") The last change got no answer and is being decided
    /// (``ChangeCheck/Status/checking``, ``ChangeCheck/Status/unreachable``), or was decided as not applied
    /// (``ChangeCheck/Status/notApplied``). No failure is shown meanwhile, and the new PIN is kept.
    public var check: ChangeCheck.Status?

    public init(withPassword: Bool = false, fromAttempts: Bool = false) {
        self.withPassword = withPassword
        self.fromAttempts = fromAttempts
    }

    public var description: String {
        "ChangePinState(step: \(step), busy: \(busy), error: \(error.map { "\($0)" } ?? "nil"), done: \(done), "
            + "withPassword: \(withPassword))"
    }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [:]) }
}

/// `pin.change` (VAULT-MESSAGING §10.6; release R §11.14.9 with the password and the phone's next secret): the current
/// PIN, the new one checked by the PIN rules and different from it, the new one again, and on a vault of release R the
/// credential password. Mirrors vettid-android `ChangePinViewModel`; its one submit is split into the iPhone's keypad
/// steps (``next()``), with the same checks in the same order.
@MainActor
@Observable
public final class ChangePinViewModel {
    public private(set) var state: ChangePinState

    @ObservationIgnored private let vault: any VaultRepository
    @ObservationIgnored private let work = Work()
    @ObservationIgnored private let followers = TaskBag()

    @ObservationIgnored private let waits: WaitRegistry
    /// This screen sent the change it follows: only then the question about the keys (a change found being decided when the
    /// screen opened is a later start's).
    @ObservationIgnored private var sentHere = false

    /// [waits]: where a wait the vault asked for is kept, so that it outlives this screen.
    public init(vault: any VaultRepository, fromAttempts: Bool = false, waits: WaitRegistry = WaitRegistry()) {
        self.vault = vault
        self.waits = waits
        state = ChangePinState(withPassword: vault.usesPhoneSecret, fromAttempts: fromAttempts)
        keepWait()
        followers.add(follow(self, read: { $0.vault.changeCheck }, apply: { $0.decided($1) }))
    }

    deinit {
        work.cancelAll()
        followers.cancelAll()
    }

    /// The decision of a PIN change whose answer was lost (§11.14.9 "A lost answer"), as it arrives: applied is the
    /// usual success; not applied keeps the new PIN for the next attempt; a refusal is shown as it is, with the entry
    /// that was wrong cleared. A decision shown here is not shown again; one this screen did not wait for is the shell's
    /// (``ChangeCheckNotice``).
    private func decided(_ c: ChangeCheck?) {
        guard let c, c.type == .pin, !state.busy else { return }
        if !c.undecided, state.check != .checking, state.check != .unreachable {
            // Not this screen's wait (an earlier one, the screen closed meanwhile): the shell's notice tells it.
            return
        }
        switch c.status {
        case .checking, .unreachable:
            state.check = c.status
            vault.waitForChangeCheck(self)
            return
        case .applied:
            state = ChangePinState(withPassword: state.withPassword)
            state.done = true
            state.askReplaceKeys = sentHere
        case .notApplied:
            state.check = .notApplied
        case .refused(let kind, let code, let wait):
            state.check = nil
            // The wait it asked for is kept and counted down, as the request's own refusal's is.
            let refusal = VaultFailure(kind, code: code, retryAfterSeconds: wait)
            failed(kind, kept: state, retryAt: waits.record(.changePin, error: refusal))
        case .ended, .notHolder:
            // 0.45.0 step 3: no retry that sends the PIN again; the entries go, and the PIN is uncertain. (VAULT-MESSAGING
            // 0.51.1; IOS-PLAN 0.1.13) Another phone is the holder: the entries go too, with no "Try again".
            state = ChangePinState(withPassword: state.withPassword, fromAttempts: state.fromAttempts)
            state.check = c.status
        }
        vault.waitForChangeCheck(nil)
        vault.acknowledgeChangeCheck()
    }

    private static func digits(_ v: String) -> String { String(v.filter { $0.isASCII && $0.isNumber }.prefix(PinPolicy.maxLength)) }

    /// The current PIN from the keypad, handed over once.
    public func setCurrent(_ v: String) {
        state.current = Self.digits(v)
        state.clearError()
    }

    /// The new PIN from the keypad, handed over once.
    public func setPin(_ v: String) {
        state.pin = Self.digits(v)
        state.problem = nil
        state.same = false
    }

    /// The new PIN again from the keypad, handed over once.
    public func setConfirm(_ v: String) {
        state.confirm = Self.digits(v)
        state.mismatch = false
    }

    public func setPassword(_ v: String) {
        state.password = v
        state.clearError()
    }

    /// The keypad's "Continue": from the current PIN to the new one, then (the rules and "different" checked) to its
    /// confirmation.
    public func next() {
        switch state.step {
        case .current:
            guard !state.current.isEmpty else { return }
            // After a change that was not applied, or a wrong PIN, the new PIN kept goes again: it is only confirmed.
            state.step = state.pin.isEmpty ? .new : .confirm
        case .new:
            if let p = PinPolicy.check(state.pin) {
                state.problem = p
                state.pin = ""
            } else if state.pin == state.current {
                state.same = true
                state.pin = ""
            } else {
                state.step = .confirm
            }
        case .confirm:
            submit()
        }
    }

    /// Back one keypad step; what that step had is typed again.
    public func back() {
        switch state.step {
        case .current: break
        case .new:
            state.step = .current
            state.current = ""
            state.pin = ""
        case .confirm:
            state.step = .new
            state.pin = ""
            state.confirm = ""
            state.password = ""
            state.mismatch = false
        }
    }

    /// Whether the screen offers "Lock and unlock now" (VAULT-MESSAGING 0.45.0 §11.14.9 step 3, 0.46.0 step 1): the PIN is
    /// uncertain, or a new phone secret could not be decided; the unlock's two prompts settle either at no cost.
    public var offersLockAndUnlock: Bool {
        !state.noUserGuid && (state.check == .ended || state.error == .pinUncertain || state.error == .renewUnconfirmed)
    }

    /// "Lock and unlock now": the vault is locked, and the unlock screen that follows asks for each PIN in turn. On a phone
    /// without a usable `user_guid` (§6.7.1) nothing is locked or sent: the unlock would refuse, and the vault would stay
    /// locked with no way back from this phone.
    public func lockAndUnlock() {
        guard vault.userGuidUsable else {
            state.noUserGuid = true
            return
        }
        let vault = vault
        work.launch { _ = try? await vault.lockForUnlock() }
    }

    /// "Not now", or "Replace keys" (the screen opens the replacement): the question is put away; nothing is stored.
    public func putAwayReplaceKeys() { state.askReplaceKeys = false }

    /// Leaving the screen, or the app leaving the foreground: nothing typed stays. A change on its way stays busy (its
    /// answer still comes), so it cannot be sent twice.
    public func forgetSecrets() {
        guard !state.done else { return }
        if state.busy {
            state.current = ""
            state.pin = ""
            state.confirm = ""
            state.password = ""
            return
        }
        let check = state.check
        state = ChangePinState(withPassword: state.withPassword, fromAttempts: state.fromAttempts)
        state.check = check
        keepWait()
    }

    /// A wait the vault asked for outlives the screen and the app's foreground: the failure and its wait come back.
    private func keepWait() {
        guard let w = waits.current(.changePin) else { return }
        state.error = w.kind
        state.errorRetryAt = w.deadline
    }

    public func submit() {
        if state.waiting { return }
        let s = state
        let problem = PinPolicy.check(s.pin)
        if s.current.isEmpty { return }
        if s.withPassword && s.password.isEmpty { return }
        if let problem {
            state.problem = problem
            state.step = .new
            state.pin = ""
            state.confirm = ""
        } else if s.pin == s.current {
            state.same = true
            state.step = .new
            state.pin = ""
            state.confirm = ""
        } else if s.pin != s.confirm {
            state.mismatch = true
            state.confirm = ""
        } else {
            send(s)
        }
    }

    private func send(_ s: ChangePinState) {
        sentHere = true
        state.busy = true
        state.clearError()
        state.check = nil
        let vault = vault
        work.launch { [weak self] in
            var failed: VaultFailure?
            do {
                if s.withPassword {
                    try await vault.changePin(pin: s.current, newPin: s.pin, password: s.password)
                } else {
                    try await vault.changePin(pin: s.current, newPin: s.pin)
                }
            } catch {
                failed = error as? VaultFailure ?? VaultFailure(.other)
            }
            guard let self else { return }
            guard let failed else {
                state = ChangePinState(withPassword: s.withPassword)
                state.done = true
                state.askReplaceKeys = true
                vault.acknowledgeChangeCheck()
                return
            }
            if let check = vault.changeCheck, check.type == .pin, check.undecided, failed.kind == .changeUnresolved {
                // §11.14.9 step 2: no failure; the new PIN is kept while the change is decided.
                state = Self.kept(s, current: false)
                state.check = check.status
                vault.waitForChangeCheck(self)
            } else if failed.code == VaultManager.codeChangeNotApplied {
                state = Self.kept(s, current: false)
                state.check = .notApplied
                vault.acknowledgeChangeCheck()
            } else if let check = vault.changeCheck, check.type == .pin, check.status == .ended || check.status == .notHolder {
                // §11.14.9 step 3: ended without a decision (or another phone is the holder); nothing is kept for a retry.
                state = ChangePinState(withPassword: s.withPassword, fromAttempts: s.fromAttempts)
                state.check = check.status
                vault.acknowledgeChangeCheck()
            } else {
                self.failed(failed.kind, kept: s, retryAt: waits.record(.changePin, error: failed))
                vault.acknowledgeChangeCheck()
            }
        }
    }

    /// A new form keeping [s]'s new PIN (and its confirmation), and the current PIN when [current].
    private static func kept(_ s: ChangePinState, current: Bool) -> ChangePinState {
        var next = ChangePinState(withPassword: s.withPassword, fromAttempts: s.fromAttempts)
        next.pin = s.pin
        next.confirm = s.confirm
        if current { next.current = s.current }
        return next
    }

    /// A refusal shown as it is (§11.14.9 step 4), with the entry that was wrong cleared: a wrong PIN clears the current
    /// PIN, a wrong password the password (the confirmation is typed again on the keypad with it); the new PIN stays. Any
    /// other failure has every entry typed again, from the current PIN (on the iPhone's keypad steps; vettid-android
    /// clears the current PIN and the password): chosen; not in the spec.
    private func failed(_ kind: FailureKind, kept s: ChangePinState, retryAt: WaitDeadline? = nil) {
        var next: ChangePinState
        switch kind {
        case .badPin:
            next = Self.kept(s, current: false)
        case .badPassword:
            next = Self.kept(s, current: true)
            next.confirm = ""
            next.step = .confirm
        default:
            next = ChangePinState(withPassword: s.withPassword, fromAttempts: s.fromAttempts)
        }
        next.error = kind
        next.errorRetryAt = retryAt
        state = next
    }

    /// TEST ONLY: returns once the work started has run.
    func settle() async { await work.settle() }
}
