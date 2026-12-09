import Foundation
import Observation
import VettIDAltChan
import VettIDData

/// Drives onboarding (VAULT-MESSAGING 0.15.0 §11.12; the app never signs in): the setup code from the account portal,
/// scanned (or opened as its Universal Link) or typed with the account's email, redeemed with this phone's app key; the
/// account's masked email to confirm; then the vault: PIN, credential password, backup choice, enrollment with device
/// attestation, the first handshake, the credential, and the confirmation. The app-level phase
/// (``AccountRepository/phase``) decides where it starts. Mirrors vettid-android `OnboardingViewModel`.
///
/// The repositories' states are followed as Android collects its `StateFlow`s (the current value at once, then each
/// change); every task the model starts is its own and ends with it.
@MainActor
@Observable
public final class OnboardingViewModel: OnboardingActions {
    public private(set) var state: OnboardingState

    @ObservationIgnored let account: any AccountRepository
    @ObservationIgnored let vault: any VaultRepository
    @ObservationIgnored private let inbox: SetupLinkInbox
    /// Set once enrollment succeeded in this flow, so a retry resumes with the credential.
    @ObservationIgnored private var enrolled = false
    @ObservationIgnored private let followers = TaskBag()
    @ObservationIgnored private var work: [Int: Task<Void, Never>] = [:]
    @ObservationIgnored private var nextWork = 0
    /// The scanned text whose redeem failed last (chosen; not in the spec): the camera keeps reading the same QR when the
    /// scanner comes back, so it is not redeemed again until another text is read or the scan screen is opened anew.
    @ObservationIgnored private var failedScan: String?
    /// ``finish()`` is running: a second tap does not ask again.
    @ObservationIgnored private var finishing = false
    /// The enrollment running, the timer that says its wait is long, and whether the member stopped waiting.
    @ObservationIgnored private var runTask: Task<Void, Never>?
    @ObservationIgnored private var slowTimer: Task<Void, Never>?
    /// Counts the attempts: a task of an earlier one (cancelled, or slow to notice it) changes nothing.
    @ObservationIgnored private var runGeneration = 0
    /// How long the enrollment waits before the screen says the vault may be starting.
    @ObservationIgnored private let slowAfter: @Sendable () async throws -> Void

    static let maxEmail = 254
    static let maxCodeInput = 16

    public init(
        account: any AccountRepository, vault: any VaultRepository, inbox: SetupLinkInbox,
        slowAfter: @escaping @Sendable () async throws -> Void = { try await Task.sleep(for: .seconds(10)) }
    ) {
        self.slowAfter = slowAfter
        self.account = account
        self.vault = vault
        self.inbox = inbox
        state = OnboardingState(devHint: account.devHint)
        // A wait the setup code was told outlives a flow built again (it is kept by the app): the flow follows the inbox.
        followers.add(follow(self, read: { $0.inbox.codeWait }, apply: { $0.state.codeWait = $1 }))
        followers.add(follow(self, read: { $0.account.phase }, apply: { $0.route($1) }))
        followers.add(follow(self, read: { $0.inbox.link }, apply: { vm, raw in if let raw { vm.receiveLink(raw) } }))
        followers.add(follow(self, read: { $0.vault.finishMovePending }, apply: { $0.state.finishMovePending = $1 }))
        followers.add(follow(self, read: { $0.account.vaultDeletedNotice }, apply: { $0.state.deletedNotice = $1 }))
        followers.add(follow(self, read: { $0.vault.transferEnd }, apply: { $0.state.transferEnd = $1 }))
    }

    deinit { followers.cancelAll() }

