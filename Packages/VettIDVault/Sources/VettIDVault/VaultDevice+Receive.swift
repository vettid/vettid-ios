import Foundation
import VettIDCrypto
import VettIDRelay

// Receiving (VAULT-MESSAGING §8.2–§8.4, §6.5, §7): classification, dedupe, sessions, rekeys and tokens.
extension VaultDevice {
    /// Processes one collected message. Classification is by sender and recipient kid only (§13.6). A message of a
    /// rekey's new epoch that arrived before the rekey's `hs.fin` is neither recorded as seen nor acked
    /// (``LeaveUnacked``): the relay delivers it again, and it is opened once `hs.fin` has arrived (§6.3, §8.4).
    public func handle(_ m: RelayMessage) async throws {
        // A handling can take the held fin out of the outbox (`device.paired`, a failed handling's undo).
        defer { publishPairingHeld() }
        let after = AfterLockWork()
        do {
            try await AfterLockWork.$current.withValue(after) { try await handleLocked(m) }
        } catch {
            // The replies queued while handling are stored by the save that ends it, and go out only after it succeeded: when
            // the handling ended in an error (the save included), none is deposited (a rekey's `hs.resp` before its responder
            // is on disk would leave the device unable to read the new epoch after a restart), and the entries it put in the
            // outbox are taken out again.
            after.drop()
            await after.run() // what belongs to an entry the handling stored itself (an hs.fin and its code)
            throw error
        }
        // The replies to the vault go out after the lock: a relay that stalls holds up this message's ack, not the
        // answers to every other request. They are this call's own.
        await after.run()
    }

    private func handleLocked(_ m: RelayMessage) async throws {
        try await lock.withLock {
            let t = now()
            let before = mem.withLock {
                HandlingStart(
                    seen: st.seen, seenInner: st.seenInner, issuedExpMs: st.issuedExpMs,
                    outbox: Set(st.outbox.map(\.id)), awaiting: awaiting.map(\.resp), confirmAtMs: st.vault?.confirmAtMs
                )
            }
            mem.withLock { memory.keptOnError = [] }
            let fresh: Bool = mem.withLock {
                guard st.seen[m.msgID] == nil else { return false }
                st.seen[m.msgID] = Self.ms(t)
                Self.prune(&st.seen, t)
                return true
            }
            guard fresh else { return }
            do {
                try await handleFresh(m, t)
            } catch {
                // The message is not taken as handled (its ids are forgotten, so that the relay's redelivery is handled and
                // answered, not acked unanswered), and the entries the handling queued are taken out again, so that the
                // redelivery's answer is the only one: even one that another write happened to store. The exception is what
                // the handling stored by a write of its own (an `hs.fin`, ``memory.keptOnError``): it is on disk by that write.
                forgetHandling(before)
                throw error
            }
        }
    }

    /// What a handling can change in the state without a write of its own, as it was when the handling began.
    struct HandlingStart {
        let seen: [String: Int64]
        let seenInner: [String: Int64]
        let issuedExpMs: Int64
        let outbox: Set<String>
        let awaiting: [Responder]
        /// When `hs.confirm` was last queued: one the failed handling queued is taken out, so its time goes too.
        let confirmAtMs: Int64?
    }

    /// A failed handling is undone: its message ids are forgotten, the entries it queued are taken out (and are no longer in
    /// flight: their deposit was dropped with the handling's work after the lock), the standing token it minted is forgotten
    /// (the redelivery issues one), and the rekey responders it made are dropped (their `hs.resp` never went out).
    ///
    /// Not undone: the vault's keys a rekey's links moved (``adoptVaultLinksLocked(_:keeping:)``). After a failed save the
    /// followed key may stay in memory without the answer until the next save; the text allows it (a device may follow
    /// without answering, §3.4.1 "A device or agent and its vault's links"), and the redelivered `hs.init` is answered.
    private func forgetHandling(_ before: HandlingStart) {
        mem.withLock {
            st.seen = before.seen
            st.seenInner = before.seenInner
            st.issuedExpMs = before.issuedExpMs
            // Unless the hs.confirm of an activation that stands is kept (``queueConfirmed(_:)``).
            if !st.outbox.contains(where: { $0.type == HsTypes.confirm && memory.keptOnError.contains($0.id) }) {
                st.vault?.confirmAtMs = before.confirmAtMs
            }
            let gone = Set(st.outbox.map(\.id)).subtracting(before.outbox).subtracting(memory.keptOnError)
            st.outbox.removeAll { gone.contains($0.id) }
            outboxInFlight.subtract(gone)
            let known: (Responder) -> Bool = { r in before.awaiting.contains { $0 === r } }
            for a in awaiting where !known(a.resp) {
                a.resp.abort()
                unsavedResps.remove(ObjectIdentifier(a.resp))
            }
            awaiting.removeAll { !known($0.resp) }
        }
    }

