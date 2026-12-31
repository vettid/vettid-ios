import Foundation
import VettIDAltChan
import VettIDCrypto
import VettIDRelay

/// A scanned or pasted code is not a direct-transfer code (§6.7.1: a pairing QR of kind `p`, bundle kind `app`), or has
/// expired. Mirrors vettid-android `NotATransferCodeException`.
public struct NotATransferCode: Error, Equatable, Sendable, CustomStringConvertible {
    public let expired: Bool

    public init(expired: Bool = false) {
        self.expired = expired
    }

    public var description: String { expired ? "vault client: the transfer code has expired" : "vault client: not a transfer code" }
}

// A direct transfer, the new app's side (VAULT-MESSAGING §6.7.1). Mirrors vettid-android `VaultDevice.startTransfer`,
// `awaitTransfer` and `abandonTransfer`.
extension VaultDevice {
    /// What the new phone decides from the bundle before its `hs.init` is built: its [capabilities] (empty when it has
    /// none) and [timeScale] (1 when it has none). Returns the new phone key's secret of epoch 1 for release R's `hs.init`
    /// (32 bytes; zeroed once the `hs.init` is sealed), or nil for the earlier one. It may throw, and then nothing is sent:
    /// a bundle whose release or time scale this build does not accept (IOS-PLAN ID8; STAGING-TIME-SCALE §4 item 4) is
    /// refused here, before the secret is asked for.
    public typealias TransferSecretFor = @Sendable (_ capabilities: [String], _ timeScale: UInt64) async throws -> [UInt8]?

    // swiftlint:disable function_body_length
    /// Starts a direct transfer to this phone from the old app's QR or link (§6.7.1), as vettid-vault's `PairAttested`:
    /// fetches the claim from the link's relay, checks it against the QR, pins the vault from the bundle and sends `hs.init`
    /// (purpose app, ctx = the bundle's invite id) with the device attestation over the §11.7 challenge (the `hs.init` id,
    /// an empty vault id and its `ts`), the app key, and release R's unlock secret. The vault answers with `hs.resp` at
    /// once; this device sends `hs.fin`, and the SAS appears in ``pairingSas``. Returns when `hs.init` is sent. Honours
    /// task cancellation: the claim's fetch and the deposit are cancelled with the task.
    public func startTransfer(link: String, attester: any Attester, unlockSecretFor: TransferSecretFor) async throws {
        let q: InviteQr
        do {
            q = try InviteQr.parseLink(link)
        } catch {
            throw NotATransferCode()
        }
        guard q.kind == .app else { throw NotATransferCode() }
        guard now() < Date(timeIntervalSince1970: TimeInterval(q.exp)) else { throw NotATransferCode(expired: true) }
        let blob = try await relayFor(q.relay).getClaim(q.claimID)
        try Task.checkCancellation()
        let (prepared, attest): (PreparedInit, DeviceAttest) = try await lock.withLock {
            guard mem.withLock({ st.deviceID == nil }) else { throw VaultStateError(message: "already paired with a vault") }
            let t = now()
            let b: InviteBundle
            do {
                b = try InviteBundle.open(blob, qr: q, now: t)
            } catch let e as CryptoError where e.kind == .time {
                throw NotATransferCode(expired: true)
            }
            guard b.kind == .app else { throw NotATransferCode() }
            var unlockSecret = try await unlockSecretFor(b.capabilities ?? [], b.timeScaleOrReal)
            defer { if unlockSecret != nil { Bytes.wipe(&unlockSecret!) } }
            mem.withLock {
                setVault(b.vault)
                st.vaultID = nil
                sas = nil
                st.transferSas = nil
                sasRestored = false
            }
            let at = Date(timeIntervalSince1970: Double(Self.ms(t)) / 1000)
            let id = Ulid.new(at)
            // A second code scanned while a transfer is open: the key the first one attested can no longer be bound.
            if let old = mem.withLock({ alt().transferAttestKeyID }) { try? attester.discard(keyID: old) }
            var attestedKey: [UInt8]?
            do {
                let challenge = try AltChannel.devattChallenge(requestID: id, vaultID: "", ts: Timestamps.formatMillis(at))
                let attest = try attester.attest(challenge)
                attestedKey = attest.iosKeyID
                // A new attestation is a new key (§11.7.1).
                let profile = JsonBuilder().string("name", mem.withLock { st.name }).bytes()
                mem.withLock {
                    st.signerSeen = false
                    st.transferNoUserGuid = nil
                    var a = alt()
                    a.transferAttestKeyID = attest.iosKeyID
                    setAlt(a)
                }
                // §6.2, §6.7.1 (0.15.0): a transfer's hs.init carries the new app's app key.
                let p = try prepareInit(
                    purpose: .app, ctx: b.inviteID, depositToken: b.token, profile: profile, at: at, deviceAttest: attest, id: id,
                    apiKey: secrets.apiKey, unlockSecret: unlockSecret
                )
                try save()
                return (p, attest)
            } catch {
                // Nothing was sent, and what this call pinned and attested is its own whatever handshake is in flight; it is
                // dropped on every path, also when the attestation itself failed.
                discardFailedTransfer(attestedKey, attester, handshake: nil, alwaysOurs: true)
                throw error
            }
        }
        // The deposit is made outside the lock; a refusal drops the handshake and the attested key as before.
        do {
            try await sendInit(prepared)
        } catch {
            // Saved under the lock, as ``abandonTransfer()`` does: a kill after a refused deposit finds no pinned vault
            // without a device id and no attest key id that no vault binds.
            try? await lock.withLock { discardFailedTransfer(attest.iosKeyID, attester, handshake: prepared.initiator) }
            throw error
        }
    }

