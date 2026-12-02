import SwiftUI
import VettIDUI

/// "Finish the move" holds the open app: the vault locks and unlocks under the shell, which stays mounted. For the screens in it
/// that count a second in front it is a cover, like the app lock (``EnvironmentValues/vettIDLocked``): an open request screen
/// settles as the hold begins and counts no second under it, so its first frame after the hold is already settling.
public struct MoveHoldCover: ViewModifier {
    private let finishing: Bool
    @Environment(\.vettIDLocked) private var locked

    public init(finishing: Bool) { self.finishing = finishing }

    public func body(content: Content) -> some View {
        content.environment(\.vettIDLocked, locked || finishing)
    }
}
