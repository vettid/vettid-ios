import Foundation
import VettIDCrypto

/// What the member is told of the vault's keys (VAULT-MESSAGING §3.4.1 rule C, "A device or agent and its vault's links"),
/// mirroring the desktop: two lasting warnings, and only the conflict shows when both apply.
public enum VaultKeysNotice: Sendable, Equatable {
    /// A second, different successor of one of the vault's keys arrived: two copies of the vault are rotating. The first
    /// successor stays, the other was refused. Ends only when the vault's own new link is followed after a replacement of its keys
    /// from this phone (``VaultRecord/replacing``), or with a new pairing (chosen; not in the spec, which says nothing of when an
    /// app's warning ends). While a replacement that got its `ok` stands and the day of refused rekeys is proved, it is told as
    /// ``unconfirmed`` instead.
    case conflict
    /// The vault's rekeys have been refused for its identity (a link or signature that does not verify) for a day with none
    /// established, and no answer under the current key is waiting for its `hs.fin`. Judged once a collect read the mailbox to its
    /// end (a short batch of the long poll, or a `wait=0` probe of the stream), and then stored. An established rekey ends it.
    ///
    /// Limits (chosen; not in the spec): the judgment can be wrong for up to about a minute while the long poll stands in for the
    /// stream, or while a dead stream has not been noticed.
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

    /// The lasting warning about the vault's keys, if any: the conflict, else the unconfirmed keys once they were judged (stored,
    /// so that it is shown at the next opening too).
    public var vaultKeysNotice: VaultKeysNotice? {
        mem.withLock {
            guard let v = st.vault else { return nil }
            let unconfirmed = v.keysProved == true && v.rekeyRefusedMs != nil
            // While a replacement of the keys that got its `ok` stands, a conflict that still shows after the day of refused rekeys is
            // up and proved is told as the unconfirmed keys: replacing them again cannot help a phone that cannot follow its own
            // vault. A request that was lost may never have been carried out: the conflict's text stays then.
            let answered = v.replacing == v.keyConflict && v.replacingOk == true
            if v.keyConflict != nil { return unconfirmed && answered ? .unconfirmed : .conflict }
            return unconfirmed ? .unconfirmed : nil
        }
    }

    /// When (ms, this phone's clock) the answers waiting under the vault's current key stop holding the warning off: each waits
    /// for its `hs.fin` for a day at most (the desktop's `repairing`). Callers hold ``mem``.
    func keysWaiverEndsMs() -> Int64? {
        guard let ik = try? Base64s.decodeStd(st.vault?.ik ?? "") else { return nil }
        return awaiting.filter { $0.resp.pinnedIk == ik }.map { $0.createdMs + Int64(Self.keysUnconfirmedAfter * 1000) }.max()
    }

    /// The visibility timeout of the relay (60 s at vettid-relay), the longest `wait` and 5 s: how long after the stream opened or
    /// the last cut or failed attempt a `wait=0` collect proves the mailbox read to its end, a relay always looking at `wait=0`
    /// (RELAY-PROTOCOL §6.3 "A short batch"; chosen; not in the spec, the lead's bound).
    var keysProbeBound: TimeInterval { 60 + cfg.pollWait + 5 }

    /// As ``keysProbeBound`` plus the up to 5 minutes an empty answer to a waiting collect may rest on: the bound of a short batch
    /// from a long poll (the desktop's `DRAIN_AFTER`).
    var drainAfter: TimeInterval { 300 + keysProbeBound }

    /// The `credential.rotate` [id] itself goes out: the conflict standing is stored as the one it is asked for, with the vault's time
    /// as this phone knows it (the keys' clock; the vault's `ts` of a link is on that clock) and the links seen at that moment (an
    /// earlier unanswered request's mark for the same conflict stays). With no such time known, this phone's time less the 5 minutes
    /// the vault accepts. The mark belongs to the real send: a request that never goes out leaves none. A failed save never fails the
    /// replacement. (Chosen; not in the spec.)
    ///
    /// Limit: a request that was never carried out, plus an older link of the vault that this phone never saw and that arrives in a
    /// later rekey, ends the conflict.
    public func keysReplaceSent(id: String, ts: Date) async {
        try? await withLockSaving {
            guard let standing = st.vault?.keyConflict else { return }
            let at = Self.ms(keyClockLocked() ?? ts.addingTimeInterval(-300))
            let prior = ReplaceMark(
                conflict: st.vault?.replacing, ms: st.vault?.replacingMs, seen: st.vault?.replacingSeen, ok: st.vault?.replacingOk
            )
            replaceUndo.set(id, prior)
            if prior.conflict == standing, let ms = prior.ms {
                st.vault?.replacingMs = min(ms, at)
            } else {
                let seen = (st.vault?.seenLinks ?? []).map { $0.old + ">" + $0.new }
                st.vault?.replacing = standing
                st.vault?.replacingMs = at
                st.vault?.replacingSeen = seen
                st.vault?.replacingOk = false
            }
        }
        keysNoticeBroadcast.emit(())
    }

    /// Whether a replacement of the vault's keys is marked as asked for (a request that went out and was not refused).
    public var keysReplaceMarked: Bool { mem.withLock { st.vault?.replacing != nil } }

