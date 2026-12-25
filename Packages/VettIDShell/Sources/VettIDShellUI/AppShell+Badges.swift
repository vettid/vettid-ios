#if os(iOS)
import SwiftUI
import VettIDApprovals
import VettIDData
import VettIDShell
import VettIDUI

extension AppShell {
    /// The drawer's counts (vettid-android `ShellBadges`): the open approvals, the same count as the approvals indicator's
    /// (ANDROID-PLAN §4 "The approvals indicator" 8), the conversations with unread messages (never a service's: Messages
    /// does not list services, IOS-PLAN §4.13), the open votes not yet voted on.
    /// Devices & agents has none: what a device asks for waits in Approvals.
    var badges: [TopLevelDestination: Int] {
        [
            .approvals: openApprovals.count,
            .messages: messages?.conversations.count { $0.unread > 0 && !$0.connection.isService } ?? 0,
            .votes: votes?.entry.badge ?? 0,
        ]
    }

    /// The open approvals at [approvalsNow] (ANDROID-PLAN §4 "The approvals indicator" 1, 3, 5): one source for the indicator
    /// and the drawer badge. A connection is named by its title, cleaned.
    var openApprovals: OpenApprovals {
        let names = Dictionary((connections?.connections ?? []).map { ($0.id, $0.displayName) }, uniquingKeysWith: { a, _ in a })
        return OpenApprovalRules.of(approvals?.approvals ?? [], now: approvalsNow) { AccountNames.cleaned(names[$0]) }
    }

    /// The indicator the shell provides (2, 8): none while the vault is held or the check due, at the app lock, while the call
    /// screen shows (on every route), or at 0; a tap always opens the Approvals list, never a single request (6). The screens
    /// it is hidden on opt out themselves (``ShellIndicator``). vettid-android `approvalsIndicator`.
    func approvalsIndicator(locked: Bool) -> ApprovalsIndicator? {
        let open = openApprovals
        // `screenShown` is read here, at render time, as the call screen's environment value is: the host's state is observed.
        guard approvals != nil, !gate.gated, !locked, !(calls?.screenShown() ?? false), open.count > 0 else { return nil }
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

    /// The instants at which the open approvals change by time alone (each deadline, the start of its last 2 minutes and its
    /// last minute).
    var approvalsChangeAt: [Date] { OpenApprovalRules.changesAt(approvals?.approvals ?? []) }

    /// Whether an expiry announcement may be spoken now (``ExpiryAnnouncements/mayAnnounce``): the indicator is on the screen in
    /// front, the shell is in front (``ShellModel/inFront(appLocked:)``: no app lock, member-asked check or check past its
    /// deadline over it, and no account sheet), nothing covers the app, and the scene is active.
    func expiryGateOpen(covered: Bool, sceneActive: Bool) -> Bool {
        let shown = model.path.last.map { detailIndicator($0, indicator) } ?? rootIndicator(indicator)
        return ExpiryAnnouncements.mayAnnounce(
            indicatorShown: shown != nil, shellInFront: model.inFront(appLocked: appLocked) && !model.showAccount, covered: covered,
            callScreenShown: calls?.screenShown() ?? false, sceneActive: sceneActive
        )
    }

    /// Tells VoiceOver, politely, that the soonest time-critical request has 2 minutes or 1 minute left (IOS-PLAN §4.12), at most
    /// once per entry and threshold ([memory]), and only while the gate is open (``expiryGateOpen(covered:sceneActive:)``).
    /// [now] is the time now, not ``approvalsNow``, which only moves at the change points: the caller gives the later of the two
    /// (a reopened gate or an arrival speaks the time left then). Called when the time moves on, the list changes or the gate opens.
    func announceExpiry(memory: ExpiryMemory, now: Date, covered: Bool = false, sceneActive: Bool = true) {
        let names = Dictionary((connections?.connections ?? []).map { ($0.id, $0.displayName) }, uniquingKeysWith: { a, _ in a })
        let list = approvals?.approvals ?? []
        memory.prune(keeping: Set(list.map(\.key)))
        guard expiryGateOpen(covered: covered, sceneActive: sceneActive), let a = ExpiryAnnouncements.next(
            list, now: now, announced: memory.marks, connectionName: { AccountNames.cleaned(names[$0]) }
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

extension EnvironmentValues {
    /// What time it is for the approvals' deadlines and how the shell sleeps to the next (the real ones; the tests' own, with
    /// fake time).
    @Entry var vettIDApprovalsClock = DeadlineClock()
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
/// again whenever the app comes back from the background (a sleep does not run while the phone sleeps) or the wall clock
/// changes (a time zone, a set time, daylight saving, the carrier's update). It keeps going while the app is only inactive
/// (Notification Center over it), so an entry stops counting at its deadline there too. vettid-android `deadlineClock` with
/// its `resumed`.
struct ApprovalsClock: ViewModifier {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.vettIDApprovalsClock) private var clock
    let points: [Date]
    @Binding var now: Date
    /// How many wall-clock changes were noticed: each one restarts the clock. One that came while the app was suspended is
    /// delivered on its return and counted then, which reads the time again as it should.
    @State private var timeChanges = 0

    func body(content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in
                timeChanges += 1
            }
            .task(id: Self.key(points, scenePhase, timeChanges: timeChanges)) {
                guard scenePhase != .background else { return }
                await clock.run(points) { now = $0 }
            }
    }

    /// What restarts the clock: a change of the points, a move into or out of the background, or a change of the wall clock.
    static func key(_ points: [Date], _ phase: ScenePhase, timeChanges: Int = 0) -> Key {
        Key(points: points, background: phase == .background, timeChanges: timeChanges)
    }

    struct Key: Equatable {
        let points: [Date]
        let background: Bool
        let timeChanges: Int
    }
}

/// The expiry announcements' wiring: as time moves on, as an entry arrives, and when what held them back goes away. Its
/// memory is in the view tree, so it survives re-renders.
struct ExpiryWatch: ViewModifier {
    let shell: AppShell
    @State private var memory = ExpiryMemory()
    @Environment(\.vettIDCovered) private var covered
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.vettIDApprovalsClock) private var clock

    func body(content: Content) -> some View {
        let active = scenePhase == .active
        content
            .onChange(of: shell.approvalsNow) { _, _ in say() }
            .onChange(of: shell.approvals?.approvals ?? []) { _, _ in say() }
            .onChange(of: shell.expiryGateOpen(covered: covered, sceneActive: active)) { _, open in if open { say() } }
    }

    /// At the time now: the later of the clock's last point and the real time (a clock point read a hair early would lose the
    /// 1-minute announcement, and ``AppShell/approvalsNow`` alone is stale between points).
    private func say() {
        let now = max(shell.approvalsNow, clock.time())
        shell.announceExpiry(memory: memory, now: now, covered: covered, sceneActive: scenePhase == .active)
    }
}
#endif