    // swiftlint:disable:next cyclomatic_complexity
    private func route(_ phase: AppPhase) {
        let s = state
        let codeSteps: Set<OnboardingStep> = [.welcome, .setupScan, .setupType]
        let vaultSteps: Set<OnboardingStep> = [.pinCreate, .pinConfirm, .password, .backup, .progress]
        let moving = s.step == .recover || s.step == .transferIn
        let accountSteps: Set<OnboardingStep> = [.vaultElsewhere, .confirmAccount]
        switch phase {
        // Nothing set up, or a replaced phone that erased itself: the welcome screen, nothing of before kept. A recovery
        // or a transfer started from the welcome screen runs while nothing is set up yet.
        case .signedOut:
            if !codeSteps.contains(s.step) && !moving {
                enrolled = false
                state = freshState()
            }
        case .setup(let stage):
            switch stage {
            // A redeemed code: confirm the account first (also after a restart).
            case .newVault:
                if !vaultSteps.union(accountSteps).contains(s.step) && !moving {
                    state.step = .confirmAccount
                    state.busy = false
                    state.clearError()
                    state.errorCode = nil
                    if state.emailHint.isEmpty { state.emailHint = account.account?.emailHint ?? "" }
                }
            case .vaultElsewhere:
                if s.step != .progress && !moving { go(.vaultElsewhere) }
            // A transfer to this phone that is not finished (after a restart, with or without a redeemed code): its screen
            // again, which takes it up (``TransferInViewModel``), never the new vault's steps.
            case .transferWaiting:
                if s.step != .transferIn { go(.transferIn) }
            case .recovering:
                if s.step != .recover {
                    state.step = .recover
                    state.busy = false
                    state.clearError()
                }
            case .needsCredential:
                if s.step != .progress && s.step != .backup {
                    enrolled = true
                    state.step = .password
                    state.credentialOnly = true
                    state.busy = false
                    // IOS-PLAN ID8: every vault of the iPhone app is of release R, whose credential.create carries the
                    // PIN (§11.14.9): it is asked for whenever it is not in memory, also while the phone secret cannot
                    // be read (vettid-android asks only when the phone holds one).
                    state.askPin = state.pin.isEmpty
                }
            // A recovery or a transfer shows its own "your vault is connected to this phone now".
            case .finishing:
                if !moving {
                    go(.done)
                    state.movedIn = vault.movedIn
                    state.phoneSecret = vault.usesPhoneSecret
                }
            }
        default:
            break
        }
    }

    func go(_ step: OnboardingStep) {
        state.step = step
        state.busy = false
        state.clearError()
        state.errorCode = nil
    }

    /// Back within the flow; false when there is nowhere to go back to.
    @discardableResult
    public func back() -> Bool {
        let s = state
        guard let to = Self.backTarget(s) else { return false }
        if s.busy { return true }
        if to == .welcome || to == .setupScan { failedScan = nil }
        state.step = to
        state.clearError()
        switch to {
        case .pinCreate:
            state.pinConfirm = ""
            state.pinMismatch = false
        case .pinConfirm:
            state.password = ""
            state.passwordConfirm = ""
            state.passwordRule = .short
            state.passwordRefused = false
        default:
            state.scanRefusal = nil
            state.codeInvalid = false
        }
        return true
    }

    private static func backTarget(_ s: OnboardingState) -> OnboardingStep? {
        switch s.step {
        case .setupScan: .welcome
        case .setupType: .setupScan
        case .pinConfirm: .pinCreate
        case .password: s.credentialOnly ? nil : .pinConfirm
        case .backup: .password
        default: nil
        }
    }

    // MARK: - Tasks

    /// Starts [body] as one of this model's tasks.
    @discardableResult
    func launch(_ body: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let id = nextWork
        nextWork += 1
        let task = Task { [weak self] in
            await body()
            self?.work[id] = nil
        }
        work[id] = task
        return task
    }

    /// The operations a `429`'s wait holds back (VAULT-MESSAGING §10.1).
    enum WaitHold { case setupCode }

    /// Marks the flow busy at once (a second tap or scan is ignored), then runs [block]; a failure is shown, and
    /// [onFailure] runs after it. [marksBusy] false: a background refresh that blocks nothing.
    func attempt(
        marksBusy: Bool = true,
        holds: WaitHold? = nil,
        onFailure: @escaping @MainActor () -> Void = {},
        _ block: @escaping @MainActor () async throws -> Void
    ) {
        if marksBusy { state.busy = true }
        state.clearError()
        state.errorCode = nil
        launch { [self] in
            do {
                try await block()
                state.busy = false
            } catch let e as VaultFailure {
                state.busy = false
                state.error = e.kind
                state.errorCode = e.code
                state.errorRetryAt = e.kind == .enrollmentStarted && e.retryAfterSeconds > 0
                    ? Date().addingTimeInterval(Double(e.retryAfterSeconds)) : nil
                // The failure shown counts its wait down; only the operation that was told to wait is held back by it.
                let wait = e.kind == .rateLimited && e.retryAfterSeconds > 0 ? WaitDeadline(seconds: e.retryAfterSeconds) : nil
                state.errorWait = wait
                switch holds {
                case .setupCode:
                    state.codeWait = wait
                    inbox.codeWait = wait
                case nil: break
                }
                onFailure()
            } catch {
                // Only a cancellation gets here: every repository failure is a VaultFailure.
                state.busy = false
                onFailure()
            }
        }
    }

