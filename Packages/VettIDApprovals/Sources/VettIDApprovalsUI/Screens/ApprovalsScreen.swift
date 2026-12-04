#if os(iOS)
import SwiftUI
import VettIDApprovals
import VettIDData
import VettIDUI

/// What the Approvals screen can ask for. Mirrors vettid-android `ApprovalsScreen`'s callbacks and `PausedActions`.
public struct ApprovalsActions {
    public var onOpen: @MainActor (String) -> Void = { _ in }
    public var onRetry: @MainActor () -> Void = {}
    public var onDismissPeerDecline: @MainActor (String) -> Void = { _ in }
    public var onResume: @MainActor (String) -> Void = { _ in }
    public var onAskRemove: @MainActor (ConnectionInfo?) -> Void = { _ in }
    public var onRemove: @MainActor () -> Void = {}
    public var onDismissActionError: @MainActor () -> Void = {}

    public init() {}
}

/// Approvals (ANDROID-PLAN §4 Approvals): one typed row per request, the connection requests of either side included; a
/// connection's asks within 10 minutes are one row ("Dr Lee asks for 3 things", 0.23.0 §10.4.1) that lists them; a
/// connection whose asks are paused after several declines is a notice with "Resume requests" and "Remove connection".
/// Mirrors vettid-android `ApprovalsScreen`.
public struct ApprovalsScreen: View {
    @Environment(\.vettIDColors) private var colors
    @Environment(\.vettIDTimeScale) private var timeScale
    @Environment(\.vettIDCovered) private var covered
    let state: ApprovalsState
    let chrome: ShellChrome
    let actions: ApprovalsActions
    @State private var expanded: Set<String> = []
    /// The rows' keys in the order shown (see ``rows``).
    @State private var order: [String] = []
    /// Test hook: each draw of the list, with the clock's instant, the keys in the order drawn and whether it was covered.
    var onDraw: (@MainActor (Date, [String], Bool) -> Void)?

    public init(state: ApprovalsState, chrome: ShellChrome, actions: ApprovalsActions) {
        self.state = state
        self.chrome = chrome
        self.actions = actions
    }

    public var body: some View {
        TopLevelScaffold(title: ApprovalsStrings.title, chrome: chrome) { content }
            .confirmDialog(
                isPresented: Binding(get: { state.confirmRemove != nil }, set: { if !$0 { actions.onAskRemove(nil) } }),
                title: state.confirmRemove.map(ApprovalTexts.removeTitle) ?? "",
                message: ApprovalsStrings.removeBody,
                confirmLabel: ApprovalsStrings.pausedRemove,
                destructive: true,
                onConfirm: actions.onRemove
            )
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("approvals_screen")
    }

    /// What the screen shows: a list that could not be read is never "Nothing to approve".
    static func phase(_ state: ApprovalsState) -> ListPhase {
        ListPhase.of(loading: state.loading, empty: state.nothing, failed: state.error != nil)
    }

    @ViewBuilder private var content: some View {
        switch Self.phase(state) {
        case .loading:
            ProgressView().tint(colors.primary.color).frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityIdentifier("approvals_loading")
        case .failed:
            ScrollView {
                VStack(spacing: 0) {
                    actionErrorNotice
                    openAsksNotice
                    readErrorNotice.padding(Spacing.xl)
                }
            }
        case .empty:
            VStack(spacing: 0) {
                actionErrorNotice
                openAsksNotice
                EmptyState(icon: .approvals, title: ApprovalsStrings.emptyTitle, message: ApprovalsStrings.emptyBody)
                    .accessibilityIdentifier("approvals_empty")
            }
        case .rows:
            list
        }
    }

    /// Whether the lists' failure is said: not when it is the vault on hold that the open asks' notice already says
    /// (VAULT-MESSAGING §3.6.3).
    static func showsReadError(_ state: ApprovalsState) -> Bool {
        guard let error = state.error else { return false }
        return !(error == .ownerCheckRequired && state.openAsksError == .ownerCheckRequired)
    }

    /// Whether the lists' failure offers "Try again": not for a vault on hold, read again by itself once the daily check
    /// passes.
    static func offersRetry(_ error: FailureKind) -> Bool { error != .ownerCheckRequired }

    /// The lists' failure's title: a vault on hold is said to be on hold (the open asks' title, also when that list is not
    /// supported and says nothing itself), not failed.
    static func readErrorTitle(_ error: FailureKind) -> String {
        error == .ownerCheckRequired ? ApprovalsStrings.openAsksHeldTitle : ApprovalsStrings.errorTitle
    }

