import Foundation
import VettIDCrypto

/// What the member is told of the vault's keys (VAULT-MESSAGING §3.4.1 rule C, "A device or agent and its vault's links"),
/// mirroring the desktop: two lasting warnings, and only the conflict shows when both apply.
public enum VaultKeysNotice: Sendable, Equatable {
    /// A second, different successor of one of the vault's keys arrived: two copies of the vault are rotating. The first
    /// successor stays, the other was refused. Lasts for as long as the vault record does; only a new pairing (a recovery, a
    /// new enrollment) ends it (chosen; not in the spec, which says nothing of when an app's warning ends).
    case conflict
    /// The vault's rekeys have been refused for its identity (a link or signature that does not verify) for a day with none
    /// established, and no answer under the current key is waiting for its `hs.fin`. Judged only after a collect read the mailbox
    /// to its end. An established rekey ends it.
    case unconfirmed
}

extension VaultDevice {
    /// How long rekeys may keep being refused for the vault's identity or its links before ``VaultKeysNotice/unconfirmed``:
    /// the vault rekeys at an unlock and every 7 days, and a rekey carries the whole chain (S8), so one refused for it does not
    /// settle by itself (the desktop's `VAULT_KEYS_STALE_AFTER`).
    static let keysUnconfirmedAfter: TimeInterval = 24 * 3600

    /// The lasting warning about the vault's keys, if any. Judged by the clock now: a caller asks again from time to time.
    public var vaultKeysNotice: VaultKeysNotice? {
        let nowMs = Self.ms(now())
        return mem.withLock {
            guard let v = st.vault else { return nil }
            if v.keyConflict != nil { return .conflict }
            guard collectedAll, let since = v.rekeyRefusedMs, Double(nowMs - since) / 1000 >= Self.keysUnconfirmedAfter else { return nil }
            // An answer under the current key waits for its `hs.fin`: the rekey that fixes it may be about to be established.
            if let ik = try? Base64s.decodeStd(v.ik), awaiting.contains(where: { $0.resp.pinnedIk == ik }) { return nil }
            return .unconfirmed
        }
    }

    /// A long-poll round read the mailbox to its end (fewer messages than asked for, all handled): from now on the vault's
    /// keys are judged. A refusal time ahead of this phone's clock (set back) is brought back to now, so it cannot hold the
    /// warning off for good.
    func collectDrained() {
        let nowMs = Self.ms(now())
        let behind: Bool = mem.withLock {
            collectedAll = true
            guard let t = st.vault?.rekeyRefusedMs, t > nowMs else { return false }
            st.vault?.rekeyRefusedMs = nowMs
            return true
        }
        if behind { Task { try? await withLockSaving {} } }
    }

    /// A rekey was refused for the vault's identity, or for `rotations` that cannot be read: the clock toward
    /// ``VaultKeysNotice/unconfirmed`` starts, or keeps its first time, never ahead of [t]. Callers hold ``mem``.
    func startRekeyRefusedLocked(_ t: Date) {
        let nowMs = Self.ms(t)
        let first = st.vault?.rekeyRefusedMs ?? nowMs
        st.vault?.rekeyRefusedMs = min(first, nowMs)
    }

    /// The `hs.init` [pi] was refused with [e]: its valid links are kept as seen against the keys as they are and a conflict is
    /// recorded (judged as ``judgeLinksLocked(_:follow:)`` does without following); and, when it was refused for the vault's
    /// identity, the day-long clock starts. A late `hs.init` under a former key of the vault's own chain that leads nowhere
    /// new (its `ts` before that of the message that moved the keys) is refused without starting it: a newer one starts it.
    /// [movedKeys]: the links led to a new key. Callers hold ``mem``.
    func refusedRekeyLocked(_ e: CryptoError, _ pi: PendingInit, chainRefused: Bool, movedKeys: Bool, _ t: Date) {
        guard let v = st.vault else { return }
        if !pi.body.rotations.isEmpty, let verdict = try? judgeLinksLocked(pi.body.rotations, follow: false) {
            recordLinksLocked(verdict)
        }
        guard chainRefused || e == .protocolViolation("identity") else { return }
        let from = Base64s.encodeStd(pi.body.from.ik)
        let late = v.keysMovedMs.map { Self.ms(pi.inner.ts) < $0 } ?? false
        let former = from != v.ik && (v.followedLinks ?? []).contains { $0.old == from || $0.new == from }
        if !chainRefused, !movedKeys, late, former { return }
        startRekeyRefusedLocked(t)
    }
}
