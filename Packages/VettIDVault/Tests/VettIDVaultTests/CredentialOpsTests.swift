import Foundation
import Testing
@testable import VettIDVault
import VettIDCrypto

// Fixtures (JSON bodies of the fake vault) stay on one line each.
// swiftlint:disable line_length

/// The credential calls of enrollment (VAULT-MESSAGING §3.5.5, §10.6) and the settings (§10.8) against the fake vault:
/// the UTK pool, the sealed payload, the kept blob and its `credential.ack`, the errors and their bodies.
@Suite struct CredentialOpsTests {
    let base = VaultDeviceTests()

    /// A pool of [n] UTKs and their private keys (the vault's LTKs).
    func pool(_ n: Int) throws -> (body: String, keys: [String: KemPrivateKey]) {
        var keys: [String: KemPrivateKey] = [:]
        var items: [String] = []
        for i in 0..<n {
            let k = try KemPrivateKey.generate()
            let id = String(format: "%016x", i + 1)
            keys[id] = k
            items.append(JsonBuilder().string("utk_id", id).base64("ek", k.publicKey.bytes).string("expires_at", Timestamps.formatMillis(Date().addingTimeInterval(3600))).build())
        }
        return (#"{"utks":"# + JsonBuilder.array(items) + "}", keys)
    }

    /// Answers the next request, which must be of [type], with [body] (or an error [code] with [errorBody]).
    @discardableResult
    func answer(_ v: FakeVault, _ d: VaultDevice, _ type: String, _ body: String = "{}", code: String? = nil, errorBody: String? = nil, ts: Date = Date()) async throws -> Inner {
        let req = try v.open(try await base.relay.nextDeposit().payload)
        #expect(req.type == type)
        let inner: Inner
        if let code {
            inner = Inner(id: Ulid.new(), type: type, ts: ts, re: req.id, status: Inner.statusError, error: InnerError(code), body: Array((errorBody ?? "").utf8))
        } else {
            inner = Inner(id: Ulid.new(), type: type, ts: ts, re: req.id, status: Inner.statusOK, body: Array(body.utf8))
        }
        try await d.handle(v.msg(try #require(v.keyring.current()).seal(inner)))
        return req
    }

    /// The payload of a sealed request, opened with the UTK's private key as the vault does.
    func payload(_ req: Inner, _ vaultID: String, _ keys: [String: KemPrivateKey]) throws -> JsonObject {
        let o = try StrictJson.parseObject(req.body)
        let utk = try o.string("utk_id")
        let pt = try CredentialSeal.openPayload(ltk: try #require(keys[utk]), vaultID: vaultID, utkID: utk, type: req.type, innerID: req.id, sealed: try o.base64("sealed"))
        return try StrictJson.parseObject(pt)
    }

    /// credential.create with an empty pool: `credential.utk.get` first; the PIN and the password sealed to a UTK (the
    /// password NFC for a vault of release R, §11.14.7); the blob kept and acknowledged; the spare UTKs kept.
    @Test func createFetchesUTKsSealsAndKeepsTheBlob() async throws {
        let (d, v) = try await base.pairedDevice()
        let api = VaultApi(device: d) { true }
        let (utks, keys) = try pool(3)
        let create = Task { try await api.credentialCreate(password: "Cafe\u{301} long password", pin: "123456") }
        try await answer(v, d, "credential.utk.get", utks)
        let req = try await answer(v, d, "credential.create", #"{"credential":"AQID","version":1,"key":"x"}"#)
        let p = try payload(req, v.vaultID, keys)
        #expect(try p.string("pin") == "123456")
        #expect(try p.string("password") == "Caf\u{e9} long password")
        #expect(p.members.map(\.name) == ["pin", "password"])
        let ack = try await answer(v, d, "credential.ack")
        #expect(VaultJSON.int(VaultJSON.object(ack.body), "version") == 1)
        try await create.value
        #expect(d.credentialVersion == 1 && d.utkCount == 2)
    }

    /// A `credential.ack` that gets no answer does not undo the operation: the blob is stored, which is its outcome. Only
    /// `credential.ack` confirms a version (as in vettid-vault), so a later operation that presents the blob and succeeds
    /// leaves the ack pending, and the next flush sends it.
    @Test func aLostAckStaysPendingThroughAPresentingOperationAndAFlushSendsIt() async throws {
        let (d, v) = try await base.pairedDevice(cfg: base.config(InMemoryDeviceStateStore(), timeout: 0.3))
        let api = VaultApi(device: d) { true }
        let (utks, _) = try pool(3)
        let create = Task { try await api.credentialCreate(password: "a long password", pin: "123456") }
        try await answer(v, d, "credential.utk.get", utks)
        try await answer(v, d, "credential.create", #"{"credential":"AQID","version":1,"key":"x"}"#)
        _ = try await base.relay.nextDeposit() // the ack goes unanswered
        try await create.value
        #expect(d.credentialVersion == 1 && d.ackPendingVersion == 1)
        let approve = Task { try await api.criticalUseApprove("r7", password: "pw", payloadSha256: Bytes.sha256(Array("x".utf8))) }
        let req = try await answer(v, d, "critical-secret-use.approve", #"{"request_id":"r7","status":"ok"}"#)
        #expect(try StrictJson.parseObject(req.body).string("credential") == "AQID", "the blob is presented")
        #expect(try await approve.value == "ok")
        #expect(d.ackPendingVersion == 1, "presenting does not confirm: the ack is still owed")
        let flush = Task { await d.flushOutbox() }
        let ack = try await answer(v, d, "credential.ack")
        #expect(VaultJSON.int(VaultJSON.object(ack.body), "version") == 1)
        await flush.value
        #expect(d.ackPendingVersion == nil)
    }

    /// An operation refused after the blob check (a wrong password) leaves the version unconfirmed: the pending ack stays, and
    /// an outbox flush sends it, outside the credential lock.
    @Test func anOperationRefusedAfterTheBlobCheckLeavesTheAckPendingAndAFlushSendsIt() async throws {
        let (d, v) = try await base.pairedDevice(cfg: base.config(InMemoryDeviceStateStore(), timeout: 0.3))
        let api = VaultApi(device: d) { true }
        let (utks, _) = try pool(3)
        let create = Task { try await api.credentialCreate(password: "a long password", pin: "123456") }
        try await answer(v, d, "credential.utk.get", utks)
        try await answer(v, d, "credential.create", #"{"credential":"AQID","version":1,"key":"x"}"#)
        _ = try await base.relay.nextDeposit() // the ack goes unanswered
        try await create.value
        let approve = Task { try await api.criticalUseApprove("r7", password: "wrong", payloadSha256: Bytes.sha256(Array("x".utf8))) }
        try await answer(v, d, "critical-secret-use.approve", code: "bad_password", errorBody: "{}")
        await #expect(throws: (any Error).self) { _ = try await approve.value }
        #expect(d.ackPendingVersion == 1, "refused after the blob check: still unconfirmed")
        let flush = Task { await d.flushOutbox() }
        let ack = try await answer(v, d, "credential.ack")
        #expect(VaultJSON.int(VaultJSON.object(ack.body), "version") == 1)
        await flush.value
        #expect(d.ackPendingVersion == nil)
    }

    /// A flush's pending `credential.ack` asks the lock gate as an outbox entry does: none while a lock is pending.
    /// No step waits on the clock: the request timeout is long enough that nothing is re-sent while the test answers, the
    /// create's own ack is answered with a passing state (it stays owed), and the gate is in before anything can flush.
    @Test func aFlushSendsNoPendingAckWhileTheLockGateIsShut() async throws {
        let (d, v) = try await base.pairedDevice(cfg: base.config(InMemoryDeviceStateStore(), timeout: 30))
        let api = VaultApi(device: d) { true }
        let (utks, _) = try pool(2)
        // The gate is in, open, and a flush the device starts on its own leaves the pending ack alone, before the create.
        let open = Box(true)
        let asked = Box(0)
        d.setFlushGate {
            asked.value += 1
            return open.value
        }
        d.holdBackAckRetries(true)
        let create = Task { try await api.credentialCreate(password: "a long password", pin: "123456") }
        try await answer(v, d, "credential.utk.get", utks)
        try await answer(v, d, "credential.create", #"{"credential":"AQID","version":1,"key":"x"}"#)
        try await answer(v, d, "credential.ack", code: "credential_required", errorBody: "{}") // still owed
        try await create.value
        #expect(d.ackPendingVersion == 1)
        // Any flush begun so far has ended once this one has run; nothing is left on its way to the vault.
        await d.flushOutbox()
        #expect(base.relay.dropDeposits() == 0)
        // The lock goes pending; then the ack is no longer held back by its retry spacing, only by the gate.
        open.value = false
        d.holdBackAckRetries(false)
        let before = asked.value
        await d.flushOutbox()
        #expect(asked.value > before, "the flush asked the gate")
        #expect(base.relay.dropDeposits() == 0, "no ack while a lock is pending")
        // The ack's own send asks the gate too, not only the flush before it (``VaultDevice/requestMayGo(_:)``).
        await d.sendPendingAck()
        #expect(base.relay.dropDeposits() == 0, "the ack's send is held by the gate as well")
        #expect(d.ackPendingVersion == 1)
        open.value = true
        let flush = Task { await d.flushOutbox() }
        let ack = try await answer(v, d, "credential.ack")
        #expect(VaultJSON.int(VaultJSON.object(ack.body), "version") == 1)
        await flush.value
        #expect(d.ackPendingVersion == nil)
        #expect(base.relay.dropDeposits() == 0)
    }

    /// The operation's own `credential.ack` while a lock is pending: held by the lock gate, nothing is sent and the operation
    /// is done all the same; the ack stays pending for a flush the gate admits.
    @Test func anOperationsAckHeldByTheLockGateLeavesItDoneAndTheAckPending() async throws {
        let (d, v) = try await base.pairedDevice(cfg: base.config(InMemoryDeviceStateStore(), timeout: 0.3))
        let api = VaultApi(device: d) { true }
        let (utks, _) = try pool(2)
        // The create goes (the manager admitted it); the lock goes pending before its ack.
        let open = Box(true)
        d.setFlushGate { open.value }
        let create = Task { try await api.credentialCreate(password: "a long password", pin: "123456") }
        try await answer(v, d, "credential.utk.get", utks)
        let req = try v.open(try await base.relay.nextDeposit().payload)
        #expect(req.type == "credential.create")
        open.value = false // the lock goes pending once the create is out
        let ok = Inner(id: Ulid.new(), type: req.type, ts: Date(), re: req.id, status: Inner.statusOK,
                       body: Array(#"{"credential":"AQID","version":1,"key":"x"}"#.utf8))
        try await d.handle(v.msg(try #require(v.keyring.current()).seal(ok)))
        try await create.value
        #expect(await base.relay.noDeposit(within: 0.3), "no ack while a lock is pending")
        #expect(d.ackPendingVersion == 1)
        open.value = true
        d.holdBackAckRetries(false)
        let flush = Task { await d.flushOutbox() }
        let ack = try await answer(v, d, "credential.ack")
        #expect(VaultJSON.int(VaultJSON.object(ack.body), "version") == 1)
        await flush.value
        #expect(d.ackPendingVersion == nil)
    }

    /// `stale_credential` to a `credential.ack`: the vault has moved past that version, so nothing is owed for it.
    @Test func aStaleAckIsSettled() async throws {
        let (d, v) = try await base.pairedDevice()
        let api = VaultApi(device: d) { true }
        let (utks, _) = try pool(2)
        let create = Task { try await api.credentialCreate(password: "a long password", pin: "123456") }
        try await answer(v, d, "credential.utk.get", utks)
        try await answer(v, d, "credential.create", #"{"credential":"AQID","version":1,"key":"x"}"#)
        try await answer(v, d, "credential.ack", code: "stale_credential", errorBody: "{}")
        try await create.value
        #expect(d.ackPendingVersion == nil)
    }

    /// A pending ack the vault answers for good is not sent again.
    @Test func aTerminalAnswerToAnAckSettlesIt() async throws {
        let (d, v) = try await base.pairedDevice(cfg: base.config(InMemoryDeviceStateStore(), timeout: 0.3))
        let api = VaultApi(device: d) { true }
        let (utks, _) = try pool(2)
        let create = Task { try await api.credentialCreate(password: "a long password", pin: "123456") }
        try await answer(v, d, "credential.utk.get", utks)
        try await answer(v, d, "credential.create", #"{"credential":"AQID","version":1,"key":"x"}"#)
        _ = try await base.relay.nextDeposit() // the ack goes unanswered
        try await create.value
        #expect(d.ackPendingVersion == 1)
        let flush = Task { await d.flushOutbox() }
        try await answer(v, d, "credential.ack", code: "credential_frozen", errorBody: "{}")
        await flush.value
        #expect(d.ackPendingVersion == nil, "parked: not retried for ever")
    }

    /// `forbidden` (a phone still recovering) and `credential_required` (no holder yet) are passing states: the ack stays owed.
    @Test(arguments: ["credential_required", "forbidden"])
    func aPassingAnswerToAnAckLeavesItOwed(code: String) async throws {
        let (d, v) = try await base.pairedDevice(cfg: base.config(InMemoryDeviceStateStore(), timeout: 0.3))
        let api = VaultApi(device: d) { true }
        let (utks, _) = try pool(2)
        let create = Task { try await api.credentialCreate(password: "a long password", pin: "123456") }
        try await answer(v, d, "credential.utk.get", utks)
        try await answer(v, d, "credential.create", #"{"credential":"AQID","version":1,"key":"x"}"#)
        _ = try await base.relay.nextDeposit() // the ack goes unanswered
        try await create.value
        let flush = Task { await d.flushOutbox() }
        try await answer(v, d, "credential.ack", code: code, errorBody: "{}")
        await flush.value
        #expect(d.ackPendingVersion == 1, "still owed")
    }

    /// Before release R the password goes as typed and without a PIN.
    @Test func beforeReleaseRThePasswordIsSentAsTyped() async throws {
        let (d, v) = try await base.pairedDevice()
        let api = VaultApi(device: d)
        let (utks, keys) = try pool(1)
        let create = Task { try await api.credentialCreate(password: "Cafe\u{301} long password") }
        try await answer(v, d, "credential.utk.get", utks)
        let req = try await answer(v, d, "credential.create", #"{"credential":"AQID","version":1}"#)
        let p = try payload(req, v.vaultID, keys)
        #expect(try p.string("password") == "Cafe\u{301} long password" && !p.has("pin"))
        try await answer(v, d, "credential.ack")
        try await create.value
    }

    /// A refusal carries its code and body (`weak_password{reason}`, §11.14.7); nothing is kept.
    @Test func aRefusalCarriesItsCodeAndBody() async throws {
        let (d, v) = try await base.pairedDevice()
        let api = VaultApi(device: d) { true }
        let (utks, _) = try pool(2)
        let create = Task { try await api.credentialCreate(password: "password", pin: "123456") }
        try await answer(v, d, "credential.utk.get", utks)
        try await answer(v, d, "credential.create", code: "weak_password", errorBody: #"{"reason":"common"}"#)
        do {
            try await create.value
            Issue.record("no error")
        } catch let e as VaultOpError {
            #expect(e.code == "weak_password")
            #expect(VaultJSON.string(VaultJSON.object(try #require(e.body)), "reason") == "common")
        }
        #expect(d.credentialVersion == nil)
    }

    /// `credential.get` keeps the vault's blob and acknowledges it (a create whose answer was lost: `exists`).
    @Test func fetchKeepsTheLatestBlob() async throws {
        let (d, v) = try await base.pairedDevice()
        let api = VaultApi(device: d)
        let fetch = Task { try await api.credentialFetch() }
        try await answer(v, d, "credential.get", #"{"credential":"AQID","version":4,"updated_at":"2026-10-04T00:00:00Z"}"#)
        try await answer(v, d, "credential.ack")
        try await fetch.value
        #expect(d.credentialVersion == 4)
    }

    /// settings.get reads every value as its JSON text; settings.set sends them as they are, against the version.
    @Test func settingsAreReadAndSet() async throws {
        let (d, v) = try await base.pairedDevice()
        let api = VaultApi(device: d)
        let get = Task { try await api.settingsGet() }
        try await answer(v, d, "settings.get", #"{"version":3,"settings":{"credential.backup":true,"credential.unlock_ttl_seconds":300}}"#)
        let s = try await get.value
        #expect(s.version == 3 && s.values["credential.backup"] == "true" && s.values["credential.unlock_ttl_seconds"] == "300")
        let set = Task { try await api.settingsSet(version: 3, set: [("credential.backup", "false")]) }
        let req = try await answer(v, d, "settings.set", #"{"version":4}"#)
        #expect(String(bytes: req.body, encoding: .utf8) == #"{"version":3,"set":{"credential.backup":false}}"#)
        #expect(try await set.value == 4)
    }

    /// The owner check (§3.6.1) is a credential operation: the PIN, the password and the hold change sealed to a UTK, the
    /// blob beside them; the rotated blob is kept and acknowledged. A `stale_credential` fetches the latest blob once and
    /// sends the check again, with it and a fresh UTK.
    @Test func theOwnerCheckSendsTheBlobAndRetriesAStaleOne() async throws {
        let (d, v) = try await base.pairedDevice()
        let api = VaultApi(device: d) { true }
        let (utks, keys) = try pool(3)
        let fetch = Task { try await api.credentialFetch() }
        try await answer(v, d, "credential.get", #"{"credential":"AQID","version":1}"#)
        try await answer(v, d, "credential.ack")
        try await fetch.value

        let check = Task { try await api.ownerCheck(pin: "975310", password: "Cafe\u{301} pw", hold: false, holdOffUntil: "2026-10-20T00:00:00Z") }
        try await answer(v, d, "credential.utk.get", utks)
        let first = try await answer(v, d, VaultApi.typeOwnerCheck, code: "stale_credential", errorBody: "{}")
        #expect(try StrictJson.parseObject(first.body).string("credential") == "AQID")
        try await answer(v, d, "credential.get", #"{"credential":"BAUG","version":2}"#)
        try await answer(v, d, "credential.ack")
        let req = try await answer(v, d, VaultApi.typeOwnerCheck, #"{"credential":"BwgJ","version":3,"deadline":"2026-10-19T12:00:00Z","interval_seconds":86400,"hold":false,"hold_off_until":"2026-10-20T00:00:00Z","recovery":{"state":"armed","present_recorded":true}}"#)
        #expect(try StrictJson.parseObject(req.body).string("credential") == "BAUG")
        let p = try payload(req, v.vaultID, keys)
        #expect(p.members.map(\.name) == ["pin", "password", "hold", "hold_off_until"])
        #expect(try p.string("pin") == "975310" && p.string("password") == "Caf\u{e9} pw" && !p.bool("hold"))
        try await answer(v, d, "credential.ack")
        let passed = try await check.value
        #expect(passed.deadline == "2026-10-19T12:00:00Z" && passed.intervalSeconds == 86400 && passed.hold == false)
        #expect(passed.recovery?.presentRecorded == true)
        #expect(d.credentialVersion == 3)
    }

    /// A second `stale_credential` is not retried again: one fetch and one retry only (§3.5.3).
    @Test func aSecondStaleCredentialIsNotRetried() async throws {
        let (d, v) = try await base.pairedDevice()
        let api = VaultApi(device: d) { true }
        let (utks, _) = try pool(3)
        let fetch = Task { try await api.credentialFetch() }
        try await answer(v, d, "credential.get", #"{"credential":"AQID","version":1}"#)
        try await answer(v, d, "credential.ack")
        try await fetch.value
        let check = Task { try await api.ownerCheck(pin: "975310", password: "pw") }
        try await answer(v, d, "credential.utk.get", utks)
        try await answer(v, d, VaultApi.typeOwnerCheck, code: "stale_credential", errorBody: "{}")
        try await answer(v, d, "credential.get", #"{"credential":"BAUG","version":2}"#)
        try await answer(v, d, "credential.ack")
        try await answer(v, d, VaultApi.typeOwnerCheck, code: "stale_credential", errorBody: "{}")
        do {
            _ = try await check.value
            Issue.record("no error")
        } catch let e as VaultOpError {
            #expect(e.code == "stale_credential")
        }
        #expect(await base.relay.noDeposit(within: 0.3), "no third attempt")
    }

    /// Without a blob on this device the check is not sent.
    @Test func theOwnerCheckNeedsTheBlob() async throws {
        let (d, _) = try await base.pairedDevice()
        let api = VaultApi(device: d)
        await #expect(throws: VaultStateError.self) { _ = try await api.ownerCheck(pin: "975310", password: "pw") }
    }
}

// swiftlint:enable line_length
