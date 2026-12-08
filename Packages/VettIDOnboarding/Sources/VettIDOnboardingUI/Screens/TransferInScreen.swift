#if os(iOS)
import SwiftUI
import UIKit
import VettIDData
import VettIDOnboarding
import VettIDUI

/// The direct transfer on this (new) phone (VAULT-MESSAGING §6.7.1), one step for [state] (stateless): the choice between
/// scanning and pasting the old phone's code, the camera, the pasted code, the wait for the vault, the safety code to
/// compare, and the outcomes. [camera] replaces the camera preview (previews, the screen catalog). [finishPane]: "Finish the
/// move" after the approval of a transfer that gave this phone its own secret (release R, VAULT-MESSAGING §11.14.10);
/// without it (or without a phone secret) the move's own last screen. [onLeave] returns to the onboarding choice. Mirrors
/// vettid-android `TransferInContent`.
public struct TransferInContent: View {
    @Environment(\.vettIDTimeScale) private var timeScale
    let state: TransferInState
    let actions: any TransferInActions
    let onLeave: @MainActor () -> Void
    let camera: AnyView?
    let finishPane: AnyView?
    /// The recovery, offered when the move stopped on this phone (``TransferInStep/stopped``).
    let onRecover: @MainActor () -> Void

    public init(
        state: TransferInState,
        actions: any TransferInActions = NoTransferInActions(),
        onLeave: @escaping @MainActor () -> Void = {},
        camera: AnyView? = nil,
        finishPane: AnyView? = nil,
        onRecover: @escaping @MainActor () -> Void = {}
    ) {
        self.state = state
        self.actions = actions
        self.onLeave = onLeave
        self.camera = camera
        self.finishPane = finishPane
        self.onRecover = onRecover
    }

    /// The note the check shows the whole time it runs (as vettid-android does): Back stays, and the app can be left.
    static func leaveNote(_ state: TransferInState) -> String? {
        state.step == .compare && state.checking ? MoveStrings.transferInCheckingLeave : nil
    }

    /// The text of the notice for a cancel that did not take effect; none without one.
    static func cancelNoticeText(_ notice: CancelNotice?) -> String? {
        switch notice {
        case .refused: MoveStrings.transferInCancelRefused
        case .notReached: MoveStrings.transferInCancelNotReached
        case nil: nil
        }
    }

    private var back: @MainActor () -> Void {
        let actions = actions
        let onLeave = onLeave
        return { if !actions.back() { onLeave() } }
    }

    public var body: some View {
        Group { screen }
            .alert(MoveStrings.cancelMoveTitle, isPresented: confirming) {
                // Explicit actions, not the binding's setter: the question closes by the state alone.
                Button(MoveStrings.cancelMoveKeep, role: .cancel) { Self.answer(keepWaiting: true, actions) }
                    .accessibilityIdentifier("keep_waiting_button")
                Button(MoveStrings.cancelMoveConfirm, role: .destructive) { Self.answer(keepWaiting: false, actions) }
                    .accessibilityIdentifier("confirm_button")
            } message: {
                Text(MoveStrings.cancelMoveBody)
            }
            .announcesStepChanges(of: state.step)
            // The comparison and the waits for the old phone run for minutes (up to 11); the screen stays on.
            .keepsScreenOn(state.step == .connecting || state.step == .compare)
    }

    /// The answers of "Cancel the move?": Keep waiting abandons nothing, Cancel the move abandons.
    static func answer(keepWaiting: Bool, _ actions: any TransferInActions) {
        if keepWaiting { actions.dismissCancel() } else { actions.confirmCancel() }
    }

    /// "Cancel the move?" while a transfer to this phone waits (ANDROID-PLAN 0.1.141, 0.1.142).
    private var confirming: Binding<Bool> { Binding(get: { state.confirmCancel }, set: { _ in }) }