    private func handleFresh(_ m: RelayMessage, _ t: Date) async throws {
        do {
            try await process(m, t)
        } catch let e as CryptoError where e.kind == .early {
            mem.withLock { _ = st.seen.removeValue(forKey: m.msgID) }
            try save()
            throw LeaveUnacked(e.description)
        } catch is CryptoError, is TokenError {
            // dropped (§13.6: a message that does not verify changes nothing)
        } catch is RelayError, is URLError, is VaultStateError {
            // A reply to the vault that the relay refused or could not take (a token refresh, a rekey's answer, a
            // handshake's fin). The message itself was handled; it is acked and never handled again. Letting it out
            // would end the collector, and without the ack the same message would fail again at every start.
        }
        // A rekey whose hs.fin never came ends at its HandshakeTTL by the vault's time (``pruneAwaiting(_:)``), written by
        // the save below: none is dropped by age at a restart (``restoreAwaiting()``).
        mem.withLock { pruneAwaiting(t) }
        #if DEBUG
        await beforeFinalSave?()
        #endif
        try save()
    }

    /// The unsolicited messages the device acts on itself (its pairing, its tokens, its keys): never held.
    static let handledByDevice: Set<String> = [
        "device.paired", typePairRejected, "relay.token.issued", "relay.token.refresh", "identity.rotate", typeHsFin, HsTypes.confirm,
    ]

    /// Whether the event [inner] is left unacked now (``holdEvents(_:)``): not one a call of this device is waiting for
    /// (``awaitEvent(of:timeout:match:)``: a flow begun before the app left the foreground must not time out), and at most
    /// ``maxHeldUnacked`` different ones, so that the relay's window of unacked messages is not filled; one held before is held
    /// again when it is redelivered. The rest are handed to the app, which keeps them in memory.
    func holdsEvent(_ inner: Inner) -> Bool {
        mem.withLock {
            guard let hold = memory.eventHold else { return false }
            guard hold(inner.type) else { return false }
            // What warns the member is always held, outside the cap and before any exemption: rare, and never to be lost with the
            // process. (No type is both this and awaited by a flow of the device.)
            if Self.alwaysHeld(inner.type) {
                memory.heldIDs.insert(inner.id)
                return true
            }
            if memory.awaited[inner.type, default: 0] > 0 { return false }
            if memory.heldIDs.contains(inner.id) { return true }
            guard memory.heldIDs.count < Self.maxHeldUnacked else { return false }
            memory.heldIDs.insert(inner.id)
            return true
        }
    }

    /// The events a hold always leaves unacked, whatever the cap: the clone and freeze alarm (§3.5.9), `sync.event` (its kind, the
    /// alarm among them, is known only once opened) and the connections' authentication results and keys.
    static func alwaysHeld(_ type: String) -> Bool {
        type == "credential.alarm" || type == "sync.event" || type.hasPrefix("connection.authenticate.")
    }

    /// The hold ended: the cap counts afresh at the next one.
    public func holdEnded() { mem.withLock { memory.heldIDs.removeAll() } }

    /// How many different events a hold leaves unacked: well within the relay's window of unacked messages (128, RELAY-PROTOCOL §6.4).
    static let maxHeldUnacked = 32

    /// Leaves unacked the unsolicited vault events [hold] says to hold (it is asked with the event's type, from any thread): the
    /// relay keeps them and delivers them again after its lease, so that a process that ends meanwhile loses none. For a
    /// call kept running in the background, which handles only its own and the lock's events. nil ends the hold.
    public func holdEvents(_ hold: (@Sendable (String) -> Bool)?) {
        mem.withLock {
            memory.eventHold = hold
            memory.heldIDs.removeAll()
        }
    }

