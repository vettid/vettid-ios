import Foundation
import VettIDCrypto

// What the push snapshot's keys part copies of this device (IOS-PLAN §6.9, 0.1.98): the session keys, the relay URL, the vault's relay
// key, and a copy of the mailbox's relay key seed, with the opening's name. The app writes the snapshot; this only reads the state.

/// What the keys part needs of a device. Secret: the app wraps the seed at once and keeps nothing of it.
public struct PushSnapshotSource: Sendable, Equatable {
    /// The keyring's export, base64.
    public let sessions: String
    /// This device's own relay (its mailbox is there).
    public let relayURL: String
    /// The vault's relay key, as the device state holds it (base64).
    public let vaultRelayKey: String
    public let relaySeed: [UInt8]
    /// The vault's current opening as this device last learned it.
    public let unlockID: String?
}

private struct Copied {
    let sessions: String
    let url: String
    let relayPk: String
}

extension VaultDevice {
    /// What the keys part copies, or nil while the device holds no vault. Throws when the keys cannot be exported.
    public func pushSnapshotSource() throws -> PushSnapshotSource? {
        let state: Copied? = try mem.withLock {
            guard let vault = st.vault else { return nil }
            return Copied(sessions: Base64s.encodeStd(try keyring.export()), url: cfg.relayURL, relayPk: vault.relayPk)
        }
        guard let state else { return nil }
        return PushSnapshotSource(
            sessions: state.sessions, relayURL: state.url, vaultRelayKey: state.relayPk, relaySeed: try secrets.relay.seed(),
            unlockID: unlockID
        )
    }

    /// Told, after the state is saved, when the session keys, the relay URL or the vault's relay key changed since the last
    /// time it was told, and when the opening's name changes. Called on whatever thread changed it, possibly holding the
    /// device's state lock: it must only schedule. One observer.
    public func setPushSnapshotObserver(_ observer: (@Sendable () -> Void)?) {
        pushLock.withLock {
            pushObserver = observer
            pushFingerprint = nil
        }
    }

    /// Called after a save: compares what the snapshot copies with what the observer was last told.
    func pushStateSaved() {
        let now: [String]? = mem.withLock { st.vault.map { [$0.sessions, cfg.relayURL, $0.relayPk] } }
        guard let now else { return }
        let tell: (@Sendable () -> Void)? = pushLock.withLock {
            guard let observer = pushObserver, now != pushFingerprint else { return nil }
            pushFingerprint = now
            return observer
        }
        tell?()
    }

    /// Called when the opening's name changes.
    func pushOpeningChanged() {
        let tell = pushLock.withLock { pushObserver }
        tell?()
    }
}

extension VaultDevice {
    /// The vault's own types that end or suspend an opening: collecting one invalidates the push snapshot's open part, whatever its
    /// `unlock_id` (IOS-PLAN §6.9, 0.1.98: a local invalidation, before the message is acked).
    static let invalidatingTypes: Set<String> = ["vault.held", "vault.locking"]

    /// Called synchronously, on the collecting thread, for every `vault.held` and `vault.locking` the device collects, before the
    /// relay message is acked: the observer erases the open part and returns when it is erased. One observer.
    public func setInvalidationObserver(_ observer: (@Sendable () -> Void)?) {
        pushLock.withLock { invalidationObserver = observer }
    }

    func vaultInvalidates(_ type: String) {
        guard Self.invalidatingTypes.contains(type) else { return }
        let observer = pushLock.withLock { invalidationObserver }
        observer?()
    }
}
