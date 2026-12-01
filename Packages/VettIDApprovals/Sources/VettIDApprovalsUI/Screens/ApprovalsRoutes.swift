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

    /// [items]: the Vault list, whose items a category entry can be answered with.
    public init(
        _ key: String, approvals: any ApprovalsRepository, connections: (any ConnectionsRepository)? = nil,
        items: (any ItemsRepository)? = nil, host: ApprovalsHost
    ) {
        self.key = key
        self.approvals = approvals
        self.connections = connections
        self.items = items
        self.host = host
    }

    public var body: some View {
        ApprovalDetailScreen(state: model?.state ?? ApprovalDetailState(key: key), actions: actions)
            .onAppear {
                guard model == nil else { return }
                model = ApprovalDetailViewModel(key: key, approvals: approvals, connections: connections, vault: items)
            }
    }

    private var actions: DecisionActions {
        guard let m = model else {
            var a = DecisionActions()
            a.onBack = host.onBack
            return a
        }
        return Self.actions(m, host: host)
    }

    /// The decision's actions for one render of [m]'s screen: what is approved or denied is what this render shows.
    static func actions(_ m: ApprovalDetailViewModel, host: ApprovalsHost) -> DecisionActions {
        var a = DecisionActions()
        a.onBack = host.onBack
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
        return a
    }
}
#endif
