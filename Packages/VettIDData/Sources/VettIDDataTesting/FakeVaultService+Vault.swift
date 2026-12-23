#if DEBUG
import Foundation
import VettIDCrypto
import VettIDRelay
import VettIDTesting

// Fixtures (JSON bodies of the fake vault) stay on one line each.
// swiftlint:disable line_length

// The two relays and the vault behind its mailbox: `vault.enrolled`, the first handshake and `device.paired`
// (VAULT-MESSAGING §11.3, §6.3), then the requests of enrollment in the session (§3.5.7).
extension FakeVaultService {
    /// How long an empty collect waits for a message before it answers (a long poll, briefly).
    static let collectHold: TimeInterval = 0.05

    var vaultMailbox: String { Mailbox.id(relayKey.publicKey) }

    func message(_ payload: [UInt8]) -> RelayMessage {
        RelayMessage(msgID: Ulid.new(), depositedAt: "", sender: RelayAuth.encodeKey(relayKey.publicKey), jti: nil, payload: payload)
    }

    /// Queues [payload] for the device's mailbox. Callers hold ``cond``.
    func queue(_ payload: [UInt8]) {
        queued.append(message(payload))
        cond.broadcast()
    }

    /// vault.enrolled (§11.3), sealed to the device's KEM key, with its first standing token. Its "attestation" is the
    /// request's [nonce] itself (``TestVaultPhone``'s check compares the two, as the Nitro document's nonce is checked).
    /// Callers hold ``cond``.
    func queueEnrolled(_ deviceKem: KemPublicKey, _ addr: RelayAddr, nonce: [UInt8]) throws {
        let vaultRelay = JsonBuilder().string("url", self.vaultRelay.baseURL).string("mailbox", vaultMailbox).base64("pk", relayKey.publicKey).build()
        let bundle = JsonBuilder().uint("v", 1).uint("suite", 2).base64("ik", ik.publicKey).base64("kem", kem.publicKey.bytes).raw("relay", vaultRelay).bytes()
        let body = JsonBuilder().string("vault_id", vaultID).base64("vault_bundle", bundle).string("token", try token(addr)).uint("state_seq", 2).base64("attestation", nonce).bytes()
        let inner = Inner(id: Ulid.new(), type: "vault.enrolled", ts: Date(), body: body)
        queue(try Envelope.sealSealed(deviceKem, senderKid: Kid.anonymous, padded: try Inner.encode(inner, .sealed)).0)
    }

    func token(_ addr: RelayAddr, ttl: TimeInterval = DepositTokens.standingTTL) throws -> String {
        try DepositTokens.mintStanding(relayKey, sender: RelayAuth.encodeKey(addr.pk), audience: addr.url, now: Date(), ttl: ttl)
    }

    // MARK: - The device's relay

