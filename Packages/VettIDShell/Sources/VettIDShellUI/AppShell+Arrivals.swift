#if os(iOS)
import SwiftUI
import VettIDApprovals
import VettIDApprovalsUI
import VettIDData
import VettIDShell
import VettIDUI

extension AppShell {
    /// What makes the banner decide again: the open asks, where the member is, and an arrival from the feed.
    struct ArrivalTrigger: Equatable {
        let entries: [PendingApproval]
        let gates: ArrivalGates
        let revision: Int
    }

    var arrivalTrigger: ArrivalTrigger {
        ArrivalTrigger(entries: approvals?.approvals ?? [], gates: currentArrivalGates, revision: arrivals?.revision ?? 0)
    }

    /// Where the banner may show (ANDROID-PLAN §4 "The approvals indicator" 7 and 8): the member is on another screen than
    /// Approvals (``ShellIndicator`` names the request screens and the full-screen flows), the app is active and in front
    /// (not under the app lock or the daily check), the vault is not held and no call screen or sheet is up.
    var currentArrivalGates: ArrivalGates {
        arrivalGates(locked: appLocked, active: scenePhase == .active)
    }

    func arrivalGates(locked: Bool, active: Bool) -> ArrivalGates {
        var g = ArrivalGates()
        g.active = active
        g.inFront = model.inFront(appLocked: locked)
        g.held = gate.gated || approvals == nil
        g.locked = locked
        if let last = model.path.last {
            g.requestOrFlow = ShellIndicator.hidden(last)
        } else {
            g.onApprovals = model.destination == .approvals
        }
        g.call = calls?.screenShown() ?? false
        g.sheet = model.showAccount
        return g
    }

    func updateArrivals() {
        guard let arrivals else { return }
        let names = Dictionary((connections?.connections ?? []).map { ($0.id, $0.displayName) }, uniquingKeysWith: { a, _ in a })
        let gates = currentArrivalGates
        arrivals.update(
            entries: approvals?.approvals ?? [], mayShow: gates.mayShow, onlyInactive: gates.onlyInactive, active: gates.active,
            forgets: approvals?.forgetCount ?? -1
        ) { arrival in
            ApprovalArrivalTexts.text(arrival, name: arrival.entry.connectionID.flatMap { AccountNames.cleaned(names[$0]) })
        }
    }

    /// The banner at the top, above the screen's own content, which it pushes down rather than covers: the text, **View**
    /// and a close button.
    @ViewBuilder var arrivalBanner: some View {
        if let arrivals, let shown = arrivals.current {
            InfoBanner(
                shown.text, actionLabel: ApprovalArrivalTexts.view, onAction: { arrivals.view() }, onDismiss: { arrivals.close() }
            )
            // The first second takes no tap, and looks and reads so, as the request screens' decisions do.
            .disabled(!arrivals.armed)
            .accessibilityIdentifier("arrival_banner")
        }
    }
}
#endif