    /// The lists could not be read: why, with "Try again"; in place of the list, or above the rows still shown.
    @ViewBuilder private var readErrorNotice: some View {
        if let error = state.error, Self.showsReadError(state) {
            let retry = Self.offersRetry(error)
            NoticeCard(
                retry ? .warning : .info, title: Self.readErrorTitle(error), message: error.message(timeScale: timeScale),
                announce: .polite
            ) {
                if retry { NoticeAction(label: ApprovalsStrings.retry, identifier: "approvals_retry", action: actions.onRetry) }
            }
            .accessibilityIdentifier("approvals_error")
        }
    }

    /// "Resume requests" or "Remove connection" failed: why, with "OK".
    @ViewBuilder private var actionErrorNotice: some View {
        if let error = state.actionError {
            NoticeCard(.warning, title: error.message(timeScale: timeScale), announce: .assertive) {
                NoticeAction(label: ApprovalsStrings.ok, identifier: "approvals_action_error_ok", action: actions.onDismissActionError)
            }
            .accessibilityIdentifier("approvals_action_error")
            .padding(.horizontal, Spacing.gutter).padding(.vertical, Spacing.s)
        }
    }

    /// The open asks (`pending.list`, VAULT-MESSAGING 0.70.0 §10.4.2) could not be read: a vault on hold is said to be on
    /// hold, not failed, and offers no Retry (the list is read again by itself when the daily check passes). Mirrors
    /// vettid-android's `OpenAsksNotice`.
    @ViewBuilder private var openAsksNotice: some View {
        if let error = state.openAsksError {
            let held = error == .ownerCheckRequired
            NoticeCard(
                held ? .info : .warning, title: held ? ApprovalsStrings.openAsksHeldTitle : ApprovalsStrings.openAsksErrorTitle,
                message: error.message(timeScale: timeScale), announce: .polite
            ) {
                if !held { NoticeAction(label: ApprovalsStrings.retry, identifier: "open_asks_retry", action: actions.onRetry) }
            }
            .accessibilityIdentifier("open_asks_notice")
            .padding(.horizontal, Spacing.gutter).padding(.vertical, Spacing.s)
        }
    }

    private var list: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if Self.phase(state).failedAbove(failed: state.error != nil) {
                    readErrorNotice.padding(.horizontal, Spacing.gutter).padding(.vertical, Spacing.s)
                }
                actionErrorNotice
                openAsksNotice
                // The other member declined a request (0.10.5): it has left the list; told once.
                ForEach(state.peerDeclines, id: \.requestID) { d in
                    NoticeCard(.info, title: ApprovalTexts.peerDeclined(d), message: ApprovalsStrings.peerDeclinedBody) {
                        NoticeAction(label: ApprovalsStrings.ok, identifier: "peer_declined_ok") {
                            actions.onDismissPeerDecline(d.requestID)
                        }
                    }
                    .accessibilityIdentifier("peer_declined_\(d.requestID)")
                    .padding(.horizontal, Spacing.gutter).padding(.vertical, Spacing.s)
                }
                // 0.23.0 §10.4.1: paused after several declines, with the actions that end it.
                ForEach(state.paused) { c in PausedNotice(connection: c, busy: state.busy, actions: actions) }
                rows
            }
            .padding(.bottom, Spacing.xxl)
        }
        .accessibilityIdentifier("approvals")
        .onAppear(perform: resort)
        .onChange(of: ApprovalOrder.identity(state.entries)) { resort() }
    }

    /// The rows, time-critical first by soonest deadline (ANDROID-PLAN §4 "The approvals indicator" 5). (chosen; not in the
    /// spec) The order is computed only when the list's content changes (an arrival or a removal) and when the screen appears
    /// (see ``resort()``), held in [order]; as time passes the countdowns tick but no row moves, and an entry that expires
    /// keeps its place, without its line. One ``TimelineView`` on ``ApprovalsListClock``, none while covered by
    /// ``vettIDCovered`` (the list is then drawn without a clock, and a clock is begun when it is uncovered).
    @ViewBuilder private var rows: some View {
        let entries = state.entries
        let times = ApprovalsListTimes(state.approvals, covered: covered)
        if covered {
            list(entries, now: Date())
        } else {
            TimelineView(ApprovalsListClock(times: times)) { context in list(entries, now: context.date) }
                // SwiftUI keeps a TimelineView's schedule as first given: a new schedule needs a new view. The key holds
                // only the schedule's inputs (the deadlines), never the time, so nothing is reset by a tick.
                .id(times.key)
        }
    }

    private func list(_ entries: [ApprovalEntry], now: Date) -> some View {
        let arranged = ApprovalOrder.arranged(entries, order: order, now: Date())
        onDraw?(now, arranged.map(\.key), covered)
        return ForEach(arranged, id: \.key) { e in row(e, now: now) }
    }

    private func resort() { order = ApprovalOrder.ordered(state.entries, now: Date()).map(\.key) }

    @ViewBuilder private func row(_ e: ApprovalEntry, now: Date) -> some View {
        switch e {
        case .one(let a):
            ApprovalRow(
                approval: a, name: state.connectionName(a.connectionID), service: state.isService(a), held: state.heldShow(a),
                now: now, onOpen: actions.onOpen
            )
        case .batch(let connectionID, let asks):
            BatchRow(
                key: e.key, asks: asks, receivedAt: e.receivedAt, name: state.connectionName(connectionID),
                service: state.isService(connectionID), open: expanded.contains(e.key), now: now, onOpen: actions.onOpen
            ) {
                if expanded.contains(e.key) { expanded.remove(e.key) } else { expanded.insert(e.key) }
            }
        }
    }
}