    func answerRelay(_ r: FakeHTTPServer.Request) -> FakeHTTPServer.Answer {
        if r.path == "/v1/register" {
            if locked({ transfer.registerRefused }) { return .json(503, #"{"code":"unavailable","message":""}"#) }
            if let gate = locked({ registerGateValue }) { return .held(gate, registerAnswer) }
            return registerAnswer
        }
        if r.path == "/v1/mailbox", r.method == "DELETE", let gate = locked({ transfer.collectGate }), locked({ transfer.opensAtDelete }) {
            // The mailbox goes (a wipe): the long poll held out answers now, and is handled before the delete's answer.
            gate.open()
            Thread.sleep(forTimeInterval: 0.3)
            return .empty(204)
        }
        if r.path == "/v1/mailbox", r.method == "GET" {
            // A collect of a process that ended takes nothing and uses up no scripted failure meant for the next process.
            if endedProcess(r) { return .json(200, #"{"messages":[]}"#) }
            return collectFault() ?? collect(r)
        }
        if r.path.hasPrefix("/v1/blob/") { return deviceBlob(r) }
        if r.path.hasPrefix("/v1/mailbox/"), r.method == "DELETE" {
            locked { acked(String(r.path.dropFirst("/v1/mailbox/".count))) }
            return .empty(204)
        }
        return .json(404, #"{"code":"not_found","message":""}"#)
    }

    /// Holds each answer of `POST /api/vault/enroll/redeem` (as it is when asked) until ``releaseRedeems()``.
    public func holdRedeems() { locked { redeemGateValue = FakeHTTPServer.Gate() } }

    /// The redeem answers held now.
    public var heldRedeems: Int { locked { redeemGateValue?.waiting ?? 0 } }

    /// Lets the held redeem answers through, and every later one at once.
    public func releaseRedeems() {
        let gate: FakeHTTPServer.Gate? = locked {
            defer { redeemGateValue = nil }
            return redeemGateValue
        }
        gate?.open()
    }

    /// The next [count] descriptor fetches answer `503 release_starting` (the routed release starts, §11.10.5).
    public func enclaveStarting(_ count: Int) {
        locked { enclaveRefusals += Array(repeating: (503, #"{"error":"release_starting","retry_after":1}"#), count: count) }
    }

    /// A refused descriptor fetch's answer.
    static func answer(_ refusal: (status: Int, body: String)) -> FakeHTTPServer.Answer { .json(refusal.status, refusal.body) }

    /// Holds each answer of `GET /api/vault/enclave` (as it is when asked) until ``releaseEnclaveReads()``.
    public func holdEnclaveReads() { locked { enclaveGateValue = FakeHTTPServer.Gate() } }

    /// The `GET /api/vault/enclave` answers held now.
    public var heldEnclaveReads: Int { locked { enclaveGateValue?.waiting ?? 0 } }

    /// Lets the held answers of `GET /api/vault/enclave` through, and every later one at once.
    public func releaseEnclaveReads() {
        let gate: FakeHTTPServer.Gate? = locked {
            defer { enclaveGateValue = nil }
            return enclaveGateValue
        }
        gate?.open()
    }

    /// Holds the device relay's `register` (a new device being made while a session opens) until ``releaseRegisters()``.
    public func holdRegisters() { locked { registerGateValue = FakeHTTPServer.Gate() } }

    /// The `register` requests held now.
    public var heldRegisters: Int { locked { registerGateValue?.waiting ?? 0 } }

    public func releaseRegisters() {
        locked {
            registerGateValue?.open()
            registerGateValue = nil
        }
    }

    private var registerAnswer: FakeHTTPServer.Answer {
        .json(201, #"{"mailbox_id":"x","limits":{"max_payload_bytes":262144,"message_ttl_seconds":1,"visibility_timeout_seconds":\#(locked { transfer.visibility }),"max_token_lifetime_seconds":1,"open_token_max_lifetime_seconds":\#(Self.relayInviteLimit),"max_claim_bytes":65536,"claim_ttl_seconds":\#(Self.relayInviteLimit)}}"#)
    }

    /// The answer a test asked for in place of the next collect's: the mailbox gone, a failure (503), a refusal (429).
    private func collectFault() -> FakeHTTPServer.Answer? {
        if locked({ transfer.collectRefused }) { return .json(403, #"{"code":"mailbox_unknown","message":""}"#) }
        return locked {
            if transfer.collectFailures > 0 {
                transfer.collectFailures -= 1
                return .json(503, #"{"code":"unavailable","message":""}"#)
            }
            if transfer.collectForbids > 0 {
                transfer.collectForbids -= 1
                return .json(403, #"{"code":"forbidden","message":""}"#)
            }
            if transfer.collectRefusals > 0 {
                transfer.collectRefusals -= 1
                return .json(429, #"{"code":"rate_limited","message":""}"#, headers: ["Retry-After": "7"])
            }
            return nil
        }
    }

    private func processOf(_ r: FakeHTTPServer.Request) -> Int? { r.header(Self.processHeader).flatMap(Int.init) }

    private func endedProcess(_ r: FakeHTTPServer.Request) -> Bool {
        locked { transfer.fencedProcesses.contains(processOf(r) ?? 0) }
    }

    /// One collect: the queued messages, waiting briefly while there are none.
    private func collect(_ r: FakeHTTPServer.Request) -> FakeHTTPServer.Answer {
        cond.lock()
        defer { cond.unlock() }
        transfer.collectSeq += 1
        let id = transfer.collectSeq
        transfer.collecting.insert(id)
        defer { transfer.collecting.remove(id) }
        // A long poll held out (``holdsLongPollsOfWait``) is answered, empty, when the hold is cleared: on a queue of its own, as
        // every held answer is, not on the thread that serves the fake's other requests.
        if let w = transfer.longPollHeldWait, let gate = transfer.longPollGate, r.query?.contains("wait=\(w)&") == true {
            return .held(gate, .json(200, #"{"messages":[]}"#))
        }
        // A `wait=0` collect answers at once, as the relay does: only a long poll waits for what comes.
        let deadline = Date().addingTimeInterval(r.query?.hasPrefix("wait=0&") == true ? 0 : Self.collectHold)
        requeueEndedLeases()
        while queued.isEmpty || holdMessagesValue, cond.wait(until: deadline) {}
        // While answers are held for one `wait` (``holdsCollectAnswersOfWait``), only the collects of that wait take messages.
        let only = transfer.collectGate != nil ? transfer.collectGateWait : transfer.onlyWait
        let other = only.map { r.query?.contains("wait=\($0)&") != true } ?? false
        // A process that ended while the collect was held takes nothing either.
        if holdMessagesValue || other || transfer.fencedProcesses.contains(processOf(r) ?? 0) { return .json(200, #"{"messages":[]}"#) }
        let msgs = takeQueued().map { JsonBuilder().string("msg_id", $0.msgID).string("sender", $0.sender).base64("payload", $0.payload).build() }
        var answer = FakeHTTPServer.Answer.json(200, #"{"messages":\#(JsonBuilder.array(msgs))}"#)
        if !msgs.isEmpty, transfer.collectAnswersLost > 0 {
            transfer.collectAnswersLost -= 1
            answer = .failure(.networkConnectionLost)
        }
        if !msgs.isEmpty, let gate = transfer.collectGate, transfer.collectGateWait.map({ r.query?.contains("wait=\($0)&") == true }) ?? true {
            return .held(gate, answer)
        }
        return answer
    }

    // MARK: - The vault's relay: the vault itself

    func answerVaultRelay(_ r: FakeHTTPServer.Request) -> FakeHTTPServer.Answer {
        if r.method == "PUT", r.path == "/v1/blob/\(vaultMailbox)" { return vaultBlobPut(r) }
        if r.method == "GET", r.path.hasPrefix("/v1/claim/") { return locked { transferClaim(r) } }
        guard r.method == "POST", r.path == "/v1/mailbox/\(vaultMailbox)" else { return .json(404, #"{"code":"not_found","message":""}"#) }
        if locked({ refusesDeposit() }) { return .json(403, #"{"code":"token_revoked","message":""}"#) }
        // §12.5 step 2: a deleted vault's mailbox is gone, and every deposit is refused.
        if locked({ vaultDeletedValue }) { return .json(404, #"{"code":"mailbox_unknown","message":""}"#) }
        guard let payload = try? StrictJson.parseObject(r.body).base64("payload") else { return .json(400, #"{"code":"bad_request","message":""}"#) }
        let losesAnswer: Bool = locked { transfer.losesFinAnswers && (responder != nil || transfer.finSeen) }
        locked {
            do {
                try deposited(payload)
            } catch {
                // A message the vault cannot use is dropped, as the vault does.
            }
            if losesAnswer { transfer.finSeen = true }
        }
        if losesAnswer { return .failure(.networkConnectionLost) }
        return .json(201, #"{"msg_id":"\#(Ulid.new())"}"#)
    }

    /// A transfer's `hs.init`, taken: the first (a transfer's target has no device until the new phone's `hs.init` arrives,
    /// FakeVaultService+Transfer.swift), or a second code's scanned over an earlier code's handshake (dropped by the phone, or
    /// left open), whose `hs.init` replaces the earlier handshake as a vault that took another invitation's would. False when
    /// [raw] is neither. Callers hold ``cond``.
    private func acceptedTransferInit(_ raw: [UInt8]) throws -> Bool {
        guard transfer.inviteID != nil else { return false }
        if device == nil {
            try acceptTransferInit(raw)
            return true
        }
        guard transfer.rearmed else { return false }
        let kem = kem
        guard (try? PendingInit.open(raw, lookup: { k in k == kem.publicKey.kid ? kem : nil }, now: Date())) != nil else { return false }
        (device, responder, transfer.rearmed, transfer.paired) = (nil, nil, false, false)
        try acceptTransferInit(raw)
        return true
    }

    /// A deposit to the vault: the device's hs.init, its hs.fin, or a request in the session. Callers hold ``cond``.
    private func deposited(_ raw: [UInt8]) throws {
        if try acceptedTransferInit(raw) { return }
        guard let device else { return }
        // The recovered phone's `hs.init` again while the first is begun: the vault takes no other on the same invitation until an
        // unlock drops the begun one (VAULT-MESSAGING 0.67.0 §11.14.6 "Pairing"). Seen, never answered.
        if responder != nil, recovery.invitation, let again = try? PendingInit.open(raw, lookup: { [kem] k in k == kem.publicKey.kid ? kem : nil }, now: Date()) {
            recovery.handshakeContexts.append(again.body.ctx)
            return
        }
        if let r = responder {
            // §6.3: the hs.fin activates the epoch; device.paired follows in the session.
            let fin = try r.handleFin(raw, collectSender: device.relay.pk, now: Date())
            keyring.activate(fin.epoch, now: Date())
            responder = nil
            if transfer.inviteID != nil { return try transferFinished() }
            recoveryPaired()
            try reply("device.paired", #"{"device_id":"dev-1","role":"app","vault_id":"\#(vaultID)","release":"\#(Self.pcr0)","release_number":3}"#)
            return
        }
        // §6.5: the device's hs.resp to a vault-initiated rekey (after an identity rotation).
        if try rekeyResponse(raw) { return }
        if keyring.current() == nil {
            let kem = kem
            let p = try PendingInit.open(raw, lookup: { k in k == kem.publicKey.kid ? kem : nil }, now: Date())
            if recovery.invitation {
                recovery.handshakeContexts.append(p.body.ctx)
                // The vault looks the invitation up by `ctx` (handshakes.go): another id is `invite_invalid`, never answered.
                guard p.body.ctx == recovery.inviteID else { return }
                // A handshake the relay lost on its way to the vault's answer: the first ones are never answered.
                if recovery.droppedHandshakes > 0 {
                    recovery.droppedHandshakes -= 1
                    return
                }
            }
            deviceIk = p.body.from.ik
            let (resp, env) = try p.respond(ResponderConfig(identity: ik, token: try token(device.relay), policy: .vaultToDevice, collectSender: device.relay.pk))
            responder = resp
            queue(env)
            return
        }
        let inner = try keyring.open(try Envelope.parse(raw), now: Date()).inner
        try request(inner)
    }

    /// Sends [type] in the session: an event, or with [re] the answer to a request. Callers hold ``cond``.
    /// An answer is cached under its request's id (§8.2), and lost on its way when the test asked for that
    /// (``loseAnswers(_:)``).
    func reply(_ type: String, _ body: String, re: String? = nil, error: String? = nil) throws {
        guard let epoch = keyring.current() else { return }
        let ts = stampNow
        let inner = error.map { Inner(id: Ulid.new(), type: type, ts: ts, re: re, status: Inner.statusError, error: InnerError($0), body: Array(body.utf8)) }
            ?? Inner(id: Ulid.new(), type: type, ts: ts, re: re, status: re == nil ? nil : Inner.statusOK, body: Array(body.utf8))
        if let re { responses[re] = inner }
        if re != nil, answerLost(type) { return }
        answer(type, try epoch.seal(inner), isAnswer: re != nil)
    }

    /// [sealed] queued, or held when it answers a request of a type ``holdAnswers(to:)`` names. Callers hold ``cond``.
    private func answer(_ type: String, _ sealed: [UInt8], isAnswer: Bool) {
        if isAnswer, heldAnswerTypes.contains(type) { heldAnswersValue.append(sealed) } else { queue(sealed) }
    }

    /// From now on the answers to requests of [type] (an error too) wait until ``releaseHeldAnswers()``: a slow answer, which
    /// the phone waits for (unlike ``holdMessages``, it is not one that may go unanswered).
    public func holdAnswers(to type: String) { locked { _ = heldAnswerTypes.insert(type) } }

    /// The answers held by ``holdAnswers(to:)`` now.
    public var heldAnswers: Int { locked { heldAnswersValue.count } }

    /// The held answers go out, in order, and every later one at once.
    public func releaseHeldAnswers() {
        locked {
            heldAnswerTypes = []
            for a in heldAnswersValue { queue(a) }
            heldAnswersValue = []
        }
    }

    /// [m] refused with [error] (its code and message) and [body]. Callers hold ``cond``.
    func replyError(_ m: Inner, _ error: InnerError, body: String) throws {
        guard let epoch = keyring.current() else { return }
        let inner = Inner(id: Ulid.new(), type: m.type, ts: stampNow, re: m.id, status: Inner.statusError, error: error, body: Array(body.utf8))
        responses[m.id] = inner
        answer(m.type, try epoch.seal(inner), isAnswer: true)
    }

    /// The requests of enrollment (§3.5.7, §10.6, §10.8), and those of Settings (``settingsRequest(_:_:)``). Callers hold
    /// ``cond``.
    private func request(_ m: Inner) throws { // swiftlint:disable:this cyclomatic_complexity
        beforeHandling(m)
        // A locked vault does not collect: what is sent to it waits in its mailbox until the next unlock (§12.1).
        if !vaultOpen {
            lockedRequests.append(m)
            return
        }
        // §5.3, §8.2: an expired request is dropped unanswered (``stampsOnVaultClock``); a retransmission gets the cached
        // answer, never run again.
        guard try arrives(m) else { return }
        let body = try StrictJson.parseObject(m.body)
        // VAULT-MESSAGING 0.52.0 §3.5.4 "Using a UTK": a readable `utk_id` naming a UTK of the pool spends it before
        // anything else is checked, whatever the answer.
        presented = nil
        if let id = try? body.string("utk_id"), id.count == 16, id.allSatisfy({ $0.isHexDigit && !$0.isUppercase }),
           let ltk = utks.removeValue(forKey: id) {
            presented = (id, ltk)
        }
        if let r = refuseNextAnswers.removeValue(forKey: m.type) { return try replyError(m, r.error, body: r.body) }
        if let refusal = refusal(m.type) { return try reply(m.type, "{}", re: m.id, error: refusal) }
        // §3.6.3: the owner check's clock before each batch, then its gate on the app.
        try ownerCheckTick()
        if !holdAllows(m.type) { return try reply(m.type, "{}", re: m.id, error: "owner_check_required") }
        // §3.5.9: the holder's types to another app, then a clone alarm holding the credential operations (the UTK
        // already spent, 0.52.0).
        if notHolderValue, Self.holderTypes.contains(m.type) { return try reply(m.type, "{}", re: m.id, error: "forbidden") }
        if noHolderValue, Self.holderTypes.contains(m.type) {
            return try replyError(m, InnerError("credential_required", "no holder"), body: #"{"reason":"no_holder"}"#)
        }
        if let freeze = alarmRefusal(m.type) { return try reply(m.type, "{}", re: m.id, error: freeze) }
        switch m.type {
        case "credential.utk.get": try utkGet(m, body)
        case "credential.create": try create(m, body)
        case "credential.get": try reply(m.type, #"{"credential":"\#(currentBlob)","version":\#(credentialVersion),"updated_at":"2026-10-18T00:00:00Z"}"#, re: m.id)
        case "vault.status": try status(m)
        case "push.register", "push.confirm", "push.unregister": try pushRequest(m, body)
        case Self.typeOwnerCheck: try ownerCheck(m, body)
        case "credential.ack": try credentialAck(m, body)
        case "settings.get": try reply(m.type, #"{"version":\#(settingsVersion),"settings":{"credential.backup":\#(backup),"credential.unlock_ttl_seconds":\#(unlockTtl),"owner_check.interval_seconds":\#(Int(checkInterval)),"owner_check.hold":\#(!holdOffValue)\#(idleSupportedValue ? #","idle_lock.after_seconds":\#(Int(idleAfterValue))"# : "")}}"#, re: m.id)
        case "settings.set": try settingsSet(m, body)
        case "vault.lock": try relayLock(m)
        case "vault.enroll.confirm":
            confirmedValue = true
            try reply(m.type, "{}", re: m.id)
        default: try settingsRequest(m, body)
        }
    }

    /// The vault locks itself just as the next request of [type] arrives: its `vault.locking` goes out before that
    /// request's answer (the request is then handled as any). Unlike ``lockOn``, the vault stays open: the request is
    /// answered, not kept in the mailbox. Only a request that reaches ``refusal(_:)`` (not one kept in the mailbox, sent
    /// again or expired, nor one ``refuseNext(_:code:message:body:)`` answers) fires it.
    public func lockBefore(_ type: String) { locked { _ = lockBeforeTypes.insert(type) } }

    /// The vault opened: what waited in its mailbox is handled now, in order; a request whose `exp` has passed is dropped
    /// (§5.3). Callers hold ``cond``.
    func handleWhileLockedRequests() {
        let waiting = lockedRequests
        lockedRequests = []
        for m in waiting {
            if let exp = m.exp, stampNow > exp { continue }
            try? request(m)
        }
    }

    /// A request refused before anything is done: one the test made fail (`retry`, or ``refuse(_:with:times:)``'s code),
    /// or, until the credential exists, everything but what creates it (§3.5.7, `credential_required`). Callers hold
    /// ``cond``.
    private func refusal(_ type: String) -> String? {
        if lockBeforeTypes.remove(type) != nil { try? reply("vault.locking", #"{"reason":"test"}"#) }
        if failNextTypes.remove(type) != nil { return "retry" }
        if let r = refusedTypesValue[type], r.times > 0 {
            refusedTypesValue[type] = r.times > 1 ? (r.code, r.times - 1) : nil
            return r.code
        }
        let beforeCredential: Set = ["credential.utk.get", "credential.create", "credential.version", "vault.status", "vault.lock"]
        return !hasCredential && !beforeCredential.contains(type) ? "credential_required" : nil
    }

    /// settings.set against the current version (§10.8). Callers hold ``cond``.
    private func settingsSet(_ m: Inner, _ body: JsonObject) throws {
        guard try body.uint("version", min: 0, max: StrictJson.maxSafeInteger) == settingsVersion else {
            return try reply(m.type, "{}", re: m.id, error: "conflict")
        }
        if let set = try body.optObj("set") {
            if case .bool(_, let on)? = set["credential.backup"] { backup = on }
            if let ttl = try set.optUint("credential.unlock_ttl_seconds", min: 30, max: 3_600) { unlockTtl = Int(ttl) }
            try ownerCheckSettings(set)
        }
        settingsVersion += 1
        try reply(m.type, #"{"version":\#(settingsVersion)}"#, re: m.id)
    }

    /// credential.create (§3.5.5; release R `sealed{pin, password}`, §11.14.9) in vettid-vault's order: the UTK spent,
    /// then `exists` once the vault has one; a weak password when the test asked for it (§11.14.7). Callers hold
    /// ``cond``.
    private func create(_ m: Inner, _ body: JsonObject) throws {
        let utk = try body.string("utk_id")
        guard let ltk = spend(utk) else { return try reply(m.type, "{}", re: m.id, error: "utk_invalid") }
        let pt = try CredentialSeal.openPayload(ltk: ltk, vaultID: vaultID, utkID: utk, type: m.type, innerID: m.id, sealed: try body.base64("sealed"))
        if hasCredential { return try reply(m.type, "{}", re: m.id, error: "exists") }
        let p = try StrictJson.parseObject(pt)
        if let reason = weakPasswordReason {
            weakPasswordReason = nil
            return try reply(m.type, #"{"reason":"\#(reason)"}"#, re: m.id, error: "weak_password")
        }
        createsValue.append((try p.optString("pin"), try p.string("password")))
        hasCredential = true
        vaultPassword = try p.string("password")
        credentialVersion = 1
        // §3.6.1: the first credential.create starts the owner check's clock.
        startCheckClock()
        try reply(m.type, #"{"credential":"\#(currentBlob)","version":1,"key":"k","utks":\#(try issueUTKs(2))}"#, re: m.id)
    }

    /// The private key of the UTK [id] the request presented, already spent (VAULT-MESSAGING 0.52.0 §3.5.4); nil for
    /// any other (`utk_invalid`). Callers hold ``cond``.
    func spend(_ id: String) -> KemPrivateKey? {
        guard let p = presented, p.id == id else { return nil }
        presented = nil
        return p.ltk
    }

    /// The minimum time between two UTK resyncs of a device, divided by the release's `time_scale` (VAULT-MESSAGING
    /// 0.52.0 §3.5.4 "Resync", §11.10.8).
    static let resyncEvery: TimeInterval = 600

    /// `credential.utk.get`: the pool topped up (none while ``vaultPoolFull``); with `"resync": true` the pool dropped
    /// and 20 issued, once per 10 minutes (scaled), else `too_soon{allowed_after}` and nothing changed. Callers hold
    /// ``cond``.
    private func utkGet(_ m: Inner, _ body: JsonObject) throws {
        guard (try? body.bool("resync")) == true else {
            return try reply(m.type, #"{"utks":\#(vaultPoolFullValue ? "[]" : try issueUTKs(3))}"#, re: m.id)
        }
        let now = vaultNow
        if let last = lastResync {
            let after = last.addingTimeInterval(Self.resyncEvery / Double(max(timeScaleValue ?? 1, 1)))
            if now < after {
                resyncsValue.append(false)
                return try reply(m.type, #"{"allowed_after":"\#(Timestamps.formatMillis(after))"}"#, re: m.id, error: "too_soon")
            }
        }
        resyncsValue.append(true)
        lastResync = now
        utks = [:]
        vaultPoolFullValue = false
        try reply(m.type, #"{"utks":\#(try issueUTKs(20))}"#, re: m.id)
    }

    /// [n] fresh UTKs (§3.5.4), their private keys kept. Callers hold ``cond``.
    func issueUTKs(_ n: Int) throws -> String {
        var items: [String] = []
        for _ in 0..<n {
            let k = try KemPrivateKey.generate()
            let id = Bytes.hex(Randomness.bytes(8))
            utks[id] = k
            items.append(JsonBuilder().string("utk_id", id).base64("ek", k.publicKey.bytes).string("expires_at", Timestamps.formatMillis(Date().addingTimeInterval(3600))).build())
        }
        return JsonBuilder.array(items)
    }
}

// swiftlint:enable line_length
#endif
