import Foundation
import VettIDData

/// The welcome's and "Vault elsewhere"'s ways to a vault that exists: the recovery and the transfer, and back from them.
extension OnboardingViewModel {
    /// Welcome: "I lost my phone": the recovery (§11.11), with the portal's recovery QR.
    public func startRecovery() { go(.recover) }

    /// Welcome: "Move from my old phone": the direct transfer (§6.7.1).
    public func startTransfer() { go(.transferIn) }

    /// Vault elsewhere: recover it on this phone.
    public func recover() { go(.recover) }

    /// Vault elsewhere: move it here from the old phone.
    public func transfer() { go(.transferIn) }

    /// Leaves the recovery or the transfer: back where it was started from.
    public func leaveMove() {
        if case .setup = account.phase { go(.vaultElsewhere) } else { go(.welcome) }
        // A refresh that hangs must not hold the next screen busy; its failure is still shown.
        attempt(marksBusy: false) { [account] in try await account.refresh() }
    }

    /// After a recovery deleted the vault: a new vault needs a new setup code.
    public func newVaultAfterMove() { start() }
}