    /// The request [id]'s own answer. An `ok` ends nothing by itself: the mark stays, as with a lost answer, and it is kept that the
    /// `ok` came and the day of refused rekeys begins anew; the conflict ends when the vault's own new link is followed (``adoptVaultLinksLocked(_:at:keeping:)``). A refusal,
    /// or a request that never went out, puts back the mark that stood before it (an earlier request without an answer may have been
    /// carried out). The conflict stays in ``VaultRecord/shownConflicts``, so that the same second successor, refused again, does not
    /// raise it a second time.
    public func keysReplaceAnswered(id: String, ok: Bool) async {
        let undo = replaceUndo.take(id)
        try? await withLockSaving {
            if ok {
                let (marked, standing, answered) = (st.vault?.replacing, st.vault?.keyConflict, st.vault?.replacingOk == true)
                if marked != nil { st.vault?.replacingOk = true }
                // The day begins anew at the first `ok` for the standing conflict: what was refused before the replacement says nothing
                // about the new keys (chosen; not in the spec). Nothing still treats the old day as running (the probe's schedule reads it).
                if let marked, marked == standing, !answered {
                    st.vault?.rekeyRefusedMs = nil
                    st.vault?.keysProved = nil
                }
            } else if let undo {
                st.vault?.replacing = undo.conflict
                st.vault?.replacingMs = undo.ms
                st.vault?.replacingSeen = undo.seen
                st.vault?.replacingOk = undo.ok
            }
        }
        keysNoticeBroadcast.emit(())
    }

    /// A tick each time ``vaultKeysNotice`` may have changed: after each message handled and each collect read to its end (the
    /// warning of a day is a matter of time, and a collect comes at least every long poll).
    public func keysNoticeTicks() -> AsyncStream<Void> { keysNoticeBroadcast.stream() }

    /// A long-poll round read the mailbox to its end (fewer messages than asked for, all handled): the vault's keys are judged
    /// when the round was sent at least ``drainAfter`` after the collection started and after the last collect that failed or was cut
    /// (RELAY-PROTOCOL §6.3 "A short batch"; the desktop's `DRAIN_AFTER`). [sentAt]: the round's send, on ``DeviceConfig/uptime``.
    func collectDrained(sentAt: TimeInterval) { keysJudged(sentAt: sentAt, bound: drainAfter) }

    /// Judges the warning of new keys this phone cannot confirm after a collect read the mailbox to its end, sent at [sentAt] and
    /// at least [bound] after the last attempt that failed or was cut: when the day since the first refusal is up and no answer
    /// under the current key waits, it is stored as proved. A refusal time ahead of this phone's clock (set back) is brought back
    /// to now, so it cannot hold the warning off for good.
    func keysJudged(sentAt: TimeInterval, bound: TimeInterval) {
        let nowMs = Self.ms(now())
        let changed: Bool = mem.withLock {
            guard let t = st.vault?.rekeyRefusedMs else { return false }
            var changed = false
            if t > nowMs {
                st.vault?.rekeyRefusedMs = nowMs
                changed = true
            }
            let since = min(t, nowMs)
            let waiver = keysWaiverEndsMs() ?? 0
            guard sentAt >= collectUnsure + bound, Double(nowMs - since) / 1000 >= Self.keysUnconfirmedAfter, nowMs >= waiver,
                  st.vault?.keysProved != true else { return changed }
            st.vault?.keysProved = true
            return true
        }
        if changed { Task { try? await withLockSaving {} } }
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
        let late = v.keysMovedMs.map { Self.ms(pi.inner.ts) <= $0 } ?? false
        let former = from != v.ik && (v.followedLinks ?? []).contains { $0.old == from || $0.new == from }
        if !chainRefused, !movedKeys, late, former { return }
        startRekeyRefusedLocked(t)
    }

    /// A rekey `hs.init` under an epoch that is neither current nor confirmed is dropped, but its links are judged first, without
    /// following them, and what rule C finds is kept (the seen links and a conflict): a second successor of one of the vault's
    /// keys is a conflict whichever epoch carries it. There is no `rk` for such an epoch, so the body of the inner is parsed
    /// directly, not opened as a rekey. Callers hold ``mem``.
    func recordLinksOfOldEpochLocked(_ inner: Inner) {
        guard inner.type == HsTypes.initType, let body = try? HsInit.parse(inner.body), body.purpose == .rekey,
              !body.rotations.isEmpty, let verdict = try? judgeLinksLocked(body.rotations, follow: false) else { return }
        recordLinksLocked(verdict)
    }

    /// Opens the vault's rekey `hs.init`; one whose `rotations` cannot be read starts the day-long clock (this device cannot
    /// follow the vault's keys). Callers hold ``mem``.
    func openRekeyLocked(_ raw: [UInt8], _ ep: Epoch, _ t: Date) throws -> PendingInit {
        do { return try PendingInit.openRekey(raw, current: ep, now: t) } catch let e as CryptoError {
            // Crypto tells every fault of the member (a wrong type, a non-object, a missing field) as this one.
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
                    let r: ResolvedLinks
                    do {
                        let verdict = try self.judgeLinksLocked(links, follow: true)
                        if let e = verdict.error { throw e }
                        // Links all followed before count as none: they lead to the key held, and another `from.ik` is refused
                        // outside, as a rekey with no links is (a late one under a former key starts no clock).
                        guard let found = verdict.resolved else { throw CryptoError.protocolViolation("identity") }
                        (judged, resolved, r) = (verdict, found, found)
                    } catch {
                        chainRefused = true
                        throw error
                    }
                    // Links all followed that end at an earlier key than the one held are no chain to the key held: the `hs.init` is
                    // refused for the identity, whoever signs it, outside the `do` (it is no fault of the links: a late copy of a
                    // former key starts no clock).
                    if r.endsEarlier { throw CryptoError.protocolViolation("identity") }
                    return (r.ik, r.kem)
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
    public func recordKeyConflictForTesting() async {
        try? await withLockSaving { st.vault?.keyConflict = KeyConflict(old: "a", first: "b", second: "c") }
        keysNoticeBroadcast.emit(())
    }
    #endif
}
