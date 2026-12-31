import Foundation
import Observation
import VettIDVault

/// What the shell observes of the relay key (part of ``VaultRepository``).
@MainActor
public protocol RelayNoticeRepository: AnyObject, Observable, Sendable {
    /// (VAULT-MESSAGING 0.84.0 §3.4, §10.2) The latest `vault.status` has `relay: "refused"`: the vault could not move to its
    /// new relay address and may not receive messages until its keys are replaced. The shell's lasting notice, gone when a
    /// later status has no `relay`. Default: false.
    var relayRefused: Bool { get }
    /// (VAULT-MESSAGING §3.4.1 rule C) What the shell tells of the vault's keys, as a lasting notice: a conflict, or new keys
    /// this phone cannot confirm. Default: nil.
    var vaultKeysNotice: VaultKeysNotice? { get }
}

public extension RelayNoticeRepository {
    var relayRefused: Bool { false }
    var vaultKeysNotice: VaultKeysNotice? { nil }
}