    // swiftlint:enable function_body_length

    /// The `hs.init` could not be sent: the key it attested is bound by no vault (IOS-PLAN §6.2), and the handshake and the
    /// pinned vault go with it.
    /// Callers hold ``lock``. A newer transfer that replaced this one, or one that paired meanwhile, is left alone.
    private func discardFailedTransfer(
        _ keyID: [UInt8]?, _ attester: any Attester, handshake: Initiator?, alwaysOurs: Bool = false
    ) {
        // Ours when the handshake in flight is this one's, or none is and none was answered (it was dropped), whatever the key
        // ids say (they may both be absent). [alwaysOurs]: the caller is inside the call that pinned and attested, under the lock.
        let ours: Bool = mem.withLock {
            alwaysOurs || (st.deviceID == nil && alt().transferAttestKeyID == keyID
                && (ini === handshake || (ini == nil && answeredInit == nil)))
        }
        guard ours else { return }
        if let key = keyID { try? attester.discard(keyID: key) }
        dropPairing()
        mem.withLock {
            st.vault = nil
            var a = alt()
            a.transferAttestKeyID = nil
            setAlt(a)
        }
        try? save()
    }

    /// The SAS of the pairing handshake, once the vault's `hs.resp` checked out (§6.3): at once when it is there, else when
    /// it arrives. **Honours task cancellation** (``CancellationError``); the caller bounds the wait (60 s, §6.7.1 step 2).
    public func awaitPairingSas() async throws -> String {
        let stream = sasBroadcast.stream()
        if let s = pairingSas { return s }
        if mem.withLock({ finFailed }) { throw PairingNotCompleted() }
        for await s in stream {
            // The empty text says the fin failed (``notifyFinFailed(ifOwed:)``).
            if s.isEmpty { throw PairingNotCompleted() }
            return s
        }
        throw CancellationError()
    }

    /// The comparison code of the transfer to this phone once shown (its `hs.fin` went out), or, after a restart, as saved
    /// with its handshake (the `hs.fin` is out or in the outbox; ``pairingSas`` is gone then); nil before, and once the
    /// handshake is dropped or the move done.
    public var transferSas: String? {
        mem.withLock { st.transferSas == nil ? nil : (sas ?? (sasRestored ? st.transferSas : nil)) }
    }

    /// The transfer's handshake was answered and its comparison code saved: its `hs.fin` is out or owed, so the vault may
    /// approve it (``transferSas`` may still be nil while the fin's first deposit runs).
    public var holdsTransferSas: Bool { mem.withLock { st.transferSas != nil } }

    /// A pairing handshake's `hs.init` waits for the vault's `hs.resp` in this process (its state is in memory only: a
    /// restart ends it, and no `hs.fin` can follow).
    public var awaitsPairingResp: Bool { mem.withLock { ini != nil } }

    /// (§6.7.1) A transfer's `device.paired` came without a valid `user_guid` and was dropped unapplied
    /// (``dropTransferWithoutUserGuid()``); kept until the transfer is abandoned or a new one starts.
    public var droppedWithoutUserGuid: Bool { mem.withLock { st.transferNoUserGuid == true } }

    /// The `user_guid` of a transfer's `device.paired` that was applied and whose take-over is not completed.
    public var transferUserGuid: String? { mem.withLock { st.transferUserGuid } }

    /// The take-over is completed: the kept `user_guid` goes.
    public func transferCompleted() async throws {
        try await lock.withLock {
            mem.withLock {
                st.transferUserGuid = nil
                st.transferSas = nil
            }
            try save()
        }
    }