    @ViewBuilder private var screen: some View {
        switch state.step {
        case .intro: intro
        case .scan: scan
        case .paste: paste
        case .connecting:
            FormScaffold(
                title: MoveStrings.transferInTitle, primaryLabel: nil, secondaryLabel: MoveStrings.transferInCancel,
                onPrimary: {}, onSecondary: actions.cancel
            ) {
                WaitingRow(text: MoveStrings.transferInConnecting, identifier: "connecting")
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("transfer_in_connecting")
        case .compare: compare
        case .done:
            if state.phoneSecret, let finishPane {
                finishPane
            } else {
                MovedScreen(body: MoveStrings.onboardingMovedTransferredBody, busy: state.busy, error: state.error, onGo: actions.finish)
            }
        case .rejected:
            Outcome(
                title: MoveStrings.transferInRejectedTitle, body: MoveStrings.transferInRejectedBody,
                primary: MoveStrings.transferInAgain, onPrimary: actions.again, onBack: onLeave
            )
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("transfer_rejected")
        case .timedOut:
            Outcome(
                title: MoveStrings.transferInTimeoutTitle, body: MoveStrings.transferInTimeoutBody,
                primary: MoveStrings.transferInAgain, onPrimary: actions.again, onBack: onLeave
            )
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("transfer_timed_out")
        case .notAnswered:
            Outcome(
                title: MoveStrings.transferInNoAnswerTitle, body: MoveStrings.transferInNoAnswer,
                primary: MoveStrings.transferInScanNew, onPrimary: actions.again, onBack: onLeave
            )
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("transfer_not_answered")
        case .stopped:
            // A new code, or the recovery (the welcome screen's own entry), as the body says.
            Outcome(
                title: MoveStrings.transferInStoppedTitle, body: MoveStrings.transferInStoppedBody,
                primary: MoveStrings.transferInScanNew, onPrimary: actions.again, onBack: onLeave,
                link: (OnboardingStrings.elsewhereRecover, onRecover)
            )
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("transfer_stopped")
        }
    }

    private var intro: some View {
        FormScaffold(
            title: MoveStrings.transferInTitle, message: MoveStrings.transferInBody, primaryLabel: MoveStrings.transferInScan,
            secondaryLabel: MoveStrings.transferInPaste, onPrimary: actions.scan, onSecondary: actions.paste, onBack: back
        ) {
            VStack(alignment: .leading, spacing: Spacing.l) {
                NoticeCard(.info, title: MoveStrings.recoverNeedTitle, message: MoveStrings.transferInNeedBody)
                MoveFailure(kind: state.error, code: state.errorCode, timeScale: timeScale)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("transfer_in")
    }

    private var scan: some View {
        // After a refusal or a failure the camera reads the same QR again and it is not sent again: "Try again" scans anew
        // (the model forgets the refused text), as the recovery's scan does.
        let retry = state.inputProblem != nil || state.error != nil
        return FormScaffold(
            title: MoveStrings.transferInScanTitle, message: MoveStrings.transferInScanBody,
            primaryLabel: retry ? RecoveryScreenStrings.onboardingOpenTryAgain : nil,
            secondaryLabel: MoveStrings.transferInPaste, onPrimary: actions.scan, onSecondary: actions.paste, onBack: back
        ) {
            VStack(alignment: .leading, spacing: Spacing.l) {
                ScannerBox(onText: actions.scanned, onTypeInstead: actions.paste, camera: camera, typeLabel: MoveStrings.transferInPaste)
                InputProblem(kind: state.inputProblem)
                MoveFailure(kind: state.error, code: state.errorCode, timeScale: timeScale)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("transfer_in_scan")
    }

    private var paste: some View {
        FormScaffold(
            title: MoveStrings.transferInPasteTitle, message: MoveStrings.transferInPasteBody,
            primaryLabel: MoveStrings.transferInPasteSubmit,
            primaryEnabled: !state.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, busy: state.busy,
            onPrimary: actions.submitInput, onBack: back
        ) {
            VStack(alignment: .leading, spacing: Spacing.l) {
                // The code is typed or pasted in a field without AutoFill, suggestions or keyboard learning (IOS-PLAN §6.5), and
                // out of captures (§6.4; chosen; not in the spec).
                CaptureProtected {
                    SecretTextEditor(
                        MoveStrings.transferInPasteLabel, text: Binding(get: { state.input }, set: { actions.setInput($0) }),
                        placeholder: MoveStrings.transferInPasteLabel, isError: state.inputProblem != nil
                    )
                }
                .accessibilityIdentifier("transfer_code")
                InputProblem(kind: state.inputProblem)
                MoveFailure(kind: state.error, code: state.errorCode, timeScale: timeScale)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("transfer_in_paste")
    }

    private var compare: some View {
        FormScaffold(
            title: state.checking ? MoveStrings.transferInCheckingTitle : MoveStrings.transferInCompareTitle,
            message: state.checking ? nil : MoveStrings.transferInCompareBody, primaryLabel: nil,
            // No abandon from the end of the vault's 10 minutes (§11.14.10 rule 5): Back only leaves then.
            secondaryLabel: state.closing ? nil : MoveStrings.transferInCancel, onPrimary: {}, onSecondary: actions.cancel,
            // Back asks "Cancel the move?" (the app has no edge swipe: its screens are not pushed); from minute 10 it does
            // nothing, so it is not shown (chosen; not in the spec).
            onBack: state.closing ? nil : back
        ) {
            VStack(alignment: .leading, spacing: Spacing.l) {
                if state.checking {
                    // Past the deadline the old phone can no longer approve: no code to compare, and no time left to count.
                    WaitingRow(text: MoveStrings.transferInChecking, identifier: "checking_old_phone")
                    if let note = Self.leaveNote(state) {
                        NoticeCard(.info, title: note, message: "", announce: .polite).accessibilityIdentifier("checking_leave_hint")
                    }
                } else {
                    if let sas = state.sas { SasBox(sas: sas) }
                    if state.relayBusy {
                        NoticeCard(.info, title: MoveStrings.transferInRelayBusy, message: "", announce: .polite)
                            .accessibilityIdentifier("relay_busy_hint")
                    }
                    WaitingRow(
                        text: MoveStrings.transferInWaiting(formatWait(state.secondsLeft)), identifier: "waiting_old_phone",
                        timeLeft: (state.secondsLeft, MoveStrings.transferInWaiting(spokenDuration(state.secondsLeft)))
                    )
                }
                // Under the code and the wait, above Cancel (chosen; not in the spec): why a confirmed cancel did not take effect.
                if let notice = state.cancelNotice, let text = Self.cancelNoticeText(notice) {
                    NoticeCard(.warning, title: text, message: "", announce: .assertive)
                        .accessibilityIdentifier(notice == .refused ? "cancel_refused_notice" : "cancel_not_reached_notice")
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("transfer_in_compare")
    }
}

/// A failure as a notice: the vault's own text, or "Your vault did not answer…" when it did not answer; a new code refused
/// while the last move cannot be abandoned ([code] ``VaultManager/codeTransferWaiting``) says that a move is under way.
struct MoveFailure: View {
    let kind: FailureKind?
    let code: String?
    let timeScale: UInt64

    /// The notice's text for [kind] with its [code].
    static func message(_ kind: FailureKind, code: String?, timeScale: UInt64) -> String {
        kind == .noResponse ? MoveStrings.transferInNoAnswer : kind.message(code: code, timeScale: timeScale)
    }

    var body: some View {
        if let kind {
            NoticeCard(
                .urgent, title: MoveStrings.recoverFailedTitle, message: Self.message(kind, code: code, timeScale: timeScale),
                announce: .assertive
            )
            .accessibilityIdentifier("error")
        }
    }
}

/// Why the scanned or pasted text is not used.
private struct InputProblem: View {
    let kind: FailureKind?

    var body: some View {
        if let kind {
            NoticeCard(
                .warning, title: MoveStrings.recoverFailedTitle,
                message: kind == .inviteExpired ? MoveStrings.transferInExpiredCode : MoveStrings.transferInNotTransfer,
                announce: .assertive
            )
            .accessibilityIdentifier("code_refused")
        }
    }
}

/// An outcome with "Try again" and "Back".
private struct Outcome: View {
    let title: String
    let message: String
    let primary: String
    let onPrimary: @MainActor () -> Void
    let onBack: @MainActor () -> Void
    let link: (text: String, action: @MainActor () -> Void)?

    init(
        title: String, body: String, primary: String, onPrimary: @escaping @MainActor () -> Void,
        onBack: @escaping @MainActor () -> Void, link: (text: String, action: @MainActor () -> Void)? = nil
    ) {
        self.title = title
        self.message = body
        self.primary = primary
        self.onPrimary = onPrimary
        self.onBack = onBack
        self.link = link
    }

    var body: some View {
        FormScaffold(
            title: title, message: message, primaryLabel: primary, secondaryLabel: MoveStrings.moveBack, onPrimary: onPrimary,
            onSecondary: onBack
        ) {
            if let link { TextLink(link.text, identifier: "transfer_outcome_link", action: link.action) }
        }
    }
}

/// "Your vault is connected to this phone now", after a recovery or a transfer: the vault itself never is on a phone.
/// Mirrors vettid-android `MovedScreen`.
public struct MovedScreen: View {
    let message: String
    let onGo: @MainActor () -> Void
    /// "Go" is on its way, or failed with [error] (said under the text; the button tries again).
    let busy: Bool
    let error: FailureKind?
    @Environment(\.vettIDTimeScale) private var timeScale

    public init(body: String, busy: Bool = false, error: FailureKind? = nil, onGo: @escaping @MainActor () -> Void) {
        self.message = body
        self.busy = busy
        self.error = error
        self.onGo = onGo
    }

    public var body: some View {
        FormScaffold(
            title: MoveStrings.onboardingMovedTitle, message: message, primaryLabel: MoveStrings.onboardingMovedGo, busy: busy,
            onPrimary: onGo,
            header: {
                VStack(spacing: Spacing.l) {
                    Spacer().frame(height: Spacing.xl)
                    RookLogo(height: 72)
                }
            }
        ) {
            if let error {
                NoticeCard(
                    .urgent, title: OnboardingStrings.progressFailed, message: error.message(timeScale: timeScale), announce: .assertive
                )
                    .accessibilityIdentifier("error")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("moved")
    }
}

/// The transfer on this phone with its view model, made when it first appears. [vault]: also the repository "Finish the move"
/// reads. The model is owned here; a transfer under way is cancelled (nothing was approved, so nothing changes) and the
/// pasted code forgotten when the screen goes, whatever took it away; after the approval the screen goes on to the move's
/// last screen (``OnboardingRoutes/movedIn``) and the model is left as it is. Mirrors vettid-android `TransferInFlow`.
public struct TransferInRoute: View {
    private let move: any MoveRepository
    private let vault: any VaultRepository
    /// The phase the screen is left in (``leave(_:move:movedIn:phase:)``); none: the onboarding's.
    private let account: (any AccountRepository)?
    private let onLeave: @MainActor () -> Void
    private let onRecover: @MainActor () -> Void
    private let camera: AnyView?
    @Environment(\.scenePhase) private var scenePhase
    @State private var model: TransferInViewModel?

    public init(
        move: any MoveRepository, vault: any VaultRepository, account: any AccountRepository,
        onLeave: @escaping @MainActor () -> Void, onRecover: @escaping @MainActor () -> Void = {}, camera: AnyView? = nil
    ) {
        self.init(move: move, vault: vault, account: account, onLeave: onLeave, onRecover: onRecover, camera: camera, model: nil)
    }

    /// TEST ONLY: [model] is the route's own from the start (a transfer already under way).
    init(
        move: any MoveRepository, vault: any VaultRepository, account: (any AccountRepository)? = nil,
        onLeave: @escaping @MainActor () -> Void, onRecover: @escaping @MainActor () -> Void = {}, camera: AnyView?,
        model: TransferInViewModel?
    ) {
        self.move = move
        self.vault = vault
        self.account = account
        self.onLeave = onLeave
        self.onRecover = onRecover
        self.camera = camera
        _model = State(initialValue: model)
    }

    public var body: some View {
        TransferInContent(
            state: model?.state ?? TransferInState(), actions: model ?? NoTransferInActions(), onLeave: onLeave, camera: camera,
            finishPane: AnyView(FinishMoveRoute(vault: vault) { model?.finish() }), onRecover: onRecover
        )
        .onAppear { if model == nil { model = TransferInViewModel(move: move, vault: vault) } }
        .onDisappear { Self.leave(model, move: move, movedIn: vault.movedIn, phase: account?.phase ?? .signedOut) }
        // The pasted code is also forgotten when the app leaves the foreground and when the iPhone locks (IOS-PLAN §6.3;
        // chosen; vettid-android has no such rule).
        .onChange(of: scenePhase) { _, now in
            if now == .background { model?.forgetCode() }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in
            model?.forgetCode()
        }
    }

    /// The screen goes: a transfer under way is cancelled, and the pasted code is forgotten. Not when the transfer completed
    /// ([movedIn]): the approval can replace this screen with the move's last screen before the model shows it, and then
    /// nothing is dropped. Nor when the vault's [phase] took the onboarding away (a read that could not reach the vault, a
    /// lock): the member did not leave, so a transfer whose start is stored is waited for in the background instead, and
    /// its screen comes back with the phase (``SetupStage/transferWaiting``).
    static func leave(_ model: TransferInViewModel?, move: any MoveRepository, movedIn: Bool, phase: AppPhase) {
        guard let model else { return }
        model.setInput("")
        guard !movedIn else { return }
        // (ANDROID-PLAN 0.1.141) A transfer whose code was shown (or a different code waiting behind "Cancel the move?") is
        // never abandoned by leaving the screen: the manager waits for it in the background, as from minute 10 (§11.14.10
        // rule 5), and how it ended is told on the welcome screen. The same when the screen went with the onboarding (chosen;
        // not in the spec): only the member's own confirmed cancel abandons. Not while a scan is connecting: its handshake
        // is dropped as when the member leaves (IOS-PLAN 0.1.83).
        let step = model.state.step
        let tookAway = !onboards(phase) && move.transferStartedAt != nil && step != .connecting
        if !model.state.abandoning, step == .compare || model.state.pendingCode != nil || tookAway {
            model.handOver()
            move.waitForTransferInBackground()
            return
        }
        // A confirmed cancel's abandon is under way: it runs on, whatever the screen does (it waits in the background itself when
        // it fails).
        guard !model.state.abandoning, cancels(step) else { return }
        // A handshake with no code shown: dropped only when none waits (read first: a transfer that waits, or cannot be read
        // back, is waited for in the background instead, never dropped unasked). The model is freed with the screen and takes
        // its own work with it, so this runs on a task of its own.
        model.handOver()
        Task { @MainActor in
            do {
                if try await move.transferInWaiting() == nil {
                    // A drop that fails leaves a stored start that nothing waits for: the background does.
                    do { try await move.abandonTransferIn() } catch { move.waitForTransferInBackground() }
                } else {
                    move.waitForTransferInBackground()
                }
            } catch {
                move.waitForTransferInBackground()
            }
        }
    }

    /// The steps in which leaving drops the transfer (the handshake is under way, no code shown yet); once the code is shown
    /// it is handed to the background instead.
    static func cancels(_ step: TransferInStep) -> Bool { step == .connecting }

    /// Whether [phase] shows the onboarding, where this screen is (the app's root shows another flow otherwise).
    static func onboards(_ phase: AppPhase) -> Bool {
        switch phase {
        case .signedOut, .setup: true
        default: false
        }
    }
}
#endif
