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

    /// The instants at which the open approvals change by time alone (each deadline and the start of its last 2 minutes).
    var approvalsChangeAt: [Date] { OpenApprovalRules.changesAt(approvals?.approvals ?? []) }

    /// The approvals indicator for the screens of the stack, each of which may opt out.
    var indicator: ApprovalsIndicator? { approvalsIndicator(locked: appLocked) }

    /// What the top-level screen gets: none on Approvals itself.
    func rootIndicator(_ i: ApprovalsIndicator?) -> ApprovalsIndicator? { model.destination == .approvals ? nil : i }

    /// What a pushed screen gets: none on the screens of ``ShellIndicator``.
    func detailIndicator(_ route: ShellRoute, _ i: ApprovalsIndicator?) -> ApprovalsIndicator? {
        ShellIndicator.hidden(route) ? nil : i
    }
}

/// Moves [now] on at each of [points] without a new read (ANDROID-PLAN §4 "The approvals indicator" 3), and reads the time
/// again whenever the app comes back from the background (a sleep does not run while the phone sleeps) or the wall clock
/// changes (a time zone, a set time, daylight saving, the carrier's update). It keeps going while the app is only inactive
/// (Notification Center over it), so an entry stops counting at its deadline there too. vettid-android `deadlineClock` with
/// its `resumed`.
struct ApprovalsClock: ViewModifier {
    @Environment(\.scenePhase) private var scenePhase
    let points: [Date]
    @Binding var now: Date
    @Environment(\.vettIDApprovalsClock) private var clock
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

extension EnvironmentValues {
    /// The time and the sleep the approvals clock uses (the tests' own, to move time by hand).
    @Entry var vettIDApprovalsClock = DeadlineClock()
}
#endif