    static func prune(_ m: inout [String: Int64], _ t: Date) {
        let cutoff = ms(t.addingTimeInterval(-seenRetention))
        m = m.filter { $0.value >= cutoff }
    }

    func process(_ m: RelayMessage, _ t: Date) async throws { // swiftlint:disable:this cyclomatic_complexity function_body_length
        guard let sender = m.senderKey else { return }
        let raw = m.payload
        let env = try Envelope.parse(raw)
        if env.mode == .sealed {
            if env.recipientKid == secrets.kem.publicKey.kid {
                try handleEnrolled(env, sender: sender, t)
            } else if let i = mem.withLock({ ini }), env.recipientKid == i.ephKid {
                try await handleResp(raw, sender: sender, t)
            }
            return
        }
        guard let v = mem.withLock({ st.vault }) else { return }
        // §6.3: only the vault's relay key sends to a device.
        guard Ed25519.equalPublic(sender, try Base64s.decodeStd(v.relayPk)) else { return }
        // (as vettid-android #350) Opened against the same time keys are destroyed by (``pruneTimeLocked(_:)``): a wall clock
        // ahead does not hide a retained epoch the vault's time still keeps. Before the vault's time is known in this process, a
        // message under a retained epoch hidden by this phone's clock alone is left for redelivery, never dropped.
        let (opened, hidden): ((inner: Inner, epoch: Epoch)?, Bool) = mem.withLock {
            let keyTime = pruneTimeLocked(t)
            let o = try? keyring.open(env, now: keyTime ?? t)
            return (o, o == nil && keyTime == nil && keyring.hiddenAt(env.recipientKid, now: t))
        }
        if hidden { throw LeaveUnacked("hidden by this phone's clock") }
        guard let (inner, ep) = opened else {
            let activated: Bool = try mem.withLock {
                pruneAwaiting(t)
                let match = awaiting.firstIndex { $0.resp.kids.recipient == env.recipientKid && $0.resp.kids.sender == env.senderKid }
                guard let i = match else {
                    return false
                }
                // CryptoError.early: a message of the new epoch ahead of its hs.fin (handle leaves it for redelivery).
                let fr = try awaiting[i].resp.handleFin(raw, collectSender: sender, now: t)
                noteKeyTimeLocked(fr.inner.ts) // its ts passed checkTime; the keys' clock only
                // A fin still owed follows its handshake's epoch into the rekey's.
                if let old = keyring.current()?.ctx {
                    for j in st.outbox.indices where st.outbox[j].epochIDs?.contains(old) == true {
                        if st.outbox[j].epochIDs?.contains(fr.epoch.ctx) != true { st.outbox[j].epochIDs?.append(fr.epoch.ctx) }
                    }
                }
                // §6.3.1 "Responder": activated at the verified hs.fin, hs.confirm queued in the same write.
                activateRekeyLocked(fr.epoch, t)
                // The vault's keys are confirmed again: the day-long warning's clock stops (§3.4.1).
                st.vault?.rekeyRefusedMs = nil
                awaiting.remove(at: i)
                return true
            }
            if activated { queueConfirmed(t) }
            return
        }
        resetRefusals() // the vault spoke to this device under its session
        // §6.3.1: any message but hs.fin tells which epoch the vault uses (a redelivered hs.fin of an active epoch opens here).
        if inner.type != Self.typeHsFin { noteConfirmed(ep, t, inner.ts) }
        if inner.type == Self.typeHsInit {
            try await handleRekey(raw, epoch: ep, sender: sender, t, inner: inner)
            return
        }
        // Not a request, so never answered; a device starts no rekey, so one confirms nothing here (§6.3.1).
        if inner.type == HsTypes.confirm { return }
        // A `vault.held` or `vault.locking` ends the opening whatever its name: the push snapshot's open part is erased before
        // anything else is done with the message, so before it is acked (IOS-PLAN §6.9, 0.1.98).
        if inner.re == nil { try vaultInvalidates(inner.type) }
        do {
            try inner.checkTime(now: t, durable: inner.exp == nil)
        } catch let e as CryptoError where e.kind == .time {
            // Dropped, as any message that fails a check. Said, so that a phone whose clock is wrong can be told, only when
            // the evidence points at the clock: a `ts` beyond the allowed skew in the future, or a durable message older
            // than any delivery delay explains. A plain expiry (a call signal or a ping collected late) is no evidence.
            let future = inner.ts.timeIntervalSince(t) > Inner.maxClockSkewFuture
            let tooOld = inner.exp == nil && t.timeIntervalSince(inner.ts) > Inner.maxDurableAge
            if future || tooOld { timeDropBroadcast.emit(inner.type) }
            throw e
        }
        // A call in the background holds the events of the app's lists, feed and warnings (``holdEvents(_:)``): left unacked, with
        // nothing of the message recorded or applied, for the relay's redelivery after its lease, once the app is back.
        if inner.re == nil, !Self.handledByDevice.contains(inner.type), holdsEvent(inner) {
            throw LeaveUnacked("held while a call keeps the collection in the background")
        }
        noteVaultTime(inner.ts)
        // An answer (also a cached one sent again, also one that comes after its wait ended) settles its request.
        if let re = inner.re { settled(re, at: inner.ts) }
        let firstTime: Bool = mem.withLock {
            guard st.seenInner[inner.id] == nil else { return false }
            st.seenInner[inner.id] = Self.ms(t)
            Self.prune(&st.seenInner, t)
            return true
        }
        guard firstTime else {
            // §8.2: the vault re-sends a cached response with its own id. A request sent again with the same id (a lost
            // answer's resend, §11.14.9) is still waiting for it, even when the first copy arrived after its wait ended.
            if let re = inner.re { mem.withLock { pending[re] }?.complete(inner) }
            return
        }
        // First seen (not a redelivery or a cached re-send): it may be the opening's first answer. (Placed after the dedupe for
        // clarity; before it would change nothing: a copy of an answer already told finds no opening, and one whose request no
        // longer waits is not counted, ``noteOpeningAnswer(_:_:)``.)
        if let re = inner.re { noteOpeningAnswer(re, inner.ts) }
        let body = VaultJSON.object(inner.body)
        switch inner.type {
        // §10.3 (0.10.3, 0.10.4): every device.paired carries the device's standing token; it replaces the token of
        // hs.resp before maintain() looks at it.
        case "device.paired":
            // (§6.7.1, 0.90.17) A transfer's `device.paired` without `transfer: true` and a valid `user_guid` is malformed:
            // the transfer is dropped before anything of it is stored or sent, and it is not handed on. A transfer is known by
            // its attested key too (set by every transfer's start), so an answer without the flag is caught as well.
            if mem.withLock({ st.deviceID == nil && (VaultJSON.bool(body, "transfer") == true || alt().transferAttestKeyID != nil) }),
               Self.transferUserGuid(body) == nil {
                dropTransferWithoutUserGuid()
                return
            }
            storeVaultToken(body)
            // §10.2 (0.87.0): device.features after each epoch it activates; the pairing's is this one.
            try? queueFeatures()
            // The first handshake's `device.paired` (pairing, enrollment, transfer): a fin still owed for it is of no use, and
            // its age must not later tell a paired device that the pairing failed.
            // Only the fins of the epoch it opened under: a retired epoch's message must not clear a newer handshake's fin.
            mem.withLock {
                if st.deviceID == nil { st.outbox.removeAll { $0.type == Self.typeHsFin && $0.epochIDs?.contains(ep.ctx) == true } }
            }
            // A transfer's `device.paired` is applied before the message is acked (VAULT-MESSAGING §11.14.10 rule 5: a paired
            // transfer completes at any later start): the event in memory is lost with the process, the state is not.
            if mem.withLock({ st.deviceID == nil && (VaultJSON.bool(body, "transfer") == true || alt().transferAttestKeyID != nil) }) {
                applyPaired(body)
            }
        // §6.7 (0.10.5): only a device still waiting for device.paired acts on it; a paired one drops it.
        case Self.typePairRejected:
            if mem.withLock({ isPaired }) { return }
            dropPairing()
        case "relay.token.issued": storeVaultToken(body)
        case "relay.token.refresh":
            if inner.re == nil {
                let tok = try mintForVault()
                let entry = try enqueueLocked(
                    id: nil, type: inner.type, body: Self.standing(tok), re: inner.id, status: Inner.statusOK, exp: nil, save: false
                )
                afterLock { [self] in _ = try? await deliverQueued(entry) }
            } else {
                storeVaultToken(body)
            }
        case "identity.rotate": try followRotation(body, at: inner.ts)
        default: break
        }
        if let re = inner.re {
            if inner.status != Inner.statusOK, inner.error?.code == Self.codeOwnerCheckRequired { ownerCheckBroadcast.emit(inner.type) }
            mem.withLock { pending[re] }?.complete(inner)
        } else {
            publishOnce(VaultMessage(inner: inner))
        }
        await maintain(t)
        // An `hs.resp` that may not have reached the relay goes again, after this handling's save (``resendResps()``).
        afterLock { [self] in await resendResps() }
    }