    /// TEST ONLY: returns once the model's tasks and the reactions to the repositories' changes have run.
    func settle() async {
        for _ in 0..<50 {
            await Task.yield()
            while let (id, task) = work.first {
                await task.value
                work[id] = nil
            }
        }
    }

    // MARK: - The welcome choices

    /// Welcome: set up a vault with the portal's setup code.
    public func start() {
        failedScan = nil
        state.step = .setupScan
        state.scanRefusal = nil
        state.clearError()
    }

    // MARK: - The setup code (§11.12.1)

    public func typeCode() {
        failedScan = nil
        state.step = .setupType
        state.scanRefusal = nil
        state.codeInvalid = false
        state.clearError()
    }

    /// A QR the camera read: only this environment's setup QR is redeemed; nothing is sent anywhere else.
    public func scanned(_ text: String) {
        let s = state
        guard !s.busy, !s.waiting, s.step == .setupScan else { return }
        if text == failedScan { return }
        failedScan = nil
        switch SetupCodes.parseScanned(text, api: account.apiOrigin) {
        case .secret(let secret):
            redeem(.secret(secret), scanned: text)
        case .otherEnvironment(let api):
            state.scanRefusal = .otherEnvironment
            state.otherApi = api
        case .notACode:
            state.scanRefusal = RecoveryCode.parseScanned(text) != nil ? .recoveryCode : .notACode
        }
    }

    /// The portal's same-device Universal Link: redeemed only while nothing is set up on this phone.
    private func receiveLink(_ raw: String) {
        inbox.consume()
        // A setup link is ignored on the transfer screen (§11.14.10 rule 5: no enrollment while a transfer is pinned).
        guard account.phase == .signedOut, !state.busy, state.step != .transferIn else { return }
        guard let secret = SetupCodes.parseLink(raw, api: account.apiOrigin) else {
            state.step = .setupScan
            state.scanRefusal = .notACode
            return
        }
        failedScan = nil
        state.step = .setupScan
        redeem(.secret(secret))
    }

    public func setEmail(_ v: String) {
        state.email = String(v.prefix(Self.maxEmail))
        state.emailInvalid = false
    }

    public func setCode(_ v: String) {
        state.codeInput = String(v.prefix(Self.maxCodeInput))
        state.codeInvalid = SetupCodes.hasForeignCharacter(v)
        state.clearError()
    }

    public func submitCode() {
        // The keyboard's Done reaches here while a redeem runs, or while a `429`'s wait does.
        guard !state.busy, !state.waiting else { return }
        let s = state
        let email = s.email.trimmingCharacters(in: .whitespacesAndNewlines)
        let code = SetupCodes.normalize(s.codeInput)
        let emailOk = EmailFormat.isPlausible(email)
        guard emailOk, let code else {
            state.emailInvalid = !emailOk
            state.codeInvalid = code == nil
            return
        }
        redeem(.typed(email: SetupCodes.normalizeEmail(email), code: code))
    }

    /// Redeems [code]; [scanned] is the QR text it came from, not redeemed again after a failure.
    private func redeem(_ code: SetupCodeInput, scanned: String? = nil) {
        guard !state.busy, !state.waiting else { return }
        attempt(holds: .setupCode, onFailure: { [weak self] in self?.failedScan = scanned }) { [self] in
            let hint = try await account.redeemSetupCode(code)
            state.emailHint = hint
            state.codeInput = ""
            state.scanRefusal = nil
            state.step = .confirmAccount
        }
    }

    /// The account is the member's: on to the vault PIN.
    public func confirmAccount() { go(.pinCreate) }

