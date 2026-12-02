#if os(iOS)
import SwiftUI
import UIKit
import VettIDApprovals
import VettIDData
import VettIDUI

/// What the decision screen can ask for. Mirrors vettid-android `DecisionActions`.
public struct DecisionActions {
    public var onBack: @MainActor () -> Void = {}
    /// The screen's own request is answered: the screen closes itself, not whichever screen is on top by then (an answer can land
    /// while another request's screen is in front of this one). Tells whether it removed the screen; nil: ``onBack``.
    public var onDone: (@MainActor () -> Bool)?
    /// What the bottom Back or Close of a screen that says its request is over does: it closes the screen's own route like an
    /// answer does (``onDone``), so a screen under it settles; only the navigation bar's Back (``onBack``) is a plain pop. A screen
    /// that is no longer in the path (``onDone`` removed nothing) still leaves, by ``onBack`` (chosen; not in the spec).
    var closing: @MainActor () -> Void {
        let done = onDone, back = onBack
        return { if !(done?() ?? false) { back() } }
    }
    public var onPassword: @MainActor (String) -> Void = { _ in }
    public var onApprove: @MainActor () -> Void = {}
    /// An access-session request's length chosen, in seconds.
    public var onChooseSeconds: @MainActor (Int) -> Void = { _ in }
    public var onDeny: @MainActor () -> Void = {}
    public var onAskBlock: @MainActor (Bool) -> Void = { _ in }
    public var onBlock: @MainActor () -> Void = {}
    /// Ticks or unticks an item of a share decision.
    public var onToggleShareItem: @MainActor (String) -> Void = { _ in }
    /// A grant request (§10.12): tick an entry, answer a category entry with an item, set uses and lifetime.
    public var onToggleGrant: @MainActor (Int) -> Void = { _ in }
    public var onAnswerGrant: @MainActor (Int, String) -> Void = { _, _ in }
    public var onGrantUses: @MainActor (Int?) -> Void = { _ in }
    public var onGrantExpiresIn: @MainActor (Int?) -> Void = { _ in }
    /// Leaves a critical use's result.
    public var onFinish: @MainActor () -> Void = {}
    /// A renewal request (VAULT-MESSAGING 0.78.0 §6.8 step 3): "Deny and end access now" asks the confirmation; it ends
    /// access; it closes; a failure's OK.
    public var onAskEndAccess: @MainActor () -> Void = {}
    public var onEndAccess: @MainActor () -> Void = {}
    public var onDismissEndAccess: @MainActor () -> Void = {}
    public var onDismissEndFailure: @MainActor () -> Void = {}
    /// A withdrawn request's "Mute requests from …": asks (true) or cancels (false); a service connection's is confirmed.
    public var onAskMute: @MainActor (Bool) -> Void = { _ in }
    /// The mute confirmed.
    public var onMute: @MainActor () -> Void = {}
    /// The screen left or the app went to the background: the password goes.
    public var onForgetSecrets: @MainActor () -> Void = {}
    /// An approval's document (VAULT-MESSAGING 0.89.0 §10.4): its fetch again after a failure, and its end on screen.
    public var onRetryDocument: @MainActor () -> Void = {}
    /// The item list could not be read: read it again (``ApprovalDetailState/offersItemsRetry``).
    public var onRetryItems: @MainActor () -> Void = {}
    /// A run's cwd rule could not be read: read it again (``ApprovalDetailState/cwdCheck``).
    public var onRetryCwd: @MainActor () -> Void = {}
    /// The whole of the document of that hash, in that generation, has been on screen.
    public var onDocumentShownWhole: @MainActor (String, Int) -> Void = { _, _ in }

    public init() {}
}