    /// `device.pair.rejected` (§6.7, 0.10.5): stop waiting, drop the handshake's epoch and the request token of its
    /// `hs.resp`. Nothing is sent back; a redelivery finds no epoch to open it and is dropped.
    func dropPairing() {
        mem.withLock {
            handshakeGeneration &+= 1 // an after-lock closure of the dropped handshake shows nothing
            sas = nil
            st.transferSas = nil
            sasRestored = false
            ini?.abort()
            ini = nil
            for a in awaiting { a.resp.abort() }
            awaiting.removeAll()
            unsavedResps.removeAll()
            keyring.destroy()
            keyring = Keyring()
            st.vault?.token = ""
            st.vault?.tokenExpMs = 0
            st.vault?.confirmed = nil
            st.vault?.confirmAtMs = nil
            // The fin of the handshake that is dropped is of no use to anyone.
            st.outbox.removeAll { $0.type == Self.typeHsFin }
            pairingHeldFin = nil
        }
        publishPairingHeld()
    }

    /// Answers a vault-initiated rekey (§6.5). The responder is persisted before `hs.resp` goes out: the vault switches
    /// to the new epoch on `hs.resp`, so a restart that lost it would leave this device unable to read anything.
    ///
    /// One `hs.resp` per `hs.init` (§6.3): the `hs.init`'s inner id is marked seen in the save that holds its responder, kept
    /// from the later of this phone's time and the `hs.init`'s `ts`, so that it outlives the `hs.init`'s own window. The mark
    /// is keyed on the inner id: it is inside the epoch's AEAD, and a vault that deposits the `hs.init` again (a new msg_id,
    /// §6.5; the relay's own redelivery of the same msg_id is dropped by `seen`) sends the same bytes, so the same id. A
    /// repeat makes no second responder (§6.5: acked and dropped); only while its `hs.resp` may not have reached the relay
    /// are the same bytes deposited again.
    func handleRekey(_ raw: [UInt8], epoch ep: Epoch, sender: [UInt8], _ t: Date, inner: Inner) async throws {
        let initID = inner.id
        let prepared: (Responder, VaultRecord)? = try mem.withLock {
            pruneAwaiting(t)
            if st.seenInner[initID] != nil {
                guard let a = awaiting.first(where: { $0.initID == initID }), a.respBytes != nil, let v = st.vault else { return nil }
                // Its deposit is on its way: whether a repeat is to be answered is known only once it ends (a first attempt
                // refused for good is answered afresh). Left for the relay's redelivery, not acked unanswered.
                if respsInFlight.contains(ObjectIdentifier(a.resp)) { throw LeaveUnacked("hs.resp in flight") }
                return (a.resp, v)
            }
            // §6.3.1: a rekey under the confirmed epoch while it is not current is accepted as if current.
            guard keyring.current() === ep || isConfirmedLocked(ep) else { return nil }
            let v = try requireVault()
            let pi: PendingInit
            do { pi = try PendingInit.openRekey(raw, current: ep, now: t) } catch let e as CryptoError {
                // Rotations that cannot be read: this device cannot follow the vault's keys (the day-long warning's clock).
                if e == .format("rotations") { startRekeyRefusedLocked(t) }
                throw e
            }
            noteKeyTimeLocked(pi.inner.ts) // its ts passed checkTime; the keys' clock only
            // §3.4.1 S8: the links of the rekey lead from the vault's stored ik (links already followed are skipped) to the
            // key it signs with; nothing moves unless the whole `hs.init` is accepted.
            var judged: LinkVerdict?
            var resolved: ResolvedLinks?
            var chainRefused = false
            let (resp, env): (Responder, [UInt8])
            do {
                (resp, env) = try pi.respond(ResponderConfig(
                    identity: secrets.identity, pinnedSuite: v.suite, policy: .vaultToDevice, collectSender: sender,
                    recordRelayKey: try Base64s.decodeStd(v.relayPk), knownInitiatorIk: try Base64s.decodeStd(v.ik), now: t,
                    features: DeviceFeatures.all,
                    rekeyChain: { links in
                        if links.isEmpty { return (try Base64s.decodeStd(v.ik), nil) }
                        do {
                            let verdict = try self.judgeLinksLocked(links, follow: true)
                            if let e = verdict.error { throw e }
                            guard let r = verdict.resolved else { throw CryptoError.protocolViolation("identity") }
                            // Links all followed before must lead up to the key held: another `from.ik` is refused.
                            if r.endsEarlier { throw CryptoError.protocolViolation("identity") }
                            (judged, resolved) = (verdict, r)
                            return (r.ik, r.kem)
                        } catch {
                            chainRefused = true
                            throw error
                        }
                    }
                ))
            } catch let e as CryptoError {
                refusedRekeyLocked(e, pi, chainRefused: chainRefused, movedKeys: resolved?.fresh.isEmpty == false, t)
                throw e
            }
            // Followed when answered (§3.4.1 "A device or agent and its vault's links"), in this write; the `hs.fin` applies
            // nothing more. What rule C found is kept with it.
            if let judged, let resolved {
                recordLinksLocked(judged)
                adoptVaultLinksLocked(resolved, at: pi.inner.ts, keeping: resp)
            }
            awaiting.append(Awaiting(resp: resp, createdMs: Self.ms(t), initID: initID, respBytes: env))
            unsavedResps.insert(ObjectIdentifier(resp))
            pruneAwaiting(t)
            st.seenInner[initID] = Self.ms(max(t, inner.ts))
            Self.prune(&st.seenInner, t)
            return (resp, v)
        }
        guard let (resp, v) = prepared else { return }
        // The responder is stored by the save that ends ``handleLocked(_:)``, before this deposit (``afterLock(_:)``).
        // Sent also while a lock is pending, ungated (as vettid-android sends it): a rekey the vault started and this phone
        // left unanswered holds every later one until it expires (VAULT-MESSAGING §6.5).
        afterLock { [self] in
            #if DEBUG
            await beforeRespDeposit?()
            #endif
            await depositResp(v, resp)
        }
    }

