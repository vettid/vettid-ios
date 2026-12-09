import Foundation
import VettIDData

/// What an unlock's answer leaves on the screen besides its message: the not-recognised and keys-gone offers, the earlier
/// secret, the `signer_refused` notice.
extension UnlockViewModel {
    /// An unreadable answer: the vault may not know this phone. A sealed answer shows that it does; other failures say
    /// nothing either way. The member API refusing this phone's app key (`401`) is no proof either, but the member may then
    /// erase VettID here too.
    static func notRecognised(after r: UnlockAttempt, before: Bool) -> Bool {
        guard case .failed(let kind, let code, _) = r else { return false }
        // A sealed `unknown_device` is not here: it is the proof of a replacement, and the phone was wiped already
        // (``HolderPolicy``).
        return code == UnlockState.codeUnreadable || kind == .unauthorized || before
    }

    /// The keys-gone offer: set by `device_secret`, and by the unlock's own `no_user_guid` refusal (§6.7.1: nothing will
    /// ever add a `user_guid`, so this phone cannot unlock; owner decision a, 2026-11-18), kept through failures that never
    /// reached the vault, cleared by any other answer of the vault.
    static func keysGone(after r: UnlockAttempt, before: Bool) -> Bool {
        guard case .failed(let kind, let code, _) = r else { return false }
        if kind == .deviceSecret || UnlockAttempt.isNoUserGuid(kind, code) { return true }
        return UnlockMessage.transientFailures.contains(kind) ? before : false
    }

    /// Whether an earlier phone secret could help (IOS-PLAN §6.3 item 5): not when the App Attest key is gone (§6.2),
    /// which no secret replaces.
    static func earlierSecretHelps(_ r: UnlockAttempt) -> Bool {
        guard case .failed(let kind, let code, _) = r else { return true }
        // Nor without a usable `user_guid`, which no secret adds: the unlock refuses before anything is sent.
        return code != VaultFailure.codeAppAttestKeyGone && !UnlockAttempt.isNoUserGuid(kind, code)
    }

    /// The `signer_refused` notice: set by that answer, cleared by any other sealed answer, kept through failures.
    static func signerRefused(after r: UnlockAttempt, before: Bool) -> Bool {
        switch r {
        case .signerRefused: true
        case .failed: before
        default: false
        }
    }
}
