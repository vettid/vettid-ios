import SwiftUI

public extension EnvironmentValues {
    /// A full screen covers the app (IOS-PLAN §4.4 (1), "This phone can't use your vault"): every sheet and alert closes,
    /// since a presentation would stay above the cover and usable (``View/closesWhenCovered(_:)``).
    @Entry var vettIDCovered: Bool = false

    /// The app lock covers the app (the app's `AppLockGate`): the content underneath stays, its sheets included, but says nothing
    /// by itself (no announcement of what arrives meanwhile). Unlike ``vettIDCovered``, it closes nothing.
    @Entry var vettIDLocked: Bool = false

    /// The app's own call window is over the app: a screen that counts time in front does not count it. Only that window feeds
    /// it; CallKit's system screen makes the scene inactive instead (`scenePhase`).
    @Entry var vettIDCallScreenShown: Bool = false

    /// A screen the member asked for (the voluntary daily check) or a sheet the shell presents is over the shell: a screen that
    /// counts time in front does not count it. Unlike ``vettIDCovered`` it closes nothing.
    @Entry var vettIDOverlaid: Bool = false

    /// "Finish the move" holds the open app, or its sheet is up over it: a request screen that counts a second in front settles
    /// and does not count it. Read only by that screen; unlike ``vettIDLocked`` it hides and mutes nothing.
    @Entry var vettIDMoveHold: Bool = false

    /// The member-asked daily check is over the shell (the shell's `asked`): a request screen settles again once it is gone.
    @Entry var vettIDOwnerCheckAsked: Bool = false
}

public extension View {
    /// Runs [close] when the app is covered (``EnvironmentValues/vettIDCovered``), and at once if it already is: the
    /// presenter of a sheet or an alert closes it there.
    func closesWhenCovered(_ close: @escaping @MainActor () -> Void) -> some View {
        modifier(CoverCloses(close: close))
    }
}

/// [presented] while the app is not covered: a presentation's binding, closed at once by a cover.
public func uncovered(_ presented: Binding<Bool>, covered: Bool) -> Binding<Bool> {
    Binding(get: { presented.wrappedValue && !covered }, set: { presented.wrappedValue = $0 })
}

private struct CoverCloses: ViewModifier {
    @Environment(\.vettIDCovered) private var covered
    let close: @MainActor () -> Void

    func body(content: Content) -> some View {
        content
            .onAppear { if covered { close() } }
            .onChange(of: covered) { _, now in if now { close() } }
    }
}
