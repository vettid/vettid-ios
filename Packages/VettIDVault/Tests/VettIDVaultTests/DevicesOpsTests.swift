import Foundation
import Testing
@testable import VettIDVault
import VettIDCrypto

// Fixtures (JSON bodies of the fake vault) stay on one line each.
// swiftlint:disable line_length

/// Deposits counted from the relay's hook (any thread).
final class DepositCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func add() { lock.withLock { n += 1 } }
    var value: Int { lock.withLock { n } }
}

/// The requests of "Devices & agents" (ANDROID-PLAN 0.1.53 AA1 and AA2; VAULT-MESSAGING §10.3, §10.11) on the wire against the fake
/// vault: the member names of each body, and no `session_id` or `agent_id` where none is meant. Mirrors vettid-android
/// `VaultDeviceTest`'s devices test.
@Suite struct DevicesOpsTests {
    let ops = CredentialOpsTests()

    func body(_ req: Inner) -> String { String(bytes: req.body, encoding: .utf8) ?? "" }

    @Test func endingAccessAndUnlinkingNameTheDeviceAlone() async throws {
        let (d, v) = try await ops.base.pairedDevice()
        let api = VaultApi(device: d)
        let end = Task { try await api.sessionEnd(deviceID: "a1") }
        var req = try await ops.answer(v, d, "device.session.end", "{}")
        #expect(body(req) == #"{"device_id":"a1"}"#)
        try await end.value
        let unlink = Task { try await api.deviceUnlink("d1") }
        req = try await ops.answer(v, d, "device.unlink", "{}")
        #expect(body(req) == #"{"device_id":"d1"}"#)
        try await unlink.value
    }

