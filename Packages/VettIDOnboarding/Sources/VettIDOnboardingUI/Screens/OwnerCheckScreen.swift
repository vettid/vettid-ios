#if os(iOS)
import SwiftUI
import UIKit
import VettIDData
import VettIDOnboarding
import VettIDUI

/// The owner-check screen for [state] (stateless): the PIN on the in-app keypad (IOS-PLAN §6.5) and the credential
/// password, sent together; which entry was wrong, the checks left, a running backoff; while gated, what waits in the
/// vault and the lock action (the held screen); for the hold-off, its warning and how long. Mirrors vettid-android
/// `OwnerCheckContent`.
public struct OwnerCheckScreen: View {
    let state: OwnerCheckScreenState
    let actions: any OwnerCheckActions
    let onCancel: @MainActor () -> Void
    let now: Date
    @State private var pin = PinBuffer()
    /// The PIN on the keypad first, then the password (``PinThenPassword``); only the password after an unlock that kept
    /// the PIN.
    @State private var steps = PinThenPassword()
    /// The screen's height, for whether the keypad stays fixed above the buttons (``PinThenPassword/keypadFixed(height:typeSize:)``).
    @State private var height: CGFloat = .infinity
    @Environment(\.dynamicTypeSize) private var typeSize
    /// VoiceOver's cursor: to the password on "Next", back to the keypad on "Edit PIN".
    @AccessibilityFocusState private var focus: PinThenPassword.Focus?
    /// The cursor's move still waiting (``PinThenPassword/moveFocus(_:to:after:)``).
    @State private var focusMove: Task<Void, Never>?
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.vettIDColors) private var colors

    /// Fewer checks than this left are shown in the error colour.
    static let warnLeft = 3

    public init(
        state: OwnerCheckScreenState, actions: any OwnerCheckActions, onCancel: @escaping @MainActor () -> Void = {}, now: Date = Date()
    ) {
        self.state = state
        self.actions = actions
        self.onCancel = onCancel
        self.now = now
    }

    /// Opened with [pin] typed and at [steps] (tests: the password step).
    init(state: OwnerCheckScreenState, actions: any OwnerCheckActions, now: Date, pin: PinBuffer, steps: PinThenPassword) {
        self.init(state: state, actions: actions, now: now)
        _pin = State(initialValue: pin)
        _steps = State(initialValue: steps)
    }

    /// The interval at the vault's time scale (STAGING-TIME-SCALE §5.2): "24 hours", on staging "1 hour".
    private var interval: String { state.intervalText }

    private var title: String {
        switch state.mode {
        case .gated: OnboardingStrings.ownerCheckTitleGated
        case .voluntary: OnboardingStrings.ownerCheckTitleVoluntary
        case .holdOff: OnboardingStrings.ownerCheckTitleHoldOff
        }
    }

    private var body0: String {
        switch state.mode {
        case .gated: OnboardingStrings.ownerCheckBodyGated(interval)
        case .voluntary: OnboardingStrings.ownerCheckBodyVoluntary(interval)
        case .holdOff: OnboardingStrings.ownerCheckBodyHoldOff
        }
    }

    private var badPin: Bool {
        if case .badPin? = state.message { true } else { false }
    }

    private var badPassword: Bool {
        if case .badPassword? = state.message { true } else { false }
    }

    private var canSubmit: Bool {
        // The PIN kept for the password-only retry is in the state, not on the keypad.
        if state.pinKept { return state.submitAllowed }
        return state.entriesAllowed && pin.count >= OwnerCheckScreenState.minPin && !state.password.isEmpty
    }

    /// The keypad shows and the check can be answered: "Next" takes the PIN on to the password.
    private var asksNext: Bool { Self.asksNext(state, steps: steps, digits: pin.count) }

    /// "Next" in place of the check's button: the keypad's step, with no check, lock or reads under way (while Lock vault
    /// is sent the keypad is gone, and the button keeps the check's own label with the lock's spinner, as before the
    /// steps).
    static func asksNext(_ state: OwnerCheckScreenState, steps: PinThenPassword, digits: Int) -> Bool {
        state.watch == .none && !state.locked && !state.busy && !state.locking
            && steps.asksNext(asksPin: !state.pinKept, digits: digits, minPin: OwnerCheckScreenState.minPin)
    }

    private var passwordStep: Bool {
        steps.passwordShown(asksPin: !state.pinKept, digits: pin.count, minPin: OwnerCheckScreenState.minPin)
    }

    private func moveFocus(to target: PinThenPassword.Focus) {
        // Only the focus's binding is captured, not the screen and its state (the typed password among it).
        let cursor = $focus
        focusMove = PinThenPassword.moveFocus({ cursor.wrappedValue = $0 }, to: target, after: focusMove)
    }

    private func submit() {
        guard canSubmit else { return }
        if !state.pinKept { actions.setPin(pin.take()) }
        actions.submit()
    }

    public var body: some View {
        if state.passedTick {
            PassedTick(title: title)
        } else if state.passedLockFailed {
            // A dropped pass, then the Lock vault that dropped it failed: the lock's failure stays in view (never silent),
            // with Lock vault again; Continue goes on, the vault being open and its check passed. Existing texts only.
            FormScaffold(
                title: title, primaryLabel: OnboardingStrings.continueLabel, busy: state.locking,
                secondaryLabel: OnboardingStrings.ownerCheckLock,
                onPrimary: { actions.acknowledgePresence() }, onSecondary: { actions.lockVault() }
            ) {
                OwnerCheckMessageView(state: state, title: title)
            }
            .blocksBackGesture(true)
            .accessibilityIdentifier("owner_check_lock_failed_after_pass")
        } else if state.passedUnrecorded {
            FormScaffold(title: title, primaryLabel: OnboardingStrings.continueLabel, onPrimary: { actions.acknowledgePresence() }) {
                PresenceNotice(scaledQuiet: state.scaledQuietText)
                SmallNote(state.stagingNote)
            }
            .accessibilityIdentifier("owner_check_passed_unrecorded")
        } else {
            form
        }
    }

    private var primaryLabel: String {
        if state.watch == .silent { return OnboardingStrings.ownerCheckCheckAgain }
        if state.pinKept { return OnboardingStrings.unlockCheckIn }
        return state.mode == .holdOff ? OnboardingStrings.ownerCheckSubmitHoldOff : OnboardingStrings.ownerCheckSubmit
    }

    private var form: some View {
        // (VAULT-MESSAGING 0.73.0 §3.6.5) While the vault is probably locked "Lock vault" stays offered in every mode; it
        // takes the place of Cancel there, which stays in the navigation bar for a check that can be left.
        FormScaffold(
            title: title,
            message: body0,
            // (ANDROID-PLAN 0.1.124) While the vault verifies: no Check and no Cancel; Lock vault, where it is offered (a gated
            // check), stays enabled throughout.
            primaryLabel: state.checking ? nil : asksNext ? OnboardingStrings.pinStepNext : primaryLabel,
            primaryEnabled: asksNext ? state.entriesAllowed && pin.count >= OwnerCheckScreenState.minPin
                : canSubmit || (state.watch == .silent && !state.locking),
            busy: state.checking ? state.locking : state.busy || state.locking,
            secondaryLabel: state.lockOffered ? OnboardingStrings.ownerCheckLock
                : state.checking ? nil : OnboardingStrings.ownerCheckCancel,
            onPrimary: {
                if asksNext {
                    steps.pinDone = true
                    moveFocus(to: .password)
                } else if state.watch == .silent {
                    actions.checkAgain()
                } else {
                    submit()
                }
            },
            onSecondary: {
                pin.clear()
                if state.lockOffered { actions.lockVault() } else { onCancel() }
            },
            header: {
                VettIDSymbol.verifiedUser.image.font(.system(size: 36)).padding(.top, Spacing.l).accessibilityHidden(true)
            },
            topActions: {
                if state.cancelBesideLock {
                    TopBarTextAction(OnboardingStrings.ownerCheckCancel, enabled: state.cancelAllowed) {
                        pin.clear()
                        onCancel()
                    }
                    .accessibilityIdentifier("owner_check_cancel")
                }
            },
            bottom: { if keypadFixed { keypad } }
        ) {
            if state.checking {
                CheckingWithVault()
                // A failed Lock vault while the dropped check is still out: its notice under the line, never silent.
                if state.awaitingDropped { OwnerCheckMessageView(state: state, title: title) }
            } else {
                fields
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        // A check with the vault cannot be taken back: no back gesture. The check is drawn over the shell, not pushed, so
        // the shell's block holds it (``AppShell``); this one would, were the screen ever pushed onto a stack.
        .blocksBackGesture(state.checking)
        .onDisappear { forgetSecrets() }
        // Digits taken by the submit or dropped: the keypad again.
        .onChange(of: pin.count) { _, digits in steps.digitsChanged(to: digits) }
        // The password typed goes with its step (back to the keypad, the PIN taken or dropped).
        .onChange(of: passwordStep) { _, shown in if !shown, !state.password.isEmpty { actions.setPassword("") } }
        // Locked, or probably locked: digits typed on the hidden keypad do not wait in its buffer.
        .onChange(of: state.locked) { _, locked in
            if locked { pin.clear() }
        }
        .onChange(of: state.watch) { _, watch in
            if watch != .none { pin.clear() }
        }
        .onChange(of: scenePhase) { _, now in
            // IOS-PLAN §6.3: typed secrets are dropped when the app leaves the foreground, and when the iPhone locks.
            if now == .background { forgetSecrets() }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in
            forgetSecrets()
        }
        .accessibilityIdentifier("owner_check")
    }

    /// The form's content: the notices, the entries and the last answer.
    private var fields: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            SmallNote(state.stagingNote)
            if state.presenceUnrecorded { PresenceNotice(scaledQuiet: state.scaledQuietText) }
            if let card = WaitingCardModel.of(state.mode, state.view, now: now) { WaitingCard(model: card) }
            unlockLines
            // (Release L, §3.6.8) The held and daily-check screens say when the vault locks itself.
            if let at = idleLockAtOf(state.mode, state.view, now: now) {
                Text(OnboardingStrings.ownerCheckIdleLockAt(at.formatted(date: .abbreviated, time: .shortened)))
                    .vettIDFont(.bodyMedium)
                    .accessibilityIdentifier("owner_check_idle_lock_at")
            }
            if state.mode == .holdOff {
                NoticeCard(
                    .warning,
                    title: OnboardingStrings.ownerCheckHoldOffWarningTitle,
                    message: OnboardingStrings.ownerCheckHoldOffWarning
                )
                .accessibilityIdentifier("hold_off_warning")
                HoldOffChoices(selected: state.holdOff) { actions.setHoldOff($0) }
            }
            entries
            OwnerCheckMessageView(state: state, title: title)
        }
    }

    /// (IOS-PLAN §6.6; VAULT-MESSAGING §3.6.5 "Ask only for what is used") After an unlock whose check failed: directly under
    /// the counts, the approved lines. The tenth failure locked the vault: the existing lock text, no retry.
    @ViewBuilder private var unlockLines: some View {
        // (VAULT-MESSAGING 0.73.0 §3.6.5) A lock found by a read without a known cause: the locked line, not the ten-checks
        // text.
        if state.locked, state.lockCauseUnknown {
            Text(OnboardingStrings.unlockLockConfirmed)
                .vettIDFont(.bodyMedium)
                .announced(OnboardingStrings.unlockLockConfirmed)
                .accessibilityIdentifier("owner_check_locked_unknown")
        }
        // Probably locked: the approved lines; the fields are not offered.
        if state.watch != .none, !state.locked {
            let text = state.watch == .checking
                ? OnboardingStrings.ownerCheckProbablyLockedChecking : OnboardingStrings.ownerCheckProbablyLockedSilent
            Text(text)
                .vettIDFont(.bodyMedium)
                .announced(text, .assertive)
                .accessibilityIdentifier("owner_check_probably_locked")
        }
        if state.locked, !state.lockCauseUnknown {
            NoticeCard(
                .urgent, title: OnboardingStrings.unlockOwnerCheckLockedTitle, message: OnboardingStrings.unlockOwnerCheckLockedBody,
                announce: .assertive
            )
            .accessibilityIdentifier("owner_check_locked")
        }
        if let left = state.unlockedWrong, !state.locked {
            Text(OnboardingStrings.unlockCheckPasswordWrong(left))
                .vettIDFont(.bodyMedium)
                .announced(OnboardingStrings.unlockCheckPasswordWrong(left), .assertive)
                .accessibilityIdentifier("owner_check_unlocked_wrong")
        }
        if state.unlockedOpen, !state.locked {
            // The approved wording of the backoff state (IOS-PLAN 0.1.48; VAULT-MESSAGING 0.71.1 §3.6.5).
            Text(OnboardingStrings.unlockCheckOpenWaiting)
                .vettIDFont(.bodyMedium)
                .announced(OnboardingStrings.unlockCheckOpenWaiting)
                .accessibilityIdentifier("owner_check_unlocked_open")
        }
    }

    /// The keypad (not after an unlock whose PIN was kept) and the password (§3.6.5: one screen for both): the keypad first,
    /// then in its place the PIN as dots and the password (``PinThenPassword``); neither once the vault locked.
    @ViewBuilder private var entries: some View {
        if !keypadFixed { keypad }
        if !state.locked, state.watch == .none {
            entryFields
        }
    }

    /// The keypad stays above the buttons, out of the scroll, unless the screen is short or the text an accessibility size
    /// (then it scrolls with the rest, which a fixed keypad would leave no room).
    private var keypadFixed: Bool { PinThenPassword.keypadFixed(height: height, typeSize: typeSize) }

    /// The keypad (above the buttons, or in the form: ``keypadFixed``; no notice pushes its keys past the edge), with a wrong
    /// password said over it: the PIN was taken, so the member is back here (§3.6.5 keeps neither entry). Not in the
    /// password step, after an unlock that kept the PIN, once the vault locked or is probably locked, or while the check or
    /// a lock is sent (its dimmed keys would be read by VoiceOver; it comes back with the answer), nor under "Checking with
    /// your vault…" while a check whose answer is dropped is still out after a failed Lock vault.
    static func keypadShown(_ state: OwnerCheckScreenState, passwordStep: Bool) -> Bool {
        !state.locked && state.watch == .none && !state.pinKept && !passwordStep && !state.busy && !state.locking
            && !state.checking
    }

    @ViewBuilder private var keypad: some View {
        if Self.keypadShown(state, passwordStep: passwordStep) {
            VStack(spacing: Spacing.s) {
                if badPassword {
                    Text(OnboardingStrings.ownerCheckBadPassword)
                        .vettIDFont(.bodySmall)
                        .foregroundStyle(colors.error)
                        .frame(maxWidth: .infinity)
                        .multilineTextAlignment(.center)
                        .announced(OnboardingStrings.ownerCheckBadPassword, .assertive)
                        .accessibilityIdentifier("owner_check_password_error")
                }
                PinEntry(
                    label: OnboardingStrings.ownerCheckPinLabel,
                    buffer: pin,
                    error: badPin && pin.count == 0 ? OnboardingStrings.ownerCheckBadPin : nil,
                    failure: badPin ? OnboardingStrings.ownerCheckBadPin : nil,
                    identifier: "owner_check_pin"
                )
                .disabled(!state.entriesAllowed)
                .accessibilityFocused($focus, equals: .keypad)
            }
            .padding(.top, Spacing.s)
        }
    }

    @ViewBuilder private var entryFields: some View {
        if !state.pinKept, passwordStep {
            EnteredPin(label: OnboardingStrings.ownerCheckPinLabel, digits: pin.count, identifier: "owner_check_pin") {
                steps.pinDone = false
                moveFocus(to: .keypad)
            }
            .disabled(!state.entriesAllowed)
            .padding(.top, Spacing.s)
        }
        if passwordStep {
            SecretField(
                OnboardingStrings.ownerCheckPasswordLabel,
                text: Binding(get: { state.password }, set: { actions.setPassword($0) }),
                // After a wrong password the keypad said it (the PIN not kept); the field says it only when it is the only entry.
                error: badPassword && state.pinKept ? OnboardingStrings.ownerCheckBadPassword : nil,
                errorPriority: .assertive,
                // Given the keyboard when "Next" brings it, not when the PIN was kept (the screen opens on it then).
                focus: !state.pinKept,
                onSubmit: submit
            )
            .disabled(!state.entriesAllowed)
            .accessibilityFocused($focus, equals: .password)
            .accessibilityIdentifier("owner_check_password")
        }
    }

    private func forgetSecrets() {
        pin.clear()
        focusMove?.cancel()
        actions.forgetSecrets()
    }
}

