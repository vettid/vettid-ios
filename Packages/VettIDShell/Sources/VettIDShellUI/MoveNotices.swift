#if os(iOS)
import SwiftUI
import VettIDData
import VettIDOnboardingUI
import VettIDUI

/// The notices of a move, above every screen of the open app (release R, VAULT-MESSAGING §11.14.10): a move to this phone
/// that is not finished is asked about at every start in the open app, with "Finish the move" in a sheet (on the unlock
/// screen the unlock itself finishes it); the old phone that took the vault back ("The move didn't finish" succeeded, or the 7-day check found it still the
/// vault's app) and the keys removed from the old phone are each told once, until "OK"; the waiting check (the vault has not
/// confirmed the move) stays while it lasts. The
/// sheet stays through the lock and unlock it sends (and cannot be dismissed while they run); without a usable `user_guid`
/// (§6.7.1) it sends neither, the vault stays open, and the sheet shows the failure itself. Mirrors vettid-android
/// `MoveNotices`. Drawn by the root above every phase, so that the notice of a wipe (``movedAway``) is seen on the welcome screen.
public struct MoveNotices: View {
    @Environment(\.vettIDColors) private var colors
    @Environment(\.vettIDCovered) private var covered
    let vault: any VaultRepository
    let phase: AppPhase
    @State private var finishMoveOpen: Bool
    /// Told whether the sheet is presented, for ``MoveHoldScope``.
    private let sheetUp: Binding<Bool>?
    /// A setup link was opened on a phone that already has a vault (chosen; not in the spec): said once, with "OK".
    @Binding private var setupLinkIgnored: Bool

    /// [sheetOpen]: the sheet starts open (the tests'). [sheetUp]: set to whether the sheet is presented.
    public init(
        vault: any VaultRepository, phase: AppPhase, sheetOpen: Bool = false, sheetUp: Binding<Bool>? = nil,
        setupLinkIgnored: Binding<Bool> = .constant(false)
    ) {
        self.vault = vault
        self.phase = phase
        _finishMoveOpen = State(initialValue: sheetOpen)
        self.sheetUp = sheetUp
        _setupLinkIgnored = setupLinkIgnored
    }

    private var sheetPresented: Bool { finishMoveOpen && showsSheet && !covered }

    /// The sheet is offered while the vault is open, and kept through the lock and unlock it sends.
    static func showsSheet(pending: Bool, phase: AppPhase, finishingMove: Bool) -> Bool {
        pending && (phase == .unlocked || finishingMove)
    }

    private var showsSheet: Bool {
        Self.showsSheet(pending: vault.finishMovePending, phase: phase, finishingMove: vault.finishingMove)
    }

    public var body: some View {
        BannerArea {
            if vault.finishMovePending, phase == .unlocked {
                InfoBanner(
                    ShellMoveStrings.rootFinishMove, actionLabel: ShellMoveStrings.rootFinishMoveAction,
                    onAction: { finishMoveOpen = true }
                )
                .accessibilityIdentifier("finish_move_banner")
            }
            if vault.movedBack {
                InfoBanner(
                    ShellMoveStrings.rootMovedBack, actionLabel: ShellStrings.ownerCheckNoticeOk,
                    onAction: { vault.acknowledgeMovedBack() }
                )
                .accessibilityIdentifier("moved_back_banner")
            }
            // 7 days or more after the approval and the vault has not answered the check: the keys are kept, and the member is told
            // what to do (owner decision, 2026-10-23); the check is made again at each start and foreground.
            if vault.keptCheckPending {
                InfoBanner(ShellMoveStrings.rootKeptCheckWaiting)
                    .accessibilityIdentifier("kept_check_waiting_banner")
            }
            // The old phone removed its keys (the new phone finished the move, or 7 days passed): said once.
            if vault.movedAway {
                InfoBanner(
                    ShellMoveStrings.rootMovedAway, actionLabel: ShellStrings.ownerCheckNoticeOk,
                    onAction: { vault.acknowledgeMovedAway() }
                )
                .accessibilityIdentifier("moved_away_banner")
            }
            if setupLinkIgnored {
                InfoBanner(
                    ShellMoveStrings.rootSetupLinkIgnored, actionLabel: ShellStrings.ownerCheckNoticeOk,
                    onAction: { setupLinkIgnored = false }
                )
                .accessibilityIdentifier("setup_link_ignored_banner")
            }
        }
        .onChange(of: sheetPresented, initial: true) { _, up in sheetUp?.wrappedValue = up }
        .sheet(isPresented: Binding(get: { sheetPresented }, set: { if !covered { finishMoveOpen = $0 } })) {
            FinishMoveRoute(vault: vault) { if !vault.finishingMove { finishMoveOpen = false } }
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
                .presentationBackground(colors.background.color)
                .interactiveDismissDisabled(vault.finishingMove)
                .environment(\.vettIDColors, colors)
        }
    }
}
#endif
