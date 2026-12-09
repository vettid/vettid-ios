import VettIDData
import VettIDOnboarding

/// What the root decides from the phase alone: what becomes of a setup link and of the waits, the "Try again" of the start
/// and unreachable screens, and what the open vault shows.
extension AppRoot {
    /// A setup link waiting in [inbox] while [phase] has a vault is dropped, so that no later setup (after a Delete vault in the
    /// same run) redeems it; true when one was dropped. A link that came while the phase was still being read is judged here
    /// when the phase is known.
    static func dropSetupLink(phase: AppPhase, inbox: SetupLinkInbox) -> Bool {
        guard hasVault(phase), inbox.link != nil else { return false }
        inbox.consume()
        return true
    }

    /// A wipe: the waits kept for the vault that was here end. A lock does not end them, nor does a setup stage that follows an
    /// unlock of the same vault (`.recovering`, `.needsCredential`, `.finishing`).
    static func waitsEnd(with phase: AppPhase) -> Bool { phase == .signedOut }

    /// The start screen's and the unreachable screen's "Try again" are the member's: always answered.
    static func tryAgain(_ reader: PhaseReader) -> @MainActor () async -> Void { { await reader.tryAgain() } }

    /// A vault is set up on this phone (the setup flow has nothing to do).
    static func hasVault(_ phase: AppPhase) -> Bool {
        switch phase {
        case .locked, .unlocked: true
        // A vault being deleted is gone in a moment: a setup link that comes now is kept for the setup after it.
        default: false
        }
    }
}

/// What the open vault shows (owner decision 2026-11-17): the release gate with the update while the vault is behind its
/// release, with "Checking your vault's software" while its release is read (again, until that succeeds), and the shell
/// otherwise.
enum OpenAppScreen: Equatable {
    case releaseGate
    case releaseCheck
    case shell

    static func of(behind: Bool, checking: Bool) -> OpenAppScreen {
        if behind { return .releaseGate }
        return checking ? .releaseCheck : .shell
    }
}
