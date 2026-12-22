import Foundation
import VettIDVault

// Apple push registration over this manager's session (VAULT-MESSAGING §14.1): the registrar (``PushRegistrar``) asks the vault
// through these, is told when the vault opens, and is told what the vault asks (`push.token-needed`). The app sets
// ``push`` once at launch.
extension VaultManager {
    /// The registrar's calls: over the session as the member's own requests go (opened when needed), `noAnswer` when there is none.
    public func pushVaultOps() -> PushVaultOps {
        let ref = ManagerRef()
        ref.manager = self
        return PushVaultOps(
            isOpen: { ref.manager?.phase == .unlocked },
            register: { token, appID, environment in
                guard let api = try? await Self.memberApi(ref) else { return .noAnswer }
                return await api.pushRegister(token: token, appID: appID, environment: environment)
            },
            confirm: { code in
                guard let api = try? await Self.memberApi(ref) else { return .noAnswer }
                return await api.pushConfirm(code: code)
            }
        )
    }

    /// `push.token-needed` (§14.1): the vault holds no registration any more; a fresh token, or the same one, is registered.
    func pushEvent(_ m: VaultMessage) {
        if m.type == VaultApi.typePushTokenNeeded { push?.tokenNeeded(VaultApi.pushTokenNeededReason(m)) }
    }
}