    /// Deposits [r]'s `hs.resp` bytes in one attempt the client does not send again once it may have reached the relay
    /// (``RelayClient/deposit(mailboxID:token:payload:resendAfterSent:)``), so that a refusal is the relay's word on it.
    /// Claimed under ``mem``: only while the bytes are kept (not yet accepted), never before a save holds the responder
    /// (§8.3), nor while another deposit of it runs; the first claim is its first attempt (``Awaiting/attempted``). Never
    /// called with ``lock`` held: its bookkeeping takes it.
    ///
    /// Accepted: the bytes are no longer kept, saved (a later redelivery of its `hs.init` is dropped). `quota_exceeded`: not
    /// a refusal of this `hs.resp` but a full mailbox; the device's re-send waits (``noteRespQuota(_:)``), then goes again,
    /// the same bytes. Any other failure (a lost answer, a retryable error, a stop, an answer that is no refusal): it may have
    /// arrived; the responder stays for its `hs.fin`, expires if none comes, and keeps the bytes for a re-send
    /// (``resendResps()``).
    ///
    /// Refused for good (a 4xx or 5xx that trying again will not cure): on the first attempt the vault never sees it, so the
    /// responder ends and so does its mark, and the `hs.init` may be answered afresh (that is no second `hs.resp`). On a
    /// re-send an earlier attempt's outcome was unknown, so the vault may hold that copy: the responder and the mark stay,
    /// and only the re-sending stops (saved; no second, different `hs.resp`; at worst the responder waits out
    /// ``handshakeTTL``). A responder restored from the file counts as attempted: its first deposit may have happened
    /// before the restart, so a refusal then leaves it until ``handshakeTTL`` too.
    ///
    /// An `hs.resp` being handed to the relay while the vault's `ik` moves is harmless: its answer is dropped with the move
    /// (``adoptVaultLinksLocked(_:keeping:)``), so its `hs.fin` finds nothing.
    func depositResp(_ v: VaultRecord, _ r: Responder, since mark: Int? = nil) async {
        let id = ObjectIdentifier(r)
        if Task.isCancelled { return }
        let claim: (bytes: [UInt8], first: Bool)? = mem.withLock {
            // [mark]: a stop since then claims nothing (so nothing is left attempted with nothing sent).
            if let mark, stops != mark { return nil }
            guard let i = awaiting.firstIndex(where: { $0.resp === r }), let b = awaiting[i].respBytes,
                  !unsavedResps.contains(id), respsInFlight.insert(id).inserted else { return nil }
            defer { awaiting[i].attempted = true }
            return (b, !awaiting[i].attempted)
        }
        guard let (bytes, first) = claim else { return }
        defer { mem.withLock { _ = respsInFlight.remove(id) } }
        do {
            try await depositToVault(v, bytes, resendAfterSent: false)
            try? await withLockSaving { updateAwaiting(r) { $0.respBytes = nil } }
        } catch let e as RelayError where e.code == RelayError.quotaExceeded {
            mem.withLock { updateAwaiting(r) { noteRespQuota(&$0) } }
        } catch let e as RelayError where e.status >= 400 && !e.retryable {
            try? await withLockSaving {
                guard first else { return updateAwaiting(r) { $0.respBytes = nil } }
                let mark = awaiting.first { $0.resp === r }?.initID
                awaiting.removeAll { $0.resp === r }
                r.abort()
                if let mark { st.seenInner[mark] = nil }
            }
        } catch {}
    }

