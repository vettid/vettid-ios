#if os(iOS)
import SwiftUI
import VettIDApprovals
import VettIDData
import VettIDShell
import VettIDUI

extension AppShell {
    /// The drawer's counts (vettid-android `ShellBadges`): the open approvals, the same count as the approvals indicator's
    /// (ANDROID-PLAN §4 "The approvals indicator" 8), the conversations with unread messages, the open votes not yet voted on.
    /// Devices & agents has none: what a device asks for waits in Approvals.
    var badges: [TopLevelDestination: Int] {
        [
            .approvals: openApprovals.count,
            .messages: messages?.conversations.count { $0.unread > 0 } ?? 0,
            .votes: votes?.entry.badge ?? 0,
        ]
    }

    /// The open approvals at [approvalsNow] (ANDROID-PLAN §4 "The approvals indicator" 1, 3, 5): one source for the indicator
    /// and the drawer badge. A connection is named by its title, cleaned.
    var openApprovals: OpenApprovals {
        let names = Dictionary((connections?.connections ?? []).map { ($0.id, $0.displayName) }, uniquingKeysWith: { a, _ in a })
        return OpenApprovalRules.of(approvals?.approvals ?? [], now: approvalsNow) { AccountNames.cleaned(names[$0]) }
    }

    /// The indicator the shell provides (2, 8): none while the vault is held or the check due, at the app lock, or at 0; a
    /// tap always opens the Approvals list, never a single request (6). The screens it is hidden on opt out themselves
    /// (``ShellIndicator``). vettid-android `approvalsIndicator`.
    func approvalsIndicator(locked: Bool) -> ApprovalsIndicator? {
        let open = openApprovals
        guard approvals != nil, !gate.gated, !locked, open.count > 0 else { return nil }
        return ApprovalsIndicator(
            count: open.count,
            critical: open.critical != nil,
            urgent: open.critical?.urgent == true,
            deadline: open.critical?.deadline,
            // A name the connection or device chose: isolated, as everywhere it is spoken (11).
            label: open.critical?.label.flatMap(AccountNames.isolateOrNull),
            onTap: { [model] in model.navigate(.approvals) }
        )
    }

    /// The instants at which the open approvals change by time alone (each deadline and the start of its last 2 minutes).
    var approvalsChangeAt: [Date] { OpenApprovalRules.changesAt(approvals?.approvals ?? []) }

    /// Whether an expiry announcement may be spoken now (``ExpiryAnnouncements/mayAnnounce``): the indicator is on the screen in
    /// front, and nothing covers the app.
    func expiryGateOpen(covered: Bool, inBackground: Bool) -> Bool {
        let shown = model.path.last.map { detailIndicator($0, indicator) } ?? rootIndicator(indicator)
        return ExpiryAnnouncements.mayAnnounce(
            indicatorShown: shown != nil, locked: appLocked, covered: covered,
            callScreenShown: calls?.screenShown() ?? false, inBackground: inBackground
        )
    }

    /// Tells VoiceOver, politely, that the soonest time-critical request has 2 minutes or 1 minute left (IOS-PLAN §4.12), at most
    /// once per entry and threshold ([memory]), and only while the indicator is on the screen in front (not held, due, locked,
    /// covered, under the call screen or in the background). Called when the time moves on, the list changes or the gate opens.
    func announceExpiry(memory: ExpiryMemory, covered: Bool = false, inBackground: Bool = false) {
        let names = Dictionary((connections?.connections ?? []).map { ($0.id, $0.displayName) }, uniquingKeysWith: { a, _ in a })
        let list = approvals?.approvals ?? []
        memory.prune(keeping: Set(list.map(\.key)))
        guard expiryGateOpen(covered: covered, inBackground: inBackground), let a = ExpiryAnnouncements.next(
            list, now: approvalsNow, announced: memory.marks, connectionName: { AccountNames.cleaned(names[$0]) }
        ), let label = AccountNames.isolateOrNull(a.name) else { return }
        memory.marks.insert(a.mark)
        Announcer.announce(expiryAnnouncementText(label: label, seconds: a.seconds), .polite)
    }

    /// The approvals indicator for the screens of the stack, each of which may opt out.
    var indicator: ApprovalsIndicator? { approvalsIndicator(locked: appLocked) }

    /// What the top-level screen gets: none on Approvals itself.
    func rootIndicator(_ i: ApprovalsIndicator?) -> ApprovalsIndicator? { model.destination == .approvals ? nil : i }

    /// What a pushed screen gets: none on the screens of ``ShellIndicator``.
    func detailIndicator(_ route: ShellRoute, _ i: ApprovalsIndicator?) -> ApprovalsIndicator? {
        ShellIndicator.hidden(route) ? nil : i
    }
}

/// The (entry, threshold) pairs already announced (``ExpiryAnnouncements``): kept across re-renders, not across a relaunch.
/// Not observable, so remembering one redraws nothing.
@MainActor
final class ExpiryMemory {
    var marks: Set<ExpiryAnnouncements.Mark> = []

    /// Forgets the entries that are gone.
    func prune(keeping keys: Set<String>) { marks = marks.filter { keys.contains($0.key) } }
}

/// Moves [now] on at each of [points] without a new read (ANDROID-PLAN §4 "The approvals indicator" 3), and reads the time
/// again whenever the app comes back from the background (a sleep does not run while the phone sleeps). It keeps going while
/// the app is only inactive (Notification Center over it), so an entry stops counting at its deadline there too.
/// vettid-android `deadlineClock` with its `resumed`.
struct ApprovalsClock: ViewModifier {
    @Environment(\.scenePhase) private var scenePhase
    let points: [Date]
    @Binding var now: Date

    func body(content: Content) -> some View {
        content.task(id: Self.key(points, scenePhase)) {
            guard scenePhase != .background else { return }
            await DeadlineClock().run(points) { now = $0 }
        }
    }

    /// What restarts the clock: a change of the points, or a move into or out of the background.
    static func key(_ points: [Date], _ phase: ScenePhase) -> Key { Key(points: points, background: phase == .background) }

    struct Key: Equatable {
        let points: [Date]
        let background: Bool
    }
}
/// The expiry announcements' wiring: as time moves on, as an entry arrives, and when what held them back goes away. Its
/// memory is in the view tree, so it survives re-renders.
struct ExpiryWatch: ViewModifier {
    let shell: AppShell
    @State private var memory = ExpiryMemory()
    @Environment(\.vettIDCovered) private var covered
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        let background = scenePhase == .background
        content
            .onChange(of: shell.approvalsNow) { _, _ in say() }
            .onChange(of: shell.approvals?.approvals ?? []) { _, _ in say() }
            .onChange(of: shell.expiryGateOpen(covered: covered, inBackground: background)) { _, open in if open { say() } }
    }

    private func say() {
        shell.announceExpiry(memory: memory, covered: covered, inBackground: scenePhase == .background)
    }
}
#endif