/// The checks left, a running backoff, and the last answer: a failure shows at once, a backoff counting down included (a
/// Lock vault that failed during it is never hidden until the countdown ends).
struct OwnerCheckMessageView: View {
    let state: OwnerCheckScreenState
    let title: String
    @Environment(\.vettIDColors) private var colors

    /// What the view shows of [state].
    struct Lines: Equatable {
        var checksLeft: Int?
        /// The backoff's seconds left, counting down.
        var wait: Int64?
        /// A backoff whose wait the vault did not say.
        var backoff = false
        var maybeCounted: Int?
        var failure: FailureKind?
    }

    static func lines(_ state: OwnerCheckScreenState) -> Lines {
        var l = Lines()
        // The approved line says the tries left itself, and the lock text needs no count beside it.
        if let left = state.checksLeft, state.unlockedWrong == nil, !state.locked, state.watch == .none { l.checksLeft = left }
        if state.waitSeconds > 0 {
            l.wait = state.waitSeconds
        } else if state.message == .backoff {
            l.backoff = true
        } else if case .maybeCounted(let atLeast)? = state.message {
            l.maybeCounted = atLeast
        }
        // (chosen; not in the spec) Beside a running countdown too: the member's Lock vault may fail during it.
        if case .failed(let kind, _)? = state.message { l.failure = kind }
        return l
    }