/// One request's row: its kind, who asks and what, when; bold while it waits for this member's decision. A service's
/// request carries the label "Service" (IOS-PLAN §4.13).
struct ApprovalRow: View {
    let approval: PendingApproval
    let name: String?
    var service = false
    /// What an agent's held request shows (its title and line), from the member's item list.
    var held: HeldShow?
    /// The screen's clock, for the countdown of a time-critical row (nil: none shown).
    var now: Date?
    let onOpen: @MainActor (String) -> Void

    var body: some View {
        if held != nil {
            // "Waiting for 8 more minutes" is read again every 20 seconds while shown (as Android's `rememberNow`).
            TimelineView(.periodic(from: .now, by: 20)) { context in row(now: context.date) }
        } else {
            row(now: now ?? Date())
        }
    }

    private func row(now: Date) -> some View {
        let who = ApprovalTexts.who(approval, name: name)
        return VettIDListRow(
            title: ApprovalTexts.title(approval, name: name, held: held),
            supporting: supporting(now: now),
            meta: ApprovalTimes.short(approval.receivedAt),
            tileName: AccountNames.cleaned(who) ?? "?",
            emphasized: approval.needsDecision,
            service: service,
            onTap: { onOpen(approval.key) }
        ) {
            VStack(alignment: .leading, spacing: 0) {
                serviceLine
                // The screen's clock (one second), not a held row's own 20-second one.
                if let clock = self.now { ExpiresLine(countdown: ApprovalOrder.countdown(.one(approval), now: clock), now: clock) }
            }
        }
        .accessibilityIdentifier("approval_\(approval.key)")
    }

    /// (ANDROID-PLAN 0.1.145) A desktop's block or removal of a service: the label beside the service's name, not the desktop's.
    @ViewBuilder var serviceLine: some View {
        if case .desktopConnection(_, let target, _)? = held, target.service { DesktopServiceLine(target: target) }
    }

    /// An agent's held request says who asks and how long it waits; any other row, who and what.
    private func supporting(now: Date) -> String {
        if case .device(let d) = approval, held != nil { return ApprovalTexts.heldSupporting(d, now: now) }
        if case .device(let d) = approval, DeviceAsks.isSession(d) { return ApprovalTexts.sessionSupporting(d, now: now) }
        return ApprovalTexts.supporting(approval, name: name)
    }
}

/// One entry for a batch of a connection's asks (§10.4.1): "Dr Lee asks for 3 things", listing them when opened.
struct BatchRow: View {
    @Environment(\.vettIDColors) private var colors
    let key: String
    let asks: [PendingApproval]
    let receivedAt: Date
    let name: String?
    var service = false
    let open: Bool
    /// The screen's clock, for the batch's countdown (nil: none shown).
    var now: Date?
    let onOpen: @MainActor (String) -> Void
    let onToggle: @MainActor () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VettIDListRow(
                title: ApprovalTexts.batchTitle(asks: asks.count, name: name),
                supporting: Self.kinds(asks, name: name),
                meta: ApprovalTimes.short(receivedAt),
                tileName: AccountNames.cleaned(name) ?? ApprovalsStrings.aConnection,
                emphasized: true,
                service: service,
                onTap: onToggle
            ) {
                if let now { ExpiresLine(countdown: ApprovalOrder.countdown(.batch(connectionID: "", asks: asks), now: now), now: now) }
            }
            NoticeAction(
                label: open ? ApprovalsStrings.batchHide : ApprovalsStrings.batchShow, identifier: "approval_batch_toggle_\(key)",
                action: onToggle
            )
            .padding(.leading, Spacing.gutter)
            if open {
                ForEach(asks, id: \.key) { a in
                    ApprovalRow(approval: a, name: name, service: service, now: now, onOpen: onOpen).padding(.leading, Spacing.xl)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("approval_\(key)")
    }

    /// The asks' kinds, each once, in order.
    static func kinds(_ asks: [PendingApproval], name: String? = nil) -> String {
        var seen = Set<String>()
        return asks.map { ApprovalTexts.title($0, name: name) }.filter { seen.insert($0).inserted }.joined(separator: " · ")
    }
}

/// "<First>'s requests are paused" (§10.4.1): resume them, or remove the connection (confirmed).
struct PausedNotice: View {
    @Environment(\.vettIDColors) private var colors
    let connection: ConnectionInfo
    let busy: Bool
    let actions: ApprovalsActions

