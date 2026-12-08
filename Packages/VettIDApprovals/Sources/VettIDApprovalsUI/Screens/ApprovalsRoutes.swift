#if os(iOS)
import SwiftUI
import VettIDApprovals
import VettIDData
import VettIDUI

/// Where the Approvals screens go: one approval's decision screen (by its ``PendingApproval/key``), and back. Mirrors the
/// navigation of vettid-android `approvalsDestination`.
public struct ApprovalsHost {
    public var onOpen: @MainActor (String) -> Void = { _ in }
    public var onBack: @MainActor () -> Void = {}
    /// A screen whose request is answered closes itself (its own route), never the screen on top; tells whether it removed the
    /// route. Nil: ``onBack``.
    public var onClose: (@MainActor () -> Bool)?
    /// How many times the request on top of this screen closed and revealed it; the screen settles when it grows. Read in the
    /// screen's body, so it must read observable state.
    public var revealed: @MainActor () -> Int = { 0 }
    /// ``revealed`` as it was when this screen was pushed: a screen built only after the count grew settles against it, and one
    /// opened afresh later starts live.
    public var revealedBase: @MainActor () -> Int = { 0 }

    public init() {}
}

/// The Approvals list with its view model. Mirrors vettid-android `approvalsDestination`'s `ApprovalsRoute`.
public struct ApprovalsRoute: View {
    private let approvals: any ApprovalsRepository
    private let connections: any ConnectionsRepository
    private let ownerChecks: (any OwnerCheckRepository)?
    private let items: (any ItemsRepository)?
    private let chrome: ShellChrome
    private let host: ApprovalsHost
    @State private var model: ApprovalsViewModel?

    /// [ownerChecks]: a list refused because the daily check was due reads again once a check passes. [items]: the Vault list,
    /// which names what an agent's request is about.
    public init(
        approvals: any ApprovalsRepository, connections: any ConnectionsRepository, ownerChecks: (any OwnerCheckRepository)? = nil,
        items: (any ItemsRepository)? = nil, chrome: ShellChrome, host: ApprovalsHost
    ) {
        self.approvals = approvals
        self.connections = connections
        self.ownerChecks = ownerChecks
        self.items = items
        self.chrome = chrome
        self.host = host
    }

    public var body: some View {
        ApprovalsScreen(state: model?.state ?? ApprovalsState(), chrome: chrome, actions: actions)
            .onAppear {
                guard model == nil else { return }
                model = ApprovalsViewModel(approvals: approvals, connections: connections, ownerChecks: ownerChecks, items: items)
            }
    }

    private var actions: ApprovalsActions {
        var a = ApprovalsActions()
        a.onOpen = host.onOpen
        guard let m = model else { return a }
        a.onRetry = { m.refresh() }
        a.onDismissPeerDecline = { m.dismissPeerDecline($0) }
        a.onResume = { m.resumeAsks($0) }
        a.onAskRemove = { m.askRemove($0) }
        a.onRemove = { m.remove() }
        a.onDismissActionError = { m.dismissActionError() }
        return a
    }
}