    /// Re-deposits, by itself, every `hs.resp` whose deposit may not have reached the relay (``Awaiting/respBytes`` kept: a
    /// retryable failure or a lost answer, a stop before the deposit), the same bytes, as an outbox would: at each
    /// collection start and after each handled message. Not one waiting out a `quota_exceeded`, nor one past
    /// ``handshakeTTL``, nor one a save does not hold yet (``depositResp(_:_:)``). With no inbound traffic and no
    /// collection start nothing is re-sent: the vault then sends nothing either, and its rekey ends at its bound, as one
    /// this device never answered. [mark] (``stopMark``): a stop since then, or a cancelled task, sends nothing more.
    func resendResps(since mark: Int? = nil) async {
        let due: ([Responder], VaultRecord?) = mem.withLock {
            // Past HandshakeTTL by the vault's time (``pruneTimeLocked(_:)``), not this phone's clock alone.
            let cutoff = pruneTimeLocked(now()).map { Self.ms($0.addingTimeInterval(-Self.handshakeTTL)) } ?? Int64.min
            let up = cfg.uptime()
            let list = awaiting.filter { $0.respBytes != nil && $0.createdMs >= cutoff && up >= $0.quotaUntil }.map(\.resp)
            return (list, st.vault)
        }
        guard let v = due.1 else { return }
        for r in due.0 { await depositResp(v, r, since: mark) }
    }