    var body: some View {
        let lines = Self.lines(state)
        if let left = lines.checksLeft {
            Text(OnboardingStrings.ownerCheckChecksLeft(left))
                .vettIDFont(.bodyMedium)
                .foregroundStyle(left <= OwnerCheckScreen.warnLeft ? colors.error : colors.onSurfaceVariant)
                .announced(OnboardingStrings.ownerCheckChecksLeft(left))
                .accessibilityIdentifier("owner_check_left")
        }
        if let wait = lines.wait {
            Text(OnboardingStrings.ownerCheckBackoffWait(formatWait(wait)))
                .vettIDFont(.bodyMedium)
                // Said once when the wait starts, never at each tick.
                .accessibilityLabel(OnboardingStrings.ownerCheckBackoffWait(spokenDuration(wait)))
                .announcedOnce(OnboardingStrings.ownerCheckBackoffWait(spokenDuration(wait)))
                .accessibilityIdentifier("owner_check_wait")
        }
        if lines.backoff {
            Text(OnboardingStrings.ownerCheckBackoff).vettIDFont(.bodyMedium).announced(OnboardingStrings.ownerCheckBackoff)
        }
        if let atLeast = lines.maybeCounted {
            // (VAULT-MESSAGING 0.73.2 §3.6.5) The check may have counted: the fewest tries that may remain.
            Text(OnboardingStrings.unlockCheckMaybeCounted(atLeast))
                .vettIDFont(.bodyMedium)
                .announced(OnboardingStrings.unlockCheckMaybeCounted(atLeast), .assertive)
                .accessibilityIdentifier("owner_check_maybe_counted")
        }
        if let kind = lines.failure {
            NoticeCard(.urgent, title: kind.title(or: title), message: kind.message(timeScale: state.timeScale), announce: .assertive)
                .accessibilityIdentifier("owner_check_failed")
        }
    }
}

