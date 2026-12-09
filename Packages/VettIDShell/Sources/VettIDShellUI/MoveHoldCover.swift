#if os(iOS)
import SwiftUI
import VettIDData
import VettIDUI

/// "Finish the move" holds the open app: the vault locks and unlocks under the shell, which stays mounted, and its sheet may stay
/// up after (a failure is said in it). For a request screen that counts a second in front it is a cover
/// (``EnvironmentValues/vettIDMoveHold``), like the app lock: it settles as the hold begins, counts no second under it, and its
/// first frame after it is already settling.
public struct MoveHoldCover: ViewModifier {
    private let holding: Bool

    public init(holding: Bool) { self.holding = holding }

    public func body(content: Content) -> some View {
        content.environment(\.vettIDMoveHold, holding)
    }
}

/// The notices of a move above [content], which is covered (``MoveHoldCover``) while "Finish the move" runs or its sheet is up.
public struct MoveHoldScope<Content: View>: View {
    private let vault: any VaultRepository
    private let phase: AppPhase
    private let sheetOpen: Bool
    private let setupLinkIgnored: Binding<Bool>
    private let content: Content
    @State private var sheetUp = false

    public init(
        vault: any VaultRepository, phase: AppPhase, sheetOpen: Bool = false, setupLinkIgnored: Binding<Bool> = .constant(false),
        @ViewBuilder content: () -> Content
    ) {
        self.vault = vault
        self.phase = phase
        self.sheetOpen = sheetOpen
        self.setupLinkIgnored = setupLinkIgnored
        self.content = content()
    }

    public var body: some View {
        VStack(spacing: 0) {
            MoveNotices(vault: vault, phase: phase, sheetOpen: sheetOpen, sheetUp: $sheetUp, setupLinkIgnored: setupLinkIgnored)
            content
        }
        .modifier(MoveHoldCover(holding: vault.finishingMove || sheetUp))
    }
}
#endif