    /// (§6.7.1, 0.90.17) A transfer's `device.paired` without `transfer: true` and a valid `user_guid`: the handshake goes
    /// (``dropPairing()``), nothing of the answer is applied, and the transfer's wait ends with ``TransferWithoutUserGuid``
    /// (also one that starts later, until the transfer is abandoned or a new one starts). Callers hold ``lock`` and save.
    func dropTransferWithoutUserGuid() {
        dropPairing()
        let waiters: [OneShot<Bool>] = mem.withLock {
            st.transferNoUserGuid = true
            defer { inboxWaiters.removeAll() }
            return inboxWaiters
        }
        for w in waiters { w.complete(true) }
    }

    /// Waits for the transfer's `device.paired` (the old app's approval completes the transfer, §6.7.1) or
    /// `device.pair.rejected` (``PairingRejected``). Returns the member's `user_guid` from it, which this phone's unlocks
    /// need; one without a valid `user_guid` was dropped as it was handled (``TransferWithoutUserGuid``).
    public func awaitTransfer(timeout: TimeInterval) async throws -> String? {
        try await awaitPaired(timeout: timeout)
    }

    /// Drops a transfer this device started and has not completed (left the screen, timed out): the handshake, the pinned
    /// vault and the attested key's record. The key itself is the caller's to discard (``AltState/transferAttestKeyID``,
    /// read before this).
    /// False, and nothing dropped, when the transfer is paired: the pending epoch-1 secret is then this phone's.
    @discardableResult
    public func abandonTransfer() async throws -> Bool {
        try await lock.withLock {
            let changed: Bool = mem.withLock { st.deviceID == nil }
            guard changed else { return false }
            dropPairing()
            mem.withLock {
                st.vault = nil
                st.transferNoUserGuid = nil
                sas = nil
                var a = alt()
                a.transferAttestKeyID = nil
                setAlt(a)
            }
            try save()
            return true
        }
    }

    // MARK: - The old app: the renewal of its standing token (§11.14.10)

    /// Renews the standing token this device issued to the vault for its own mailbox: a fresh 30-day token in
    /// `relay.token.issued{kind: "standing"}`, deposited to the vault's mailbox, returning once the relay answered `201`.
    /// The previous token's `jti` is not denylisted. Throws when the renewal could not be deposited (the caller goes on).
    public func renewStandingToken() async throws {
        // (ANDROID-PLAN "While pending") Asked before anything is minted: a held renewal leaves the token's recorded expiry
        // (`issuedExpMs`) as it was.
        guard await requestMayGo("relay.token.issued") else { throw OutboxHeld() }
        // Sealed and saved under the lock, deposited after it.
        let entry = try await lock.withLock {
            let tok = try mintForVault()
            return try enqueueLocked(id: nil, type: "relay.token.issued", body: Self.standing(tok), re: nil, status: nil, exp: nil)
        }
        // A renewal that failed is not kept for a later flush: it would go out after the approval, whose token it is not.
        try await deliver(entry, keepOnFailure: false)
    }

    // MARK: - The new app: the collects before the drop (§11.14.10 rule 5)

    /// The relay's limits from a registration of the mailbox again (idempotent, RELAY-PROTOCOL §6.1); its visibility
    /// timeout is kept with the state (``storedRelayVisibility``).
    func registered() async throws -> RelayLimits {
        let limits = try await own.register().limits
        let changed: Bool = mem.withLock {
            defer { st.relayVisibilitySeconds = limits.visibilityTimeoutSeconds }
            return st.relayVisibilitySeconds != limits.visibilityTimeoutSeconds
        }
        if changed { _ = try? await lock.withLock { try save() } }
        return limits
    }

    /// The visibility timeout the mailbox's last registration gave, if one was kept (seconds).
    public var storedRelayVisibility: TimeInterval? { mem.withLock { st.relayVisibilitySeconds.map { TimeInterval($0) } } }

    /// A round of the collector began ([out]) or ended (``collectRequestSince``); its request's send time comes when it
    /// goes out (``collectorSent(of:)``). [round]: the collection's (``start()``); a stopped one's last request ending
    /// late leaves a newer one's alone.
    func collectorRequest(_ out: Bool, of round: Int) {
        mem.withLock {
            guard round == collectRound else { return }
            let none: CollectSent? = nil
            if !out, collectSince != nil { collectLastEnded = cfg.uptime() }
            collectSince = out ? (at: Date(), sent: none) : nil
            collectStreaming = false
        }
    }