/// ANDROID-PLAN "Owner check and status" (release R): the vault could not record that the member was here.
struct PresenceNotice: View {
    /// The recovery quiet period on a scaled vault ("3 hours" on staging); nil in real time, where the text says the
    /// approved "three days".
    let scaledQuiet: String?

    static func body(_ scaledQuiet: String?) -> String {
        scaledQuiet.map(OnboardingStrings.ownerCheckPresenceBodyScaled) ?? OnboardingStrings.ownerCheckPresenceBody
    }

    var body: some View {
        NoticeCard(.warning, title: OnboardingStrings.ownerCheckPresenceTitle, message: Self.body(scaledQuiet), announce: .polite)
            .accessibilityIdentifier("owner_check_presence")
    }
}

/// `vault.held`'s counts (§3.6.5: "3 new messages waiting"): no names, no content; or that they are not known yet.
struct WaitingCard: View {
    let model: WaitingCardModel

    static func text(_ m: WaitingCardModel) -> String {
        let counts: String
        if let w = m.counts {
            var lines: [String] = []
            if w.messages > 0 { lines.append(OnboardingStrings.ownerCheckWaitingMessages(w.messages)) }
            if w.requests > 0 { lines.append(OnboardingStrings.ownerCheckWaitingRequests(w.requests)) }
            if w.calls > 0 { lines.append(OnboardingStrings.ownerCheckWaitingCalls(w.calls)) }
            if w.other > 0 { lines.append(OnboardingStrings.ownerCheckWaitingOther(w.other)) }
            counts = lines.isEmpty ? OnboardingStrings.ownerCheckWaitingNone : lines.joined(separator: "\n")
        } else {
            counts = OnboardingStrings.ownerCheckWaitingUnknown
        }
        guard let held = m.held else { return counts }
        return counts + "\n\n" + (held ? OnboardingStrings.ownerCheckHeldNote : OnboardingStrings.ownerCheckDueNote)
    }