    /// Changes the awaiting rekey of [r] in place. Callers hold ``mem``.
    private func updateAwaiting(_ r: Responder, _ change: (inout Awaiting) -> Void) {
        guard let i = awaiting.firstIndex(where: { $0.resp === r }) else { return }
        change(&awaiting[i])
    }

    /// An `hs.resp`'s re-send after a `quota_exceeded` waits: from a minute, doubling to an hour (RELAY-PROTOCOL §7.1;
    /// VAULT-MESSAGING §8.6 for a device). Memory only.
    private func noteRespQuota(_ a: inout Awaiting) {
        a.quotaBackoff = min(max(a.quotaBackoff * 2, Self.respQuotaFirst), Self.respQuotaMax)
        a.quotaUntil = cfg.uptime() + a.quotaBackoff
    }

    static let respQuotaFirst: TimeInterval = 60
    static let respQuotaMax: TimeInterval = 3600

    // MARK: - Tokens (§7)

    /// A standing token for the vault (sub = the vault's relay key), 30 days.
    func mintForVault() throws -> String {
        let (pk, url): ([UInt8], String) = try mem.withLock { (try Base64s.decodeStd(try requireVault().relayPk), st.relayURL) }
        let ttl = DepositTokens.standingTTL
        let tok = try own.mintToken(sender: RelayAuth.encodeKey(pk), audience: url, ttl: ttl)
        mem.withLock { st.issuedExpMs = Self.ms(now().addingTimeInterval(ttl - 60)) }
        return tok
    }