/// One approval's decision screen with its view model. Mirrors vettid-android `approvalsDestination`'s
/// `ApprovalDetailRoute`.
public struct ApprovalDetailRoute: View {
    private let key: String
    private let approvals: any ApprovalsRepository
    private let connections: (any ConnectionsRepository)?
    private let items: (any ItemsRepository)?
    private let host: ApprovalsHost
    @State private var model: ApprovalDetailViewModel?
    @State private var settle: DecisionSettle
    @State private var shown = false
    /// The reveals this screen has dealt with; nil until it first appears (then ``ApprovalsHost/revealedBase``).
    @State private var seenReveals: Int?
    /// The screen has just appeared (pushed, or uncovered by a pop) and not yet been in front: that second adds the slide.
    @State private var pushed = false
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.vettIDDecisionSettleSleep) private var settleSleep
    @Environment(\.vettIDCovered) private var covered
    @Environment(\.vettIDLocked) private var locked
    @Environment(\.vettIDCallScreenShown) private var callShown
    @Environment(\.vettIDOverlaid) private var overlaid
    @Environment(\.vettIDMoveHold) private var moveHold
    @Environment(\.vettIDOwnerCheckAsked) private var checkAsked

    /// [items]: the Vault list, whose items a category entry can be answered with. [swapped]: opened from a notification or the
    /// feed over another request's screen. [afterCover]: opened by a tap that waited for a cover (the app lock, the daily check,
    /// the vault unlock, a cold start, the release gate), or kept across the release gate. Either way its decisions wait a
    /// second once it is in front; so do those of a screen a cover (the app lock, the daily check, the asked check, the
    /// credential-required cover, the in-app call window) came up over, and of one revealed by the request on top of it closing
    /// (``ApprovalsHost/revealed``), and the move's hold ("Finish the move" running, or its sheet up) over it
    /// (``EnvironmentValues/vettIDMoveHold``) (``DecisionSettle``). [settle]: the tests' own, with virtual
    /// time; [model]: theirs, to look at.
    public init(
        _ key: String, swapped: Bool = false, afterCover: Bool = false, approvals: any ApprovalsRepository,
        connections: (any ConnectionsRepository)? = nil, items: (any ItemsRepository)? = nil, host: ApprovalsHost,
        settle: DecisionSettle? = nil, model: ApprovalDetailViewModel? = nil
    ) {
        _model = State(initialValue: model)
        _settle = State(initialValue: settle ?? DecisionSettle(swapped: swapped || afterCover))
        self.key = key
        self.approvals = approvals
        self.connections = connections
        self.items = items
        self.host = host
    }

    public var body: some View {
        ApprovalDetailScreen(state: model?.state ?? ApprovalDetailState(key: key), actions: actions, settling: settle.settling)
            .onAppear {
                pushed = true
                shown = true
                // A screen built at the reveal (the stack did not keep it) missed the change: the count it started from is older.
                revealedNow(host.revealed(), since: seenReveals ?? host.revealedBase())
                guard model == nil else { return }
                model = ApprovalDetailViewModel(key: key, approvals: approvals, connections: connections, vault: items)
            }
            .onDisappear {
                shown = false
                // Another screen is over this one, or it is gone: no question stays open under or over it.
                model?.closeQuestions()
            }
            // A cover came up over this screen, swapped in or not: the app lock, the daily check (past its deadline or asked), or
            // the credential-required cover, a call's window, or the move's hold coming up over it (chosen; not in the spec). It settles at once, so that its first frame after the cover
            // is not live, and counts its second once it is in front again. A question open on it closes: its confirm would do
            // nothing while the screen settles. Only a plain background keeps a question.
            .onChange(of: locked || covered || checkAsked || callShown || moveHold, initial: true) { _, up in
                guard up else { return }
                settle.arm()
                model?.closeQuestions()
            }
            // The request on top of this screen answered and closed, revealing it (``ShellModel/close(_:)``): it settles as after a
            // cover (chosen; not in the spec).
            .onChange(of: host.revealed()) { old, now in revealedNow(now, since: seenReveals ?? old) }
            // In front: the scene active, the view shown, and under neither a cover (a daily check, the app lock's) nor a call screen.
            // The move's hold falling is read with it: its sheet may still be sliding away then, so that second adds the slide
            // (chosen; not in the spec).
            .onChange(
                of: FrontState(
                    front: Self.inFront(
                        active: scenePhase == .active, shown: shown, covered: covered || overlaid, locked: locked || moveHold,
                        callShown: callShown
                    ),
                    moveHold: moveHold
                ),
                initial: true
            ) { old, now in
                let front = now.front
                settle.front(front, pushed: front && (pushed || (old.moveHold && !now.moveHold)), sleep: settleSleep)
                if front { pushed = false }
                // No question stays open, drawn live, over decisions that wait again. A screen not swapped in keeps its question
                // through a plain background; a cover closes it (below) and one no longer shown has closed it already (`onDisappear`).
                if !front, settle.swapped || !shown { model?.closeQuestions() }
            }
    }

    /// Whether the screen is in front, and whether the move holds the app: what the second is counted from.
    private struct FrontState: Equatable {
        let front: Bool
        let moveHold: Bool
    }

    /// The count of reveals is [now]: more than [since] settles the screen as after a cover, once.
    private func revealedNow(_ now: Int, since: Int) {
        seenReveals = now
        guard now > since else { return }
        settle.armRevealed(sleep: settleSleep)
        model?.closeQuestions()
    }

    /// Whether the screen is in front, where the second counts.
    static func inFront(active: Bool, shown: Bool, covered: Bool, locked: Bool, callShown: Bool) -> Bool {
        active && shown && !covered && !locked && !callShown
    }

    var actions: DecisionActions {
        guard let m = model else {
            var a = DecisionActions()
            a.onBack = host.onBack
            a.onDone = host.onClose
            return a
        }
        return Self.actions(m, host: host, settle: settle)
    }

    /// The decision's actions for one render of [m]'s screen: what is approved or denied is what this render shows. While
    /// [settle] is settling every decision is refused (``guarded(_:by:)``).
    static func actions(_ m: ApprovalDetailViewModel, host: ApprovalsHost, settle: DecisionSettle? = nil) -> DecisionActions {
        var a = DecisionActions()
        a.onBack = host.onBack
        a.onDone = host.onClose
        a.onPassword = { m.setPassword($0) }
        // The share items this render shows: a tap decides these, not a question a later batch changed (§10.12).
        var shown: [String]?
        if case .share(let d)? = m.state.approval { shown = d.items.map(\.itemID) }
        // A request an agent holds as this render shows it: a tap approves that, not one that changed since.
        let held = m.shownHeld()
        let session = m.shownSession()
        a.onApprove = { m.approve(shown: shown, held: held, session: session) }
        a.onChooseSeconds = { m.chooseSeconds($0) }
        a.onDeny = { m.deny(shown: shown) }
        a.onAskBlock = { m.askBlock($0) }
        a.onBlock = { m.block() }
        a.onAskMute = { m.askMute($0) }
        a.onMute = { m.mute() }
        a.onToggleShareItem = { m.toggleShareItem($0) }
        a.onToggleGrant = { m.toggleGrantEntry($0) }
        a.onAnswerGrant = { m.answerGrantEntry($0, itemID: $1) }
        a.onGrantUses = { m.setGrantUses($0) }
        a.onGrantExpiresIn = { m.setGrantExpiresIn($0) }
        a.onFinish = { m.finish() }
        a.onAskEndAccess = { m.askEndAccess() }
        a.onEndAccess = { m.endAccess() }
        a.onDismissEndAccess = { m.dismissEndAccess() }
        a.onDismissEndFailure = { m.dismissEndFailure() }
        a.onForgetSecrets = { m.forgetSecrets() }
        a.onRetryDocument = { m.retryDocument() }
        a.onRetryItems = { m.retryItems() }
        a.onRetryCwd = { m.retryCwdRule() }
        a.onDocumentShownWhole = { m.documentShownWhole($0, generation: $1) }
        return guarded(a, by: settle)
    }

    /// [a] with every decision refused while [settle] is settling, whatever asked (a tap, VoiceOver, a keyboard). Back, a
    /// result's Finish, the typing of the password, the closing of a question and the screen's own upkeep are not decisions.
    static func guarded(_ a: DecisionActions, by settle: DecisionSettle?) -> DecisionActions {
        // swiftlint:disable:previous cyclomatic_complexity
        var g = a
        let live: @MainActor () -> Bool = { settle?.settling != true }
        g.onApprove = { if live() { a.onApprove() } }
        g.onDeny = { if live() { a.onDeny() } }
        g.onAskBlock = { if !$0 || live() { a.onAskBlock($0) } }
        g.onBlock = { if live() { a.onBlock() } }
        g.onAskMute = { if !$0 || live() { a.onAskMute($0) } }
        g.onMute = { if live() { a.onMute() } }
        g.onToggleShareItem = { if live() { a.onToggleShareItem($0) } }
        g.onToggleGrant = { if live() { a.onToggleGrant($0) } }
        g.onAnswerGrant = { if live() { a.onAnswerGrant($0, $1) } }
        g.onGrantUses = { if live() { a.onGrantUses($0) } }
        g.onGrantExpiresIn = { if live() { a.onGrantExpiresIn($0) } }
        g.onAskEndAccess = { if live() { a.onAskEndAccess() } }
        g.onEndAccess = { if live() { a.onEndAccess() } }
        g.onRetryDocument = { if live() { a.onRetryDocument() } }
        g.onRetryItems = { if live() { a.onRetryItems() } }
        g.onRetryCwd = { if live() { a.onRetryCwd() } }
        g.onChooseSeconds = { if live() { a.onChooseSeconds($0) } }
        return g
    }
}
public extension EnvironmentValues {
    /// How a request screen's ``DecisionSettle`` waits its second; nil: the clock. The tests' virtual time.
    @Entry var vettIDDecisionSettleSleep: (@Sendable (Duration) async throws -> Void)?
}
#endif
