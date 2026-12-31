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

/// How far a refused `hs.init` got: its links were judged, the links refused it, the links led to a new key.
struct RekeyRefusal {
    let chainJudged: Bool
    let chainRefused: Bool
    let movedKeys: Bool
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
            // An answer under the current key, less than a day old, waits for its `hs.fin`: the rekey that fixes it may be about
            // to be established.
            let recent = { (a: Awaiting) in Double(nowMs - a.createdMs) / 1000 < Self.keysUnconfirmedAfter }
            if let ik = try? Base64s.decodeStd(v.ik), awaiting.contains(where: { $0.resp.pinnedIk == ik && recent($0) }) { return nil }
            return .unconfirmed
        }
    }

    /// The visibility timeout the relay is taken to use (60 s at vettid-relay) plus the look an empty answer to a waiting collect
    /// may rest on (up to 5 minutes), the longest `wait` and 5 s: how long after an attempt that failed or went unanswered
    /// (or after the collection started) a short batch proves the mailbox drained.
    var drainAfter: TimeInterval { 300 + 60 + cfg.pollWait + 5 }

    /// A `credential.rotate` asked from this phone succeeded: the vault's keys were replaced, so the conflict warning ends (chosen;
    /// not in the spec, which says nothing of when an app's warning ends). Only the conflict: the day of refused rekeys runs on
    /// until a rekey is established. The conflict stays in ``VaultRecord/shownConflicts``, so that the same second successor,
    /// refused again, does not raise it a second time.
    public func keysReplaced() async {
        guard mem.withLock({ st.vault?.keyConflict != nil }) else { return }
        try? await withLockSaving { st.vault?.keyConflict = nil }
        keysNoticeBroadcast.emit(())
    }

    /// A tick each time ``vaultKeysNotice`` may have changed: after each message handled and each collect read to its end (the
    /// warning of a day is a matter of time, and a collect comes at least every long poll).
    public func keysNoticeTicks() -> AsyncStream<Void> { keysNoticeBroadcast.stream() }

    /// A long-poll round read the mailbox to its end (fewer messages than asked for, all handled): from now on the vault's
    /// keys are judged. A refusal time ahead of this phone's clock (set back) is brought back to now, so it cannot hold the
    /// warning off for good.
    ///
    /// Only a short batch whose round was sent at least ``drainAfter`` after the collection started, after the last collect
    /// that failed or was cut (RELAY-PROTOCOL §6.3 "A short batch"; the desktop's `DRAIN_AFTER`) counts: an earlier lease may
    /// hide a message the short batch is short without. [sentAt]: the round's send, on ``DeviceConfig/uptime``.
    func collectDrained(sentAt: TimeInterval) {
        let nowMs = Self.ms(now())
        let after = drainAfter
        let behind: Bool = mem.withLock {
            if sentAt >= collectUnsure + after { collectedAll = true }
            guard let t = st.vault?.rekeyRefusedMs, t > nowMs else { return false }
            st.vault?.rekeyRefusedMs = nowMs
            return true
        }
        if behind { Task { try? await withLockSaving {} } }
        keysNoticeBroadcast.emit(())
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
    func refusedRekeyLocked(_ e: CryptoError, _ pi: PendingInit, _ how: RekeyRefusal, _ t: Date) {
        let (chainJudged, chainRefused, movedKeys) = (how.chainJudged, how.chainRefused, how.movedKeys)
        guard let v = st.vault else { return }
        // Only once the checks that do not depend on the links passed (the links were judged): a rekey refused earlier records nothing.
        if chainJudged, !pi.body.rotations.isEmpty, let verdict = try? judgeLinksLocked(pi.body.rotations, follow: false) {
            recordLinksLocked(verdict)
        }
        guard chainRefused || e == .protocolViolation("identity") else { return }
        let from = Base64s.encodeStd(pi.body.from.ik)
        let late = v.keysMovedMs.map { Self.ms(pi.inner.ts) < $0 } ?? false
        let former = from != v.ik && (v.followedLinks ?? []).contains { $0.old == from || $0.new == from }
        if !chainRefused, !movedKeys, late, former { return }
        startRekeyRefusedLocked(t)
    }

    /// Opens the vault's rekey `hs.init`; one whose `rotations` cannot be read starts the day-long clock (this device cannot
    /// follow the vault's keys). Callers hold ``mem``.
    func openRekeyLocked(_ raw: [UInt8], _ ep: Epoch, _ t: Date) throws -> PendingInit {
        do { return try PendingInit.openRekey(raw, current: ep, now: t) } catch let e as CryptoError {
            if e == .format("rotations") { startRekeyRefusedLocked(t) }
            throw e
        }
    }

    /// Answers the `hs.init` [pi] (§3.4.1 S8): its links lead from the stored `ik` (links already followed are skipped) to the
    /// key it signs with. Followed when answered (§3.4.1 "A device or agent and its vault's links"), in this write, with what
    /// rule C found; the `hs.fin` applies nothing more. Refused: nothing moves, what rule C found is kept and a refusal for
    /// the vault's identity starts the clock (``refusedRekeyLocked(_:_:_:_:)``). Callers hold ``mem``.
    func respondToRekeyLocked(_ pi: PendingInit, _ v: VaultRecord, sender: [UInt8], _ t: Date) throws -> (Responder, [UInt8]) {
        var judged: LinkVerdict?
        var resolved: ResolvedLinks?
        var chainRefused = false, chainJudged = false
        let answer: (Responder, [UInt8])
        do {
            answer = try pi.respond(ResponderConfig(
                identity: secrets.identity, pinnedSuite: v.suite, policy: .vaultToDevice, collectSender: sender,
                recordRelayKey: try Base64s.decodeStd(v.relayPk), knownInitiatorIk: try Base64s.decodeStd(v.ik), now: t,
                features: DeviceFeatures.all,
                rekeyChain: { links in
                    chainJudged = true
                    if links.isEmpty { return (try Base64s.decodeStd(v.ik), nil) }
                    do {
                        let verdict = try self.judgeLinksLocked(links, follow: true)
                        if let e = verdict.error { throw e }
                        // Links all followed before count as none: they lead to the key held, and another `from.ik` is refused
                        // outside, as a rekey with no links is (a late one under a former key starts no clock).
                        guard let r = verdict.resolved else { throw CryptoError.protocolViolation("identity") }
                        // Links all followed that end at an earlier key than the one held are no chain to the key held: the
                        // `hs.init` is refused whoever signs it, with the refusal made outside this closure (no key matches).
                        if r.endsEarlier { return ([UInt8](repeating: 0, count: 32), nil) }
                        (judged, resolved) = (verdict, r)
                        return (r.ik, r.kem)
                    } catch {
                        chainRefused = true
                        throw error
                    }
                }
            ))
        } catch let e as CryptoError {
            refusedRekeyLocked(
                e, pi, RekeyRefusal(chainJudged: chainJudged, chainRefused: chainRefused, movedKeys: resolved?.fresh.isEmpty == false), t
            )
            throw e
        }
        if let judged, let resolved {
            recordLinksLocked(judged)
            adoptVaultLinksLocked(resolved, at: pi.inner.ts, keeping: answer.0)
        }
        return answer
    }

    #if DEBUG
    /// For the tests of the layers above: a conflict is recorded as a second successor would, and the notice ticks.
    public func recordKeyConflictForTesting() {
        mem.withLock { st.vault?.keyConflict = KeyConflict(old: "a", first: "b", second: "c") }
        keysNoticeBroadcast.emit(())
    }
    #endif
}