    /// "That is not my account" (or another code): the redeemed code is dropped; back to the welcome screen.
    public func useAnotherCode() {
        guard !state.busy else { return }
        state.busy = true
        state.clearError()
        state.errorCode = nil
        launch { [self] in
            do {
                try await account.forgetSetupCode()
            } catch let e as VaultFailure where e.code == VaultManager.codeEnrollmentStarted {
                // iPhone only (vettid-android starts over whatever the answer): an enrollment may already have made a
                // vault whose keys this phone must keep, so the flow stays where it is and says why.
                state.busy = false
                state.error = e.kind
                state.errorCode = e.code
                state.errorRetryAt = e.retryAfterSeconds > 0 ? Date().addingTimeInterval(Double(e.retryAfterSeconds)) : nil
                return
            } catch {
                // As vettid-android: whatever else the answer, the flow starts over.
            }
            enrolled = false
            state = freshState()
        }
    }

    /// Vault elsewhere: try enrolling anyway (a provisional vault may be replaced; the enclave decides, §11.3).
    public func enrollAnyway() { go(.pinCreate) }

    // MARK: - Vault PIN

    public func setPin(_ v: String) {
        let pin = String(v.prefix(PinPolicy.maxLength))
        // The password step may ask for the PIN too (askPin): "Don't use your PIN as your password." follows it.
        if !state.passwordRefused && !state.password.isEmpty { state.passwordRule = PasswordRule.check(state.password, pin: pin) }
        state.pin = pin
        state.pinProblem = nil
    }

    public func submitPin() {
        if let p = PinPolicy.check(state.pin) {
            state.pinProblem = p
            return
        }
        state.step = .pinConfirm
        state.pinConfirm = ""
        state.pinMismatch = false
    }

    public func setPinConfirm(_ v: String) {
        state.pinConfirm = String(v.prefix(PinPolicy.maxLength))
        state.pinMismatch = false
    }

    public func submitPinConfirm() {
        guard state.pinConfirm == state.pin else {
            state.pinMismatch = true
            state.pinConfirm = ""
            return
        }
        state.step = .password
    }

    // MARK: - Credential password

    public func setPassword(_ v: String) {
        state.password = v
        state.passwordRule = PasswordRule.check(v, pin: state.pin)
        state.passwordRefused = false
        state.passwordMismatch = false
    }

    public func setPasswordConfirm(_ v: String) {
        state.passwordConfirm = v
        state.passwordMismatch = false
    }

    public func submitPassword() {
        let s = state
        if !s.credentialPinReady || !s.passwordRule.passes || s.passwordRefused { return }
        if s.passwordConfirm != s.password {
            state.passwordMismatch = true
        } else {
            state.step = .backup
        }
    }

    // MARK: - Backup (§3.5.6)

    public func setBackup(_ on: Bool) {
        state.backup = on
        if on { state.backupOffAcknowledged = false }
    }

    public func acknowledgeBackupOff(_ ack: Bool) { state.backupOffAcknowledged = ack }

    public func submitBackup() {
        guard state.canContinueBackup, !state.busy else { return }
        run()
    }

    // MARK: - Enrollment

    private func steps(credentialOnly: Bool) -> [EnrollStep] {
        credentialOnly ? [.createCredential, .backup, .confirm] : EnrollStep.allCases
    }

    private func mark(_ step: EnrollStep) {
        // A step that is not in the list leaves every step pending, as vettid-android's index -1 does.
        let idx = state.progress.firstIndex { $0.step == step } ?? -1
        for i in state.progress.indices {
            state.progress[i].state = i < idx ? .done : i == idx ? .active : .pending
        }
    }

