import Foundation
import SwiftUI
import VettIDData
import VettIDShell
import VettIDShellUI
import VettIDUI

/// When a due daily check opens (VAULT-MESSAGING §3.6.5, "the check opens when you leave this screen"; §3.6.5 also
/// forbids showing cached vault content): at once, except while a screen holds input the member has not saved or sent
/// (an item or rule being edited, a message or photos being written, a form with typed fields: ``View/holdsInput(_:)``).
/// Over such a screen it waits until the member leaves it (the input goes with it), leaves it for a deeper screen
/// (any change of the pushed screens) or returns to the app from the background, or until ``limit`` has passed since
/// the check came due, whichever is first; the input is kept under the cover. Agreed with vettid-android, which follows
/// (its `AppShell` today defers by screen with `armed`, set by a change of the back stack entry or by ON_START while the
/// check is due, and has no limit).
/// Only screens that hold input in progress defer it; any other screen is covered at once, so no cached vault content stays
/// on show while the vault is held (VAULT-MESSAGING §3.6.5). The screens declare their input (chosen; not in the spec).
struct OwnerCheckDeferral: Equatable {
    /// How long a due check waits over a screen with input in progress before it covers it anyway, the input kept
    /// (chosen; not in the spec: 5 minutes, agreed with vettid-android, which follows).
    static let limit: TimeInterval = 5 * 60

    /// Everything that arms or times the check is state of the gate view, so that a change decides again.
    private(set) var armed = false
    /// The app went to the background and has not come back to the foreground yet: `.inactive` to `.active` (Control Center,
    /// a permission prompt, the app lock's Face ID) is not a return.
    private(set) var wasBackground = false
    /// When the check was first seen due. The limit is measured from the vault's deadline, or from this when it is earlier
    /// (the vault says the check is held while the phone's clock has not reached the deadline).
    private(set) var dueSince: Date?

    /// Whether the check covers the shell: [opened] (the check screen is up and not done, or one was sent after an
    /// unlock that cancelled a recovery: at once), or due and not waiting on [input]. Waiting ends when the member leaves
    /// the screen or returns from the background (``armed``), or at the limit after the check came due. Pure: the gate
    /// latches the answer (a check that covered stays until it is passed).
    /// (ANDROID-PLAN 0.1.124) [askedOut]: a check the member asked for is with the vault or shows its tick; the due check
    /// waits for it whatever the rest (two checks never go together, and the tick is not cut short).
    func covers(gated: Bool, input: Bool, deadline: Date?, now: Date, opened: Bool, askedOut: Bool = false) -> Bool {
        if opened { return true }
        if askedOut { return false }
        guard gated else { return false }
        if !input || armed { return true }
        let since = [deadline, dueSince].compactMap { $0 }.min()
        return since.map { now >= $0.addingTimeInterval(Self.limit) } ?? false
    }

    /// The member left the screen (the pushed screens changed).
    mutating func screenChanged(gated: Bool) { if gated { armed = true } }

    /// The scene's phase changed: a return to the foreground from the background arms a due check.
    mutating func scene(_ phase: ScenePhase, gated: Bool) {
        if phase == .background { wasBackground = true }
        if phase == .active, wasBackground {
            wasBackground = false
            screenChanged(gated: gated)
        }
    }

    /// The check became due or is no longer due.
    mutating func gateChanged(gated: Bool, now: Date) {
        if gated {
            if dueSince == nil { dueSince = now }
        } else {
            armed = false
            dueSince = nil
        }
    }
}

/// A check that covered the shell stays until it is passed or no longer due: nothing under it (a screen registering input
/// in the same frame, a view appearing) takes it away. State of the gate view, so that a change decides again.
struct OwnerCheckLatch: Equatable {
    private(set) var latched = false

    func covered(_ raw: Bool) -> Bool { raw || latched }

    mutating func observe(_ raw: Bool) { if raw { latched = true } }

    mutating func release() { latched = false }
}

/// What the daily owner check does to the shell under it (VAULT-MESSAGING §3.6.5; vettid-android `clearAndSetSemantics`):
/// nothing of it is seen, read by VoiceOver, touched or typed into, and its sheets and dialogs close
/// (``EnvironmentValues/vettIDCovered``), while the views and their state stay, so that what the member had entered is
/// there after the check. Secret fields keep their value in memory only, as before; nothing is stored.
struct CoveredByCheck: ViewModifier {
    let covered: Bool
    /// A cover above this one (``View/credentialRequiredCover``) stays: this only adds to it, never lifts it.
    @Environment(\.vettIDCovered) private var outer
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content
            .environment(\.vettIDCovered, covered || outer)
            // To the screens the shell is as if in the background while the check covers it: the typed secrets and the
            // revealed values go as they do there (IOS-PLAN §6.3), and nothing is announced or notified. Drafts of
            // non-secret input stay.
            .environment(\.scenePhase, covered ? .background : scenePhase)
            .disabled(covered)
            .allowsHitTesting(!covered)
            .accessibilityHidden(covered)
            .opacity(covered ? 0 : 1)
            // No field of the shell keeps the keyboard.
            .onChange(of: covered) { _, now in
                if now { UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil) }
            }
    }
}