    var body: some View {
        NoticeCard(.info, title: OnboardingStrings.ownerCheckWaitingTitle, message: Self.text(model))
            .accessibilityIdentifier("owner_check_waiting")
    }
}

/// How long the hold stays off: one choice of five.
struct HoldOffChoices: View {
    let selected: HoldOffChoice
    let onPick: @MainActor (HoldOffChoice) -> Void
    @Environment(\.vettIDColors) private var colors

    static func label(_ c: HoldOffChoice) -> String {
        switch c {
        case .untilTurnedOn: OnboardingStrings.ownerCheckHoldOffNever
        case .oneDay: OnboardingStrings.ownerCheckHoldOff1d
        case .threeDays: OnboardingStrings.ownerCheckHoldOff3d
        case .oneWeek: OnboardingStrings.ownerCheckHoldOff1w
        case .thirtyDays: OnboardingStrings.ownerCheckHoldOff30d
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(OnboardingStrings.ownerCheckHoldOffUntil).vettIDFont(.titleSmall).accessibilityAddTraits(.isHeader)
            ForEach(HoldOffChoice.allCases, id: \.self) { c in
                Button { onPick(c) } label: {
                    HStack(spacing: Spacing.m) {
                        (c == selected ? VettIDSymbol.radioChecked : VettIDSymbol.radioUnchecked).image
                            .foregroundStyle(c == selected ? colors.primary : colors.onSurfaceVariant)
                        Text(Self.label(c)).vettIDFont(.bodyMedium).foregroundStyle(colors.onSurface)
                        Spacer()
                    }
                    .frame(minHeight: Spacing.touchTarget)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(c == selected ? [.isSelected] : [])
                .accessibilityIdentifier("hold_off_\(c)")
            }
        }
    }
}

/// The app lock's screen (ANDROID-PLAN D6): shown instead of the app while it is locked. "Unlock" asks iOS for Face ID,
/// Touch ID or the passcode ([passcodeOnly]: the passcode); [lockedOut]: Face ID or Touch ID is locked after too many
/// attempts, and the member unlocks the iPhone with its passcode first. Mirrors vettid-android `AppLockScreen`.
public struct AppLockScreen: View {
    let passcodeOnly: Bool
    let lockedOut: Bool
    let onUnlock: @MainActor () -> Void

    public init(passcodeOnly: Bool, lockedOut: Bool = false, onUnlock: @escaping @MainActor () -> Void) {
        self.passcodeOnly = passcodeOnly
        self.lockedOut = lockedOut
        self.onUnlock = onUnlock
    }

    public var body: some View {
        FormScaffold(
            title: OnboardingStrings.appLockTitle,
            message: passcodeOnly ? OnboardingStrings.appLockBodyPasscode : OnboardingStrings.appLockBody,
            primaryLabel: OnboardingStrings.appLockUnlock,
            onPrimary: onUnlock,
            header: { VettIDSymbol.lock.image.font(.system(size: 36)).padding(.top, Spacing.l).accessibilityHidden(true) }
        ) {
            if lockedOut {
                NoticeCard(.warning, title: OnboardingStrings.appLockTitle, message: OnboardingStrings.appLockLockedOut)
                    .accessibilityIdentifier("app_lock_locked_out")
            }
        }
        .accessibilityIdentifier("app_lock_screen")
    }
}
#endif