    /// An access-session request is approved with `device.session.approve{request_id, seconds}` (VAULT-MESSAGING §6.8): the
    /// length is the member's, sent as a number; the answer's `expires_at` is returned, and nil when there is none.
    @Test func approvingASessionCarriesTheRequestAndTheLength() async throws {
        let (d, v) = try await ops.base.pairedDevice()
        let api = VaultApi(device: d)
        let approve = Task { try await api.sessionApprove("s1", seconds: 14_400) }
        var req = try await ops.answer(v, d, "device.session.approve", #"{"expires_at":"2026-10-26T16:00:00Z"}"#)
        #expect(body(req) == #"{"request_id":"s1","seconds":14400}"#)
        #expect(try await approve.value == "2026-10-26T16:00:00Z")
        let plain = Task { try await api.sessionApprove("s2", seconds: 900) }
        req = try await ops.answer(v, d, "device.session.approve", "{}")
        #expect(body(req) == #"{"request_id":"s2","seconds":900}"#)
        #expect(try await plain.value == nil, "an answer without a time has none")
        // A negative length is refused, never sent as 0.
        await #expect(throws: VaultStateError.self) { try await api.sessionApprove("s4", seconds: -5) }
        let deny = Task { try await api.sessionDeny("s3") }
        req = try await ops.answer(v, d, "device.session.deny", "{}")
        #expect(body(req) == #"{"request_id":"s3"}"#)
        try await deny.value
    }

    @Test func theGrantListNamesTheAgentOnlyWhenAsked() async throws {
        let (d, v) = try await ops.base.pairedDevice()
        let api = VaultApi(device: d)
        let one = Task { try await api.leashGrantList(agentID: "a2") }
        var req = try await ops.answer(v, d, "leash.grant.list", #"{"grants":[{"grant_id":"g1","status_ttl":300}],"suspended":[]}"#)
        #expect(body(req) == #"{"agent_id":"a2"}"#)
        #expect(try await one.value.array("grants").count == 1)
        let all = Task { try await api.leashGrantList() }
        req = try await ops.answer(v, d, "leash.grant.list", #"{"grants":[],"suspended":["a1"]}"#)
        // No `agent_id` key at all, and nothing else.
        #expect(body(req) == "{}")
        #expect(try await all.value.array("suspended").count == 1)
    }

    /// The raw list keeps an entry the strict decoding would refuse, and `profile`.
    @Test func theRawListKeepsWhatTheStrictListRefuses() async throws {
        let (d, v) = try await ops.base.pairedDevice()
        let api = VaultApi(device: d)
        let list = Task { try await api.deviceListBody() }
        let req = try await ops.answer(v, d, "device.list", #"{"devices":[{"id":"a1","kind":"agent","profile":{"name":"Claude"}},{"kind":"agent","state":7}]}"#)
        #expect(body(req) == "{}")
        let devices = try await list.value.array("devices")
        #expect(devices.count == 2)
    }

    /// "Pair a desktop" (owner decision 2026-11-05; VAULT-MESSAGING §10.3): `device.pair.create` carries exactly the role, and
    /// `device.pair.approve` the pairing and the first session, never `grants`. Mirrors vettid-android `VaultDeviceTest`'s
    /// `pairingRequestsCarryTheRoleAndNoGrants`.
    @Test func pairingRequestsCarryTheRoleAndNoGrants() async throws {
        let (d, v) = try await ops.base.pairedDevice()
        let api = VaultApi(device: d)
        let created = #"{"pairing_id":"p1","link":"L","exp":"2026-10-26T12:10:00Z"}"#

        let desktop = Task { try await api.devicePairCreate(role: "desktop") }
        var req = try await ops.answer(v, d, "device.pair.create", created)
        #expect(body(req) == #"{"role":"desktop"}"#)
        // The answer is returned as the vault sent it, for the caller to read.
        #expect(try await desktop.value.string("pairing_id") == "p1")

        let agent = Task { try await api.devicePairCreate(role: "agent") }
        req = try await ops.answer(v, d, "device.pair.create", created)
        #expect(body(req) == #"{"role":"agent"}"#)
        _ = try await agent.value

        let timed = Task { try await api.pairApprove("p1", sessionSeconds: 3600) }
        req = try await ops.answer(v, d, "device.pair.approve")
        #expect(body(req) == #"{"pairing_id":"p1","session_seconds":3600}"#)
        try await timed.value

        let none = Task { try await api.pairApprove("p1", sessionSeconds: nil) }
        req = try await ops.answer(v, d, "device.pair.approve")
        #expect(body(req) == #"{"pairing_id":"p1"}"#)
        try await none.value

        let reject = Task { try await api.pairReject("p1") }
        req = try await ops.answer(v, d, "device.pair.reject")
        #expect(body(req) == #"{"pairing_id":"p1"}"#)
        try await reject.value
    }

    /// The code form (VAULT-MESSAGING §6.7.2; ANDROID-PLAN 0.1.143): `device.pair.create` carries `form: "code"` after the role, the
    /// link form carries no `form` at all, and nothing but `code` is sent as a form.
    @Test func theCodeFormCarriesFormAndTheLinkFormNone() async throws {
        let (d, v) = try await ops.base.pairedDevice()
        let api = VaultApi(device: d)
        let coded = #"{"pairing_id":"c1","code":"ABCD-EFGH","exp":"2026-11-24T12:10:00Z","r":"https://relay.vettid.org"}"#
        for role in ["agent", "desktop"] {
            let t = Task { try await api.devicePairCreate(role: role, form: "code") }
            let req = try await ops.answer(v, d, "device.pair.create", coded)
            #expect(body(req) == #"{"role":"\#(role)","form":"code"}"#)
            // The answer is returned as the vault sent it.
            #expect(try await t.value.string("code") == "ABCD-EFGH")
        }
        let sent = DepositCounter()
        ops.base.relay.onDeposit = { sent.add() }
        for form in ["link", "", "Code", "code "] {
            await #expect(throws: VaultStateError.self) { try await api.devicePairCreate(role: "agent", form: form) }
        }
        #expect(sent.value == 0)
    }

    /// The wait the request is made with: 15 s for the code form, the device's own for the link form.
    @Test func theCodeCreateIsMadeWithAFifteenSecondWait() throws {
        let code = try VaultApi.pairCreateRequest(role: "desktop", form: "code")
        #expect(code.timeout == 15 && String(bytes: code.body, encoding: .utf8) == #"{"role":"desktop","form":"code"}"#)
        let link = try VaultApi.pairCreateRequest(role: "agent", form: nil)
        #expect(link.timeout == nil && String(bytes: link.body, encoding: .utf8) == #"{"role":"agent"}"#)
    }

    /// A code create is sent again only after 15 s without an answer (§6.7.2 step 6(d)): well after the device's own request
    /// timeout, which a link create keeps (here 0.3 s, so that the test is short).
    @Test func aCodeCreateWaitsFifteenSecondsBeforeItIsSentAgain() async throws {
        #expect(VaultApi.codeCreateRetransmitSeconds == 15)
        let store = InMemoryDeviceStateStore()
        let (d, v) = try await ops.base.pairedDevice(store: store, cfg: ops.base.config(store, timeout: 1.0))
        let api = VaultApi(device: d)
        let sent = DepositCounter()
        ops.base.relay.onDeposit = { sent.add() }
        let created = #"{"pairing_id":"p1","link":"L","exp":"2026-10-26T12:10:00Z"}"#

        let code = Task { try await api.devicePairCreate(role: "agent", form: "code") }
        // The device's own timeout (1 s) passes with nothing sent again: the code create waits 15 s.
        try await Task.sleep(for: .seconds(1.6))
        #expect(sent.value == 1)
        _ = try await ops.answer(v, d, "device.pair.create", created)
        _ = try await code.value

        let before = sent.value
        let link = Task { try await api.devicePairCreate(role: "agent") }
        // The same request, sent again at the device's own timeout (polled, not a fixed margin; the request fails at 3 s).
        let deadline = Date().addingTimeInterval(2.5)
        while sent.value - before < 2, Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        #expect(sent.value - before >= 2)
        _ = try await ops.answer(v, d, "device.pair.create", created)
        _ = try await link.value
    }

    /// Only an agent or a desktop: an app is a transfer (§6.7.1) and never created here; nothing is sent.
    @Test func aPairingOfAnyOtherRoleIsRefusedAndNothingIsSent() async throws {
        let (d, _) = try await ops.base.pairedDevice()
        let api = VaultApi(device: d)
        let sent = DepositCounter()
        ops.base.relay.onDeposit = { sent.add() }
        for role in ["app", "", "Agent", "agent "] {
            await #expect(throws: VaultStateError.self) { try await api.devicePairCreate(role: role) }
        }
        #expect(sent.value == 0)
    }

    /// `leash.item.list` names the agent, and the item only when asked; both answers come back as the body's bytes, and
    /// `leash.item.set` sends the body it is given. (A body with a duplicate member is refused when the reply is read, before
    /// these calls; the fake cannot even send one.)
    @Test func theItemWaysCallsSendTheirMembersAndReturnTheExactBytes() async throws {
        let (d, v) = try await ops.base.pairedDevice()
        let api = VaultApi(device: d)
        let all = Task { try await api.leashItemList(agentID: "a1") }
        var req = try await ops.answer(v, d, "leash.item.list", #"{"items":[{"item_id":"i1","ways":["use"]}]}"#)
        #expect(body(req) == #"{"agent_id":"a1"}"#)
        #expect(String(bytes: try await all.value, encoding: .utf8) == #"{"items":[{"item_id":"i1","ways":["use"]}]}"#)
        let one = Task { try await api.leashItemList(agentID: "a1", itemID: "i9") }
        req = try await ops.answer(v, d, "leash.item.list", #"{"items":[]}"#)
        #expect(body(req) == #"{"agent_id":"a1","item_id":"i9"}"#)
        _ = try await one.value
        let set = Task { try await api.leashItemSet(Array(#"{"agent_id":"a1","item_id":"i9","ways":["use"]}"#.utf8)) }
        req = try await ops.answer(v, d, "leash.item.set", #"{"agent_id":"a1","item_id":"i9","version":1,"ways":["use"]}"#)
        #expect(body(req) == #"{"agent_id":"a1","item_id":"i9","ways":["use"]}"#)
        #expect(String(bytes: try await set.value, encoding: .utf8) == #"{"agent_id":"a1","item_id":"i9","version":1,"ways":["use"]}"#)
    }
}
// swiftlint:enable line_length