    /// When the collector's last request went out (uptime), kept after it ended: a request that ended on a wake, before
    /// anything saw the freeze, was still in flight when it began. Over a WebSocket (``MailboxCollector/Mode/webSocket``)
    /// it is when the stream opened or last pushed a message, which is leased as it is pushed.
    public var collectLastSentUptime: TimeInterval? { lastCollectorSent?.at }

    /// The collector's last send (``collectLastSentUptime``) and the time after it the relay may still hand out what it
    /// leases (a long poll's `wait`; 0 for a push over the stream).
    public var lastCollectorSent: CollectSent? { mem.withLock { collectLastSent } }

    /// When the collector's last request ended (uptime; a stop counts), nil if none has: with ``lastCollectorSent`` it tells
    /// whether that request was still out at a given time.
    public var lastCollectorEnded: TimeInterval? { mem.withLock { collectLastEnded } }

    /// The `wait` of the collector's long polls: the relay may answer one, and lease what it hands out, that long after
    /// it went (each send carries its own: ``lastCollectorSent``).
    public var collectorWait: TimeInterval { cfg.pollWait }

    /// When the collector's request out now went, on the monotonic uptime (``DeviceConfig/uptime``); nil while none is out.
    public var collectRequestUptime: TimeInterval? { collectRequestSent?.at }

    /// The collector's request out now: its last send, and the time after it the relay may still hand out what it leases;
    /// for an open stream, now (it may push, and lease, at any time).
    public var collectRequestSent: CollectSent? {
        let now = cfg.uptime()
        return mem.withLock { collectStreaming ? (now, 0) : collectSince?.sent }
    }

    /// The collector's requests that were cut, so that what the relay handed them may stay leased (RELAY-PROTOCOL §6.3),
    /// and when the last of them went out (uptime): a round that failed on a transport loss, a 5xx, or an answer it could
    /// not read or handle, and a request out when the collection stopped. A relay's 4xx handed nothing out.
    public var collectorCuts: (count: Int, sent: CollectSent?) { mem.withLock { collectCuts } }

    /// When the latest of ``collectorCuts`` was noticed (uptime).
    public var collectorCutNoticed: TimeInterval? { mem.withLock { collectCutNoticed } }

    /// A round of the collector failed with [e] (``collectorCuts``); [handed]: it had been handed messages, which may stay
    /// leased whatever the error (an ack refused mid-batch leaves the rest unhandled); [round]: the collection's. A stopped
    /// one's late failure counts nothing: ``stop()`` counted its request out.
    func collectorFailed(_ e: Error, handed: Bool = false, of round: Int) {
        let lost: Bool = switch e {
        case let r as RelayError: r.status >= 500 || r.status < 400
        case is CancellationError: false
        default: true
        }
        guard handed || lost else { return }
        let now = cfg.uptime()
        mem.withLock {
            guard round == collectRound else { return }
            // A stream's cut counts from now: it may have pushed, and leased, up to it.
            collectCuts = (collectCuts.count + 1, collectStreaming ? (now, 0) : collectSince?.sent)
            collectCutNoticed = now
            collectUnsure = now
        }
    }

    /// Halted (``halt()``) or forgotten (``forget()``): a device that writes nothing any more, not one to use again.
    public var ended: Bool { mem.withLock { halted || forgotten } }

    /// One collect of this device's mailbox (a long poll of [wait] seconds, `max` at its cap, RELAY-PROTOCOL §6.3), bounded
    /// by [timeout] seconds in all, its transport retries included ([attempts]: nil for the relay client's own): each
    /// message is handled as the collector handles it and acked. A `device.paired{transfer}` it brings is then found by
    /// ``awaitTransfer(timeout:)``. Throws when the collect fails or times out; a task that is cancelled stops it.
    public func collectOnce(
        timeout: TimeInterval = 30, wait: TimeInterval = 0, attempts: Int? = nil,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        sent: (@Sendable () -> Void)? = nil, fresh: Bool = false
    ) async throws {
        let own = own
        let messages: [RelayMessage] = try await withThrowingTaskGroup(of: [RelayMessage]?.self) { group in
            group.addTask { try await own.collect(wait: wait, max: RelayClient.maxCollect, attempts: attempts, sent: sent, fresh: fresh) }
            group.addTask {
                try await sleep(.seconds(timeout))
                return nil
            }
            defer { group.cancelAll() }
            guard let first = try await group.next(), let found = first else {
                throw VaultStateError(message: "no collect within \(Int(timeout)) s")
            }
            return found
        }
        for m in messages {
            do {
                try await handle(m)
            } catch is LeaveUnacked {
                continue
            }
            try? await own.ack(m.msgID)
        }
    }
}