    /// Runs (or resumes) enrollment and the credential steps.
    public func run() { // swiftlint:disable:this cyclomatic_complexity
        guard !state.busy else { return }
        let s = state
        let credentialOnly = s.credentialOnly || enrolled
        state.step = .progress
        state.busy = true
        state.clearError()
        state.errorCode = nil
        state.progress = steps(credentialOnly: credentialOnly).map { ProgressEntry($0, .pending) }
        state.slowWait = false
        runGeneration += 1
        let generation = runGeneration
        slowTimer?.cancel()
        let timer = Task { [weak self, slowAfter] in
            guard (try? await slowAfter()) != nil else { return }
            if let self, generation == runGeneration, state.busy { state.slowWait = true }
        }
        slowTimer = timer
        runTask = launch { [self] in
            defer { timer.cancel() }
            do {
                if !enrolled {
                    try await vault.enroll(pin: s.pin) { if generation == self.runGeneration { self.mark($0) } }
                    enrolled = true
                }
                // Stopped waiting meanwhile: the typed secrets are gone and are not sent.
                guard generation == runGeneration else { return }
                // Release R (§11.14.9): the PIN goes with credential.create (sent only to a vault with a phone secret).
                try await vault.createCredential(password: s.password, backup: s.backup, pin: s.pin.isEmpty ? nil : s.pin) {
                    if generation == self.runGeneration { self.mark($0) }
                }
                guard generation == runGeneration else { return }
                state.busy = false
                state.pin = ""
                state.pinConfirm = ""
                state.password = ""
                state.passwordConfirm = ""
                for i in state.progress.indices { state.progress[i].state = .done }
                if case .setup = account.phase { go(.done) }
            } catch let e as VaultFailure {
                guard generation == runGeneration else { return }
                failed(e)
            } catch {
                guard generation == runGeneration else { return }
                state.busy = false
            }
        }
    }

    /// "Cancel" on the long wait: stops waiting for the vault. Whatever was typed goes; an enrollment that was posted is
    /// resumed by the next try, and the next start reads the phase (VAULT-MESSAGING §11.3).
    public func cancelRun() {
        guard state.busy, state.step == .progress else { return }
        runGeneration += 1
        runTask?.cancel()
        slowTimer?.cancel()
        state.busy = false
        state.slowWait = false
        state.pin = ""
        state.pinConfirm = ""
        state.password = ""
        state.passwordConfirm = ""
        editAfterFailure()
    }

    private func failed(_ e: VaultFailure) {
        state.busy = false
        state.slowWait = false
        state.error = e.kind
        state.errorCode = e.code
        state.errorRetryAt = nil
        for i in state.progress.indices where state.progress[i].state == .active { state.progress[i].state = .failed }
        if e.kind == .vaultExists {
            state.step = .vaultElsewhere
            state.pin = ""
            state.pinConfirm = ""
        }
        // The vault refused the password (§11.14.7): back to the password, with its reason under the field.
        if e.kind == .weakPassword { refusedPassword(e) }
    }

    private func refusedPassword(_ e: VaultFailure) {
        // A reason this app does not know: the generic "This password is not strong enough." Either way the same
        // password cannot be sent again; changing it clears the refusal.
        state.step = .password
        state.credentialOnly = enrolled
        state.progress = []
        state.passwordRule = PasswordRule.fromVault(e.weakPasswordReason)
        state.passwordRefused = true
        state.clearError()
    }

    /// Leaves the progress screen after a failure, back to the PIN (before enrollment) or the password.
    public func editAfterFailure() {
        state.step = enrolled ? .password : .pinCreate
        state.credentialOnly = enrolled
        state.clearError()
        state.progress = []
    }

    /// Leaves onboarding; a failure is shown, and the member can try again.
    /// (IOS-PLAN §4.2) Seen once the member leaves the welcome screen.
    public func dismissDeletedNotice() {
        state.deletedNotice = false
        account.dismissVaultDeletedNotice()
    }

    /// Seen once the member leaves the welcome screen.
    public func dismissTransferEnd() {
        state.transferEnd = nil
        vault.acknowledgeTransferEnd()
    }

    /// The welcome screen afresh, nothing of before kept but the notice of a deleted vault.
    private func freshState() -> OnboardingState {
        var s = OnboardingState(devHint: account.devHint)
        s.deletedNotice = account.vaultDeletedNotice
        // A wait the vault asked for outlives the welcome screen afresh (VAULT-MESSAGING §10.1).
        s.codeWait = inbox.codeWait
        return s
    }

    public func finish() {
        guard !finishing, !state.busy else { return }
        finishing = true
        attempt(onFailure: { [weak self] in self?.finishing = false }) { [vault] in try await vault.finishSetup() }
    }
}