/// One approval (ANDROID-PLAN §4 Approvals): what is asked and by whom, then approve or deny, with the credential password
/// on the secret field of IOS-PLAN §6.5 for the critical actions. "Already decided" once it left the list without a
/// decision here, "No longer on this phone" when it was not held when the screen opened (IOS-PLAN §6.9); a critical use's
/// result before the screen closes. Mirrors vettid-android `ApprovalDetailScreen`.
public struct ApprovalDetailScreen: View {
    @Environment(\.scenePhase) private var scenePhase
    let state: ApprovalDetailState
    let actions: DecisionActions
    /// The screen's second (``DecisionSettle``): swapped in over another request, opened by a tap that waited for a cover, open
    /// when a cover came up, or kept across the release gate. Every decision is shown disabled meanwhile (the route also refuses
    /// it at the action); Back stays.
    let settling: Bool

    public init(state: ApprovalDetailState, actions: DecisionActions, settling: Bool = false) {
        self.state = state
        self.actions = actions
        self.settling = settling
    }

    public var body: some View {
        screenBody.holdsInput(state.holdsInput).environment(\.approvalsSettling, settling)
    }

    @ViewBuilder private var screenBody: some View {
        Group {
            if let a = state.approval, !state.gone {
                if state.withdrawn {
                    // No countdown: a withdrawn request no longer expires on screen.
                    withdrawn(a)
                } else if let status = state.criticalResult {
                    result(status)
                } else if let outcome = state.outcome {
                    held(a, outcome)
                } else if state.retryUntil != nil || a.exp != nil || state.sessionEnd != nil {
                    // A password backoff counts down and the approve button comes back at its end; a request that expires
                    // while open turns into "Already decided"; a renewal whose session passes reads as a first request.
                    TimelineView(.periodic(from: .now, by: 1)) { context in live(a, now: context.date) }
                } else {
                    current(a, now: Date())
                }
            } else if state.notHeld {
                notHeld
            } else if let ended = expiredWay(at: Date()) {
                // A run or a proxy that expired and left the list says so on its own screen, with no buttons (AA8 "Refused or
                // expired"), not "Already decided".
                AgentWayScreen(state: state, request: ended.0, show: ended.1, actions: actions, now: Date(), expired: true)
            } else {
                gone
            }
        }
        // The result, "Already decided" or "No longer on this phone" replaces the request in place: a new screen for VoiceOver.
        .announcesStepChanges(of: step)
        .onChange(of: state.done, initial: true) { _, done in
            // The answer landed: the screen closes itself, and when it is gone already nothing else is closed in its place.
            guard done else { return }
            if let close = actions.onDone { _ = close() } else { actions.onBack() }
        }
        .onDisappear { actions.onForgetSecrets() }
        .onChange(of: scenePhase) { _, now in if now == .background { actions.onForgetSecrets() } }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in
            actions.onForgetSecrets()
        }
    }

    /// Decided on another device, or expired. A failed end of a renewal's access is said here too, never silent, with Try
    /// again while the session is live; a confirmation already open stays and still ends access (0.78.0 §6.8 step 3).
    private var gone: some View {
        FormScaffold(
            title: ApprovalsStrings.goneTitle, message: ApprovalsStrings.goneBody, primaryLabel: ApprovalsStrings.back,
            onPrimary: actions.closing, onBack: actions.onBack
        ) { LeftEndAccess(state: state, actions: actions).disabled(settling) }
        .endAccessConfirmation(state, actions)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("approval_gone")
    }

    /// Not on this phone since a lock or a restart, and never said to be decided or expired (chosen; not in the spec). A
    /// hold drops a session request too: a failed end stays said here (chosen; not in the spec).
    private var notHeld: some View {
        FormScaffold(
            title: ApprovalsStrings.notHeldTitle, message: ApprovalsStrings.notHeldBody, primaryLabel: ApprovalsStrings.back,
            onPrimary: actions.closing, onBack: actions.onBack
        ) { LeftEndAccess(state: state, actions: actions).disabled(settling) }
        .endAccessConfirmation(state, actions)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("approval_not_held")
    }

    /// Withdrawn by its challenger (VAULT-MESSAGING 0.80.0 §10.4; ANDROID-PLAN 0.1.101): the request stays where it was,
    /// with the notice and Close in place of the decision, in a neutral style (never an error, never "declined"), and the
    /// existing mute as a secondary action until the connection's asks are muted. Without the connection's names the
    /// notice says "A connection" and the mute is not offered, as in History (chosen; not in the spec).
    private func withdrawn(_ a: PendingApproval) -> some View {
        let who = AccountNames.isolateOrNull(state.connectionName) ?? ApprovalsStrings.aConnection
        return FormScaffold(
            title: ApprovalTexts.title(a, name: state.connectionName), primaryLabel: ApprovalsStrings.withdrawnClose,
            onPrimary: actions.closing, onBack: actions.onBack,
            titleAccessibilityLabel: Self.titleSpoken(a, state),
            header: { TitleServiceLabel(shown: Self.labelsTitle(a, state)) }
        ) {
            VStack(alignment: .leading, spacing: Spacing.m) {
                NoticeCard(.info, title: ApprovalsStrings.withdrawnNotice(who), announce: .polite)
                    .accessibilityIdentifier("approval_withdrawn")
                if state.offersMute(a) {
                    NoticeAction(label: ApprovalsStrings.withdrawnMute(who), identifier: "withdrawn_mute") { actions.onAskMute(true) }
                        .disabled(state.muting || settling)
                }
                if let text = state.muteError.map({ ApprovalTexts.failure($0, retryUntil: nil, limit: nil, now: Date()) }) {
                    Text(text).vettIDFont(.bodyMedium).announced(text, .assertive).accessibilityIdentifier("withdrawn_error")
                }
                Facts(approval: a, name: state.connectionName, service: state.connectionIsService)
            }
        }
        .confirmDialog(
            isPresented: Binding(get: { state.confirmMute }, set: { if !$0 { actions.onAskMute(false) } }),
            title: ApprovalsStrings.withdrawnMute(who),
            message: ApprovalsStrings.withdrawnMuteConfirmService(who),
            confirmLabel: ApprovalsStrings.withdrawnMuteConfirm,
            dismissLabel: ApprovalsStrings.withdrawnMuteCancel,
            onConfirm: actions.onMute
        )
        .onChange(of: state.mutedHere) { _, muted in if muted { Announcer.announce(ApprovalsStrings.withdrawnMuted, .polite) } }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("approval_detail")
    }

    private enum Step { case decision, result, notHeld, gone, withdrawn }

    /// A sign-in of a service with a match code has no "From" line (its title names the service, IOS-PLAN §4.14): the label
    /// "Service" goes over the title instead (chosen; not in the spec).
    static func labelsTitle(_ a: PendingApproval, _ state: ApprovalDetailState) -> Bool {
        guard state.connectionIsService, case .authentication(let x) = a else { return false }
        return x.matchCode != nil
    }

    /// With the label over the title, VoiceOver reads them as one: the title, then "Service" (the label itself is hidden).
    static func titleSpoken(_ a: PendingApproval, _ state: ApprovalDetailState) -> String? {
        labelsTitle(a, state) ? "\(ApprovalTexts.title(a, name: state.connectionName)), \(ServiceTexts.label)" : nil
    }

    /// Which of the screen's steps shows, apart from an expiry while open (``live(_:now:)``).
    private var step: Step {
        if state.approval == nil || state.gone { return state.notHeld ? .notHeld : .gone }
        if state.withdrawn { return .withdrawn }
        return state.criticalResult == nil && state.outcome == nil ? .decision : .result
    }

    @ViewBuilder private func live(_ a: PendingApproval, now: Date) -> some View {
        // Expired while open: "Already decided" in its place, a new screen for VoiceOver.
        if state.expired(at: now) {
            // A run or a proxy that expired while open says so on its own screen, with no buttons (AA8 "Refused or expired").
            if case .device(let d) = a, let way = wayShow {
                AgentWayScreen(state: state, request: d, show: way, actions: actions, now: now, expired: true)
            } else {
                gone.onAppear { Announcer.screenChanged() }
            }
        } else {
            current(a, now: now)
        }
    }

    private func result(_ status: String) -> some View {
        let r = ApprovalTexts.criticalResult(status, name: state.connectionName)
        return FormScaffold(
            title: r.title, message: r.body, primaryLabel: ApprovalsStrings.back, onPrimary: actions.onFinish, onBack: actions.onFinish
        ) { EmptyView() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("critical_result")
    }

    /// A run or a proxy held for approval, which has its own screen (AA8).
    private var wayShow: HeldShow? {
        switch state.heldShow {
        case .run?, .proxy?: state.heldShow
        default: nil
        }
    }

    /// The run or proxy that ended by its `exp`: gone from the list, not decided here, `exp` passed.
    func expiredWay(at now: Date) -> (DeviceRequest, HeldShow)? {
        guard state.gone, state.outcome == nil, state.endedByExpiry(at: now), case .device(let d)? = state.approval, let way = wayShow
        else { return nil }
        return (d, way)
    }

    @ViewBuilder private func current(_ a: PendingApproval, now: Date) -> some View {
        if case .device(let d) = a, let way = wayShow {
            AgentWayScreen(state: state, request: d, show: way, actions: actions, now: now)
        } else {
            decision(a, now: now)
        }
    }

    /// How a decision on an agent's held request ended, said before the screen closes (AA5).
    private func held(_ a: PendingApproval, _ outcome: DeviceOutcome) -> some View {
        FormScaffold(
            title: ApprovalTexts.outcome(outcome, who: ApprovalTexts.deviceSentenceInline(a)), primaryLabel: ApprovalsStrings.ok,
            onPrimary: actions.onFinish, onBack: actions.onFinish
        ) {
            // AA8 "Approving and the pin": said only once the item's settings, read after the approval, show it.
            if case .approved(_, _, true, let item?) = outcome {
                Text(ApprovalsStrings.runPinRecorded(AccountNames.isolate(item)))
                    .vettIDFont(.bodyMedium)
                    .accessibilityIdentifier("device_pin_recorded")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("device_outcome")
    }

    /// The approve button is not offered where the app cannot approve (an agent's request it cannot show in full, or while the
    /// item list is read), as on Android: only Deny stays.
    private func approveLabel(_ a: PendingApproval, now: Date) -> String? {
        if state.onlyDeny { return nil }
        if case .device = a, !state.canApprove(at: now) { return nil }
        return ApprovalTexts.approveLabel(a)
    }

    private func decision(_ a: PendingApproval, now: Date) -> some View {
        FormScaffold(
            title: ApprovalTexts.title(a, name: state.connectionName, held: state.heldShow),
            message: ApprovalTexts.body(a, name: state.connectionName, held: state.heldShow),
            primaryLabel: approveLabel(a, now: now),
            primaryEnabled: state.canApprove(at: now) && !settling,
            busy: state.busy,
            secondaryLabel: ApprovalTexts.denyLabel(a),
            secondaryEnabled: !settling,
            onPrimary: actions.onApprove,
            onSecondary: actions.onDeny,
            onBack: actions.onBack,
            titleAccessibilityLabel: Self.titleSpoken(a, state),
            header: { TitleServiceLabel(shown: Self.labelsTitle(a, state)) }
        ) {
            DecisionContent(approval: a, state: state, actions: actions, now: now)
        }
        .confirmDialog(
            isPresented: Binding(get: { state.confirmBlock }, set: { if !$0 { actions.onAskBlock(false) } }),
            title: ApprovalsStrings.blockTitle,
            message: ApprovalsStrings.blockBody,
            confirmLabel: ApprovalsStrings.block,
            destructive: true,
            onConfirm: actions.onBlock
        )
        .endAccessConfirmation(state, actions)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("approval_detail")
    }
}

/// The label "Service" over a decision's title, leading like the title.
struct TitleServiceLabel: View {
    let shown: Bool

    var body: some View {
        // Read with the title (``ApprovalDetailScreen/titleSpoken(_:_:)``), not on its own.
        if shown {
            ServiceLabel().frame(maxWidth: .infinity, alignment: .leading).padding(.top, Spacing.s).accessibilityHidden(true)
        }
    }
}

/// The decision's content: the facts of the request, the password, "Block this request", the failure.
struct DecisionContent: View {
    @Environment(\.approvalsSettling) private var settling
    @Environment(\.vettIDColors) private var colors
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.vettIDTimeScale) private var timeScale
    let approval: PendingApproval
    let state: ApprovalDetailState
    let actions: DecisionActions
    let now: Date

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Everything but the password field waits while the screen settles: typing is not a decision (its submit is, and goes
            // through the guarded Approve). A session request's length rows are decisions too.
            Group {
                switch approval {
                case .share(let d):
                    ShareFacts(decision: d, excluded: state.shareExcluded, name: state.connectionName, onToggle: actions.onToggleShareItem)
                case .grant(let g): GrantFacts(request: g, state: state, actions: actions)
                case .device(let d) where DeviceAsks.isSession(d):
                    SessionFacts(request: d, state: state, actions: actions, now: now)
                default:
                    Facts(
                        approval: approval, name: state.connectionName, service: state.connectionIsService,
                        held: state.heldShow, now: now
                    )
                }
            }
            .disabled(settling)
            // An approval's document (§10.4), before the password and Approve; Approve waits for its end on screen.
            if case .authentication(let x) = approval, x.hasDocument, let step = state.document {
                ApprovalDocumentView(
                    step: step, generation: state.documentGeneration, voiceOver: voiceOver, name: state.connectionName,
                    seen: state.documentToApprove != nil,
                    onRetry: actions.onRetryDocument, onSeenWhole: actions.onDocumentShownWhole
                )
                .equatable()
                .disabled(settling)
            }
            if state.offersItemsRetry {
                NoticeAction(label: ApprovalsStrings.retry, identifier: "items_retry") { actions.onRetryItems() }
                    .disabled(settling)
                    .padding(.top, Spacing.m)
            }
            if state.needs == .password, !state.onlyDeny {
                SecretField(
                    ApprovalsStrings.password, text: Binding(get: { state.password }, set: { actions.onPassword($0) }),
                    supporting: ApprovalsStrings.passwordHint, onSubmit: actions.onApprove
                )
                .padding(.top, Spacing.l)
                .accessibilityIdentifier("approval_password")
            }
            if case .connection(.incoming) = approval {
                NoticeAction(label: ApprovalsStrings.block, identifier: "block_request", destructive: true) { actions.onAskBlock(true) }
                    .disabled(state.busy || settling)
                    .padding(.top, Spacing.m)
            }
            RenewalNotices(state: state, actions: actions, now: now).disabled(settling)
            if let error = state.error {
                let text = ApprovalTexts.failure(error, retryUntil: state.retryUntil, limit: state.limit, now: now, timeScale: timeScale)
                Text(text)
                    .vettIDFont(.bodyMedium)
                    .foregroundStyle(colors.error)
                    .padding(.top, Spacing.m)
                    // Once: a password backoff counts down in it.
                    .announcedOnce(text, .assertive)
                    .accessibilityIdentifier("failure")
            }
        }
        .disabled(state.busy)
    }
}

extension EnvironmentValues {
    /// The decision screen's decisions wait (``DecisionSettle``): shown disabled by the parts that are not its scaffold's.
    @Entry var approvalsSettling = false
}

/// Kept out of screenshots and screen recordings (IOS-PLAN §6.4 protection 3) unless the member allowed screenshots
/// (Settings → App): a connection request's safety code and a critical use's data to sign, as the connect screens keep
/// their codes (chosen; not in the spec).
struct CaptureProtected<Content: View>: View {
    @Environment(ScreenshotAllowance.self) private var allowance: ScreenshotAllowance?
    @ViewBuilder let content: () -> Content

    var body: some View {
        SecureContainer(isSecure: !(allowance?.allowed ?? false)) { content() }
    }
}
#endif
