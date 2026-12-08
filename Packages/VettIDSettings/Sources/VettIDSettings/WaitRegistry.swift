import Foundation
import VettIDData

/// The wait the vault asked for after a PIN or password attempt, kept where it outlives the screen (VAULT-MESSAGING §10.1: the
/// app does not resend before the wait ends): closing and reopening the screen, or the app leaving the foreground, does not end
/// it, nor does a lock. One per operation, in memory. The app owns one (``shared``) and clears it at a wipe.
@MainActor
public final class WaitRegistry {
    /// The operations that send a PIN or a password and can be told to wait.
    public enum Operation: Sendable, Hashable {
        case changePin, changePassword, deleteVault, newCredential, newPhoneSecret, rotate, unlockWindow
    }

    /// The registry the screens use.
    public static let shared = WaitRegistry()

    private var waits: [Operation: (kind: FailureKind, deadline: WaitDeadline)] = [:]
    private var following: Task<Void, Never>?

    public init() {}

    /// What [operation] was told, while its wait runs; an ended wait is forgotten.
    public func current(_ operation: Operation) -> (kind: FailureKind, deadline: WaitDeadline)? {
        guard let w = waits[operation] else { return nil }
        if w.deadline.isRunning() { return w }
        waits[operation] = nil
        return nil
    }

    /// [operation] failed with [error]: its wait, if it asked for one, is kept; any other failure ends what was kept.
    public func record(_ operation: Operation, error: any Error) -> WaitDeadline? {
        guard let f = error as? VaultFailure, f.kind == .rateLimited || f.kind == .backoff, f.retryAfterSeconds > 0 else {
            waits[operation] = nil
            return nil
        }
        let deadline = WaitDeadline(seconds: f.retryAfterSeconds)
        waits[operation] = (f.kind, deadline)
        return deadline
    }

    /// A change of PIN or password, or a new credential, whose lost answer was decided as a refusal with a wait
    /// (``ChangeCheck/Status/refused(_:code:retryAfterSeconds:)``): its wait is kept as the refusal arrives, whichever screen
    /// is open or none, so a screen opened later holds its send too. (chosen; not in the spec)
    public func record(_ check: ChangeCheck?) {
        guard let check, case .refused(let kind, let code, let wait) = check.status else { return }
        let operation: Operation = switch check.type {
        case .pin: .changePin
        case .password: .changePassword
        case .reset: .newCredential
        }
        _ = record(operation, error: VaultFailure(kind, code: code, retryAfterSeconds: wait))
    }

    /// Keeps the waits of [vault]'s decided changes (``record(_:)``) from now on, in place of any vault followed before.
    public func follow(_ vault: any VaultRepository) {
        following?.cancel()
        following = VettIDSettings.follow(self, read: { _ in vault.changeCheck }, apply: { $0.record($1) })
    }

    /// A wipe: nothing is kept for the vault that was here.
    public func clearAll() { waits = [:] }
}