    /// Checks a token the vault issued to this device; returns its expiry. Callers hold ``mem``.
    func heldFromVault(_ tok: String) -> Date? {
        guard let v = st.vault, let pk = try? Base64s.decodeStd(v.relayPk), let c = try? DepositTokens.verify(tok, issuer: pk) else {
            return nil
        }
        guard c.iss == v.mailbox, c.sub == RelayAuth.encodeKey(secrets.relay.publicKey) else { return nil }
        return c.exp
    }

    func storeVaultToken(_ o: JsonObject) {
        guard let tok = VaultJSON.string(o, "token") else { return }
        if let kind = VaultJSON.string(o, "kind"), kind != "standing" { return }
        mem.withLock {
            guard st.vault != nil, let exp = heldFromVault(tok) else { return }
            if Self.ms(exp) > st.vault?.tokenExpMs ?? 0 {
                st.vault?.token = tok
                st.vault?.tokenExpMs = Self.ms(exp)
                // Entries held for a spent token go under the new one, now rather than at the next start (§8.6).
                if st.outbox.contains(where: { $0.quotaToken != nil }) {
                    // In a task of its own: a whole flush does not hold up this message's handling and its ack.
                    afterLock { [weak self] in Task { await self?.gatedFlush() } }
                }
            }
        }
    }

    /// An `identity.rotate` (§3.4): its `rotations` (the links before `rotation`, S8; an empty list reads as absent) and
    /// `rotation` are resolved as a rekey's links are, from the stored ik. The last of `rotations` must be `rotation`
    /// itself, else it is refused and nothing moves.
    func followRotation(_ o: JsonObject, at ts: Date = Date()) throws {
        let r = try Rotation.parse(try o.obj("rotation"))
        var chain = [r]
        if let arr = try o.optArray("rotations"), !arr.isEmpty {
            guard arr.count <= 32 else { throw CryptoError.format("rotations") }
            chain = try arr.map { try Rotation.parse(try $0.asObject()) }
            guard chain.last?.marshal() == r.marshal() else { throw CryptoError.format("rotations") }
        }
        try mem.withLock {
            guard st.vault != nil else { return }
            // Rule C first, over every link that verifies; the seen links and a conflict are kept whatever comes of the notice.
            let verdict = try judgeLinksLocked(chain, follow: true)
            recordLinksLocked(verdict)
            if let e = verdict.error { throw e }
            // A notice whose links were all followed and end at an earlier key is a late copy: ignored, nothing moves.
            guard let r = verdict.resolved, !r.endsEarlier else { return }
            adoptVaultLinksLocked(r, at: ts)
        }
    }

    static func standing(_ tok: String) -> [UInt8] { JsonBuilder().string("kind", "standing").string("token", tok).bytes() }

    /// Refreshes tokens in both directions (§7.2).
    func maintain(_ t: Date) async {
        let (vault, hasEpoch, issuedExp) = mem.withLock { (st.vault, keyring.current() != nil, st.issuedExpMs) }
        guard let v = vault, hasEpoch else { return }
        do {
            if issuedExp != 0, Double(issuedExp) / 1000 - t.timeIntervalSince1970 < Self.issueBefore {
                let tok = try mintForVault()
                let e = try enqueueLocked(
                    id: nil, type: "relay.token.issued", body: Self.standing(tok), re: nil, status: nil, exp: nil, save: false
                )
                afterLock { [self] in _ = try? await deliverQueued(e) }
            }
            let exp = Double(v.tokenExpMs) / 1000
            // Not a second one while the device's own is still in the outbox (held by the lock gate, or a quota): they would all
            // go at once.
            let owed = mem.withLock { st.outbox.contains { $0.type == Self.typeTokenRefresh && $0.re == nil } }
            if !owed, exp - t.timeIntervalSince1970 < Self.refreshBefore, t.timeIntervalSince1970 < exp {
                let e = try enqueueLocked(
                    id: nil, type: "relay.token.refresh", body: VaultJSON.empty, re: nil, status: nil, exp: nil, save: false
                )
                afterLock { [self] in _ = try? await deliverQueued(e) }
            }
        } catch {
            // retried at the next message
        }
        tickConfirmLocked(t, save: false)
    }
}