    var body: some View {
        NoticeCard(.warning, title: ApprovalTexts.pausedTitle(connection), message: ApprovalsStrings.pausedBody) {
            NoticeAction(label: ApprovalsStrings.pausedResume, identifier: "paused_resume_\(connection.id)") {
                actions.onResume(connection.id)
            }
            .disabled(busy)
            NoticeAction(label: ApprovalsStrings.pausedRemove, identifier: "paused_remove_\(connection.id)", destructive: true) {
                actions.onAskRemove(connection)
            }
            .disabled(busy)
        }
        .accessibilityIdentifier("paused_\(connection.id)")
        .padding(.horizontal, Spacing.gutter).padding(.vertical, Spacing.s)
    }
}

/// A notice's text action ("OK", "Try again", "Resume requests").
struct NoticeAction: View {
    @Environment(\.vettIDColors) private var colors
    let label: String
    var identifier = ""
    var destructive = false
    let action: @MainActor () -> Void

    var body: some View {
        Button(action: action) {
            Text(label).vettIDFont(.labelLarge, weight: .semibold).foregroundStyle(destructive ? colors.error : colors.primary)
                .textButtonTarget()
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(identifier)
    }
}

/// Dates and times as the Approvals screens show them, in the iPhone's zone and locale (vettid-android `Times`).
enum ApprovalTimes {
    /// A full date and time (expiries).
    static func full(_ d: Date) -> String { d.formatted(date: .abbreviated, time: .shortened) }

    /// A list row's date: the time today, the weekday this week, else the date.
    static func short(_ d: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        let day = calendar.startOfDay(for: d)
        let today = calendar.startOfDay(for: now)
        if day == today { return d.formatted(date: .omitted, time: .shortened) }
        if let weekAgo = calendar.date(byAdding: .day, value: -6, to: today), day >= weekAgo, day <= today {
            return d.formatted(.dateTime.weekday(.abbreviated))
        }
        return d.formatted(date: .abbreviated, time: .omitted)
    }
}

/// A time-critical row's countdown (ANDROID-PLAN §4 "The approvals indicator" 5): a clock and "Expires in 1:20" in bold, in the
/// urgency color for an urgent row and the normal text color for a sign-in. VoiceOver reads "Expires in 1 minute, 20 seconds".
/// Nothing without a [countdown].
struct ExpiresLine: View {
    @Environment(\.vettIDColors) private var colors
    let countdown: ApprovalCountdown?
    let now: Date

    /// The whole seconds left at [now], rounded up as the indicator's are.
    static func left(_ c: ApprovalCountdown, _ now: Date) -> Int64 { ApprovalsIndicator.secondsUntil(c.deadline, now) }

    /// The line: "Expires in 1:20".
    static func text(_ left: Int64) -> String { ApprovalsStrings.expiresIn(ApprovalsIndicator.face(left)) }

    /// What VoiceOver says: "Expires in 1 minute, 20 seconds".
    static func spoken(_ left: Int64) -> String { ApprovalsStrings.expiresIn(spokenDuration(left)) }

    static func color(urgent: Bool, _ c: VettIDColors) -> ThemeColor { urgent ? c.error : c.onSurface }

    var body: some View {
        if let countdown {
            let left = Self.left(countdown, now)
            HStack(spacing: Spacing.xs) {
                VettIDSymbol.schedule.image.scaledIcon(size: 16, weight: .regular)
                Text(verbatim: Self.text(left)).vettIDFont(.labelLarge, weight: .bold).monospacedDigit()
            }
            .foregroundStyle(Self.color(urgent: countdown.urgent, colors))
            .padding(.top, Spacing.xs)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Self.spoken(left))
            .accessibilityAddTraits(.updatesFrequently)
            .accessibilityIdentifier(countdown.urgent ? "approval_expires_urgent" : "approval_expires")
        }
    }
}
/// The Approvals list's clock: the instants of ``ApprovalsListTimes``, which depend on the approvals and on `covered` alone.
/// The one `TimelineView` follows a countdown's window boundaries by itself, and is built again (``ApprovalsListTimes/key``)
/// when the inputs change.
struct ApprovalsListClock: TimelineSchedule {
    let times: ApprovalsListTimes

    func entries(from start: Date, mode: TimelineScheduleMode) -> AnySequence<Date> {
        AnySequence(times.instants(from: start))
    }
}
#endif
