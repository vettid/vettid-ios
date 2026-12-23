import Foundation
import VettIDVault

// The push snapshot's keys part copies the open session's transport state (IOS-PLAN §6.9, 0.1.98).
extension VaultManager {
    /// What the keys part copies of the open session; nil while there is no session, no vault, or the keys cannot be exported.
    public func pushSnapshotSource() -> PushSnapshotSource? {
        (try? session?.device.pushSnapshotSource()) ?? nil
    }

    /// Wires [device]'s changes and its invalidating messages to the app's hooks, and the owner checks' request to the same hook.
    func attachPushSnapshot(_ device: VaultDevice) {
        let hooks = pushHooks
        device.setPushSnapshotObserver { Task { @MainActor in hooks.changed?() } }
        device.setInvalidationObserver { hooks.invalidated?() ?? true }
        ownerChecks.beforeLearning = { await hooks.beforeLearning?() ?? .none }
        ownerChecks.learningEnded = { hooks.learningEnded?($0, $1) }
    }
}
