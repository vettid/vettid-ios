import Foundation
import Testing
import VettIDCrypto
import VettIDRelay
import VettIDTesting
@testable import VettIDVault

// Fixtures (JSON bodies of the fake vault) stay on one line each.
// swiftlint:disable line_length

/// (C4) `call.update` (VAULT-MESSAGING 0.98.0 §10.10 "Changing a call"): the device's request and its signature, the vault's
/// answers and refusals, and the checks of the peer's event, against the fake vault. The wire format only.
extension VaultDeviceTests {
    private static let updateSdp = "v=0\r\no=- 1 2 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\nm=audio 9 UDP/TLS/RTP/SAVPF 111\r\na=rtpmap:111 opus/48000/2\r\n"

    private func errorReply(_ v: FakeVault, _ req: (id: String, type: String), _ code: String, body: String? = nil) throws -> RelayMessage {
        v.msg(try #require(v.keyring.current()).seal(Inner(
            id: Ulid.new(), type: req.type, ts: Date(), re: req.id, status: Inner.statusError, error: InnerError(code), body: Array((body ?? "{}").utf8)
        )))
    }

    @Test func aDeviceSignsAndSendsItsUpdateOffer() async throws {
        let store = InMemoryDeviceStateStore()
        let secrets = try DeviceSecrets.generate()
        let (d, v) = try await pairedDevice(store: store, secrets: secrets)
        let api = VaultApi(device: d)
        let peer = try CallPeer()
        let callId = Ulid.new()
        for caller in [true, false] {
            let parties = caller
                ? try CallWire.Parties(caller: v.ik.publicKey, callee: peer.vault.publicKey)
                : try CallWire.Parties(caller: peer.vault.publicKey, callee: v.ik.publicKey)
            let sending = Task {
                try await api.callUpdate(callId: callId, seq: 3, role: .offer, media: "video", sdp: Self.updateSdp, peerIk: peer.vault.publicKey, caller: caller)
            }
            let req = try v.open(try await relay.nextDeposit().payload)
            #expect(req.type == "call.update")
            let b = try StrictJson.parseObject(req.body)
            #expect(Set(b.members.map(\.name)) == ["call_id", "seq", "role", "media", "sdp", "update_sig"], "no share, no suites, no exp")
            #expect(try b.string("call_id") == callId && b.uint("seq", min: 1, max: 65535) == 3)
            #expect(try b.string("role") == "offer" && b.string("media") == "video" && b.string("sdp") == Self.updateSdp)
            let mu = try CallWire.updateMessage(role: CallWire.roleUpdateOffer, callId: callId, seq: 3, media: "video", parties: parties)
            #expect(Ed25519.verify(secrets.identity.publicKey, label: CallWire.labelShare, mu, try b.base64("update_sig", 64)))
            let exp = try millis(Date().addingTimeInterval(30))
            let now = try millis(Date())
            try await d.handle(try v.seal("call.update", #"{"exp":"\#(ts(exp))","now":"\#(ts(now))"}"#, re: req.id, status: Inner.statusOK))
            #expect(try await sending.value == CallUpdateReply(exp: exp, now: now))
        }
    }

    @Test func anAnswerIsAnsweredWithAnEmptyObjectAndNothingElse() async throws {
        let (d, v) = try await pairedDevice(store: InMemoryDeviceStateStore(), secrets: try DeviceSecrets.generate())
        let api = VaultApi(device: d)
        let peer = try CallPeer()
        let callId = Ulid.new()
        func send(_ reply: String) async throws -> CallUpdateReply {
            let sending = Task {
                try await api.callUpdate(callId: callId, seq: 1, role: .answer, media: "audio", sdp: Self.updateSdp, peerIk: peer.vault.publicKey, caller: true)
            }
            let req = try v.open(try await relay.nextDeposit().payload)
            let mu = try CallWire.updateMessage(
                role: CallWire.roleUpdateAnswer, callId: callId, seq: 1, media: "audio",
                parties: try CallWire.Parties(caller: v.ik.publicKey, callee: peer.vault.publicKey)
            )
            #expect(Ed25519.verify(d.secrets.identity.publicKey, label: CallWire.labelShare, mu, try StrictJson.parseObject(req.body).base64("update_sig", 64)))
            try await d.handle(try v.seal("call.update", reply, re: req.id, status: Inner.statusOK))
            return try await sending.value
        }
        #expect(try await send("{}") == CallUpdateReply(exp: nil, now: nil))
        await #expect(throws: CallMessageError.self) { _ = try await send(#"{"exp":"2026-11-30T10:00:00.000Z"}"#) }
    }

    @Test func anOfferWhoseReplyHasNoExpAndNowIsNotUsed() async throws {
        let (d, v) = try await pairedDevice(store: InMemoryDeviceStateStore(), secrets: try DeviceSecrets.generate())
        let api = VaultApi(device: d)
        let peer = try CallPeer()
        let at = try millis(Date())
        for reply in [
            #"{"exp":"\#(ts(at))","now":"\#(ts(at))"}"#, #"{"exp":"\#(ts(at.addingTimeInterval(-1)))","now":"\#(ts(at))"}"#,
            #"{"exp":"\#(ts(at.addingTimeInterval(91)))","now":"\#(ts(at))"}"#,
            "{}", #"{"exp":"2026-11-30T10:00:00.000Z"}"#, #"{"exp":"x","now":"y"}"#, #"{"exp":"2026-11-30T10:00:30.000Z","now":"2026-11-30T10:00:00.000Z","x":1}"#] {
            let sending = Task {
                try await api.callUpdate(callId: Ulid.new(), seq: 1, role: .offer, media: "audio", sdp: Self.updateSdp, peerIk: peer.vault.publicKey, caller: true)
            }
            let req = try v.open(try await relay.nextDeposit().payload)
            try await d.handle(try v.seal("call.update", reply, re: req.id, status: Inner.statusOK))
            await #expect(throws: CallMessageError.self, "\(reply)") { _ = try await sending.value }
        }
    }

    @Test func theVaultsRefusalsAreTold() async throws {
        let (d, v) = try await pairedDevice(store: InMemoryDeviceStateStore(), secrets: try DeviceSecrets.generate())
        let api = VaultApi(device: d)
        let peer = try CallPeer()
        // swiftlint:disable:next large_tuple
        let cases: [(String, String?, CallUpdateRefused?)] = [
            ("not_found", nil, .notFound),
            ("bad_request", nil, .badRequest(highest: nil)),
            ("bad_request", #"{"highest":7}"#, .badRequest(highest: 7)),
            ("bad_request", #"{"highest":"7"}"#, .badRequest(highest: nil)),
            ("busy", nil, .busy),
            ("limit", #"{"limit":"call_updates","max":10}"#, .limit(max: 10)),
            ("unsupported_type", nil, .unsupportedType),
            ("limit", #"{"limit":"other","max":10}"#, nil),
            ("internal", nil, nil),
        ]
        for (code, body, expected) in cases {
            let sending = Task {
                try await api.callUpdate(callId: Ulid.new(), seq: 1, role: .offer, media: "audio", sdp: Self.updateSdp, peerIk: peer.vault.publicKey, caller: true)
            }
            let req = try v.open(try await relay.nextDeposit().payload)
            try await d.handle(try errorReply(v, (req.id, req.type), code, body: body))
            do {
                _ = try await sending.value
                Issue.record("expected a refusal: \(code)")
            } catch let e as CallUpdateRefused {
                #expect(e == expected, "\(code)")
            } catch let e as VaultOpError {
                #expect(expected == nil && e.code == code, "\(code)")
            }
        }
    }

    @Test func anUpdateThatIsNotAllowedIsNotSent() async throws {
        let (d, _) = try await pairedDevice(store: InMemoryDeviceStateStore(), secrets: try DeviceSecrets.generate())
        let api = VaultApi(device: d)
        let peer = try CallPeer()
        let id = Ulid.new()
        func go(_ callId: String = id, seq: Int = 1, media: String = "audio", sdp: String = Self.updateSdp, peerIk: [UInt8]? = nil) async throws {
            _ = try await api.callUpdate(callId: callId, seq: seq, role: .offer, media: media, sdp: sdp, peerIk: peerIk ?? peer.vault.publicKey, caller: true)
        }
        await #expect(throws: CallMessageError.self) { try await go("not a ulid") }
        await #expect(throws: CallMessageError.self) { try await go(seq: 0) }
        await #expect(throws: CallMessageError.self) { try await go(seq: 65536) }
        await #expect(throws: CallMessageError.self) { try await go(media: "Video") }
        await #expect(throws: CallMessageError.self) { try await go(sdp: "") }
        await #expect(throws: CallMessageError.self) { try await go(sdp: String(repeating: "a", count: CallLimits.maxSdp + 1)) }
        await #expect(throws: CallMessageError.self) { try await go(peerIk: [1, 2, 3]) }
    }

    // MARK: - The peer's event

    private func updateEvent(
        _ d: VaultDevice, _ v: FakeVault, by peer: CallPeer, callId: String, seq: Int = 1, role: String = "offer", media: String = "video",
        signedRole: String? = nil, signedSeq: Int? = nil, signedMedia: String? = nil, parties: CallWire.Parties, extra: [(String, String)] = [], exp: Bool? = nil,
        sdp: String = Self.updateSdp, expAhead: TimeInterval = 30, voucher: Ed25519PrivateKey? = nil, peerIk: [UInt8]? = nil,
        rawSeq: String? = nil
    ) async throws -> VaultMessage {
        let mu = try CallWire.updateMessage(
            role: signedRole ?? (role == "offer" ? CallWire.roleUpdateOffer : CallWire.roleUpdateAnswer), callId: callId,
            seq: signedSeq ?? seq, media: signedMedia ?? media, parties: parties
        )
        // [rawSeq]: the member as it is written (a number written another way, a string), or "" for none.
        var b = JsonBuilder().string("call_id", callId)
        if let rawSeq {
            if !rawSeq.isEmpty { b = b.raw("seq", rawSeq) }
        } else {
            b = b.uint("seq", UInt64(seq))
        }
        b = b.string("role", role).string("media", media).string("sdp", sdp)
        b = try peer.vouched(b, mu, voucher: voucher, peerIk: peerIk)
        if exp ?? (role == "offer") {
            let base = Date()
            b = b.string("exp", ts(try millis(base.addingTimeInterval(expAhead)))).string("now", ts(try millis(base)))
        }
        for (k, val) in extra { b = b.raw(k, val) }
        try await d.handle(try v.seal("call.update", b.build()))
        return try await d.awaitEvent("call.update")
    }

    @Test func theEventOfTheCallsPeerIsVerifiedLikeAnAnswer() async throws {
        let (d, v) = try await pairedDevice(store: InMemoryDeviceStateStore(), secrets: try DeviceSecrets.generate())
        let api = VaultApi(device: d)
        let peer = try CallPeer()
        let other = try CallPeer()
        let callId = Ulid.new()
        let asCaller = try CallWire.Parties(caller: v.ik.publicKey, callee: peer.vault.publicKey)
        let asCallee = try CallWire.Parties(caller: peer.vault.publicKey, callee: v.ik.publicKey)

        let offer = try await updateEvent(d, v, by: peer, callId: callId, parties: asCaller)
        let u = try api.callUpdateVerified(offer, pinnedFingerprint: peer.pinned, caller: true)
        #expect(u.callId == callId && u.seq == 1 && u.role == .offer && u.media == "video" && u.sdp == Self.updateSdp)
        #expect(u.deviceIk == peer.device.publicKey && u.exp != nil && u.now != nil)
        #expect("\(u)" == "CallUpdate(\(callId), offer 1, video)" && !"\(u)".contains("v=0"))
        let answer = try await updateEvent(d, v, by: peer, callId: callId, role: "answer", parties: asCallee)
        let a = try api.callUpdateVerified(answer, pinnedFingerprint: peer.pinned, caller: false)
        #expect(a.role == .answer && a.exp == nil && a.now == nil)

        // The call's two members the other way round, or a role or seq the signature was not made over, or another vault's
        // vouch or identity, or the connection shown as another: not used.
        // swiftlint:disable:next large_tuple
        let bad: [(String, VaultMessage, String, Bool)] = [
            ("wrong side", offer, peer.pinned, false),
            ("another connection shown", offer, other.pinned, true),
            ("no connection shown", offer, "", true),
            ("signed as an answer", try await updateEvent(d, v, by: peer, callId: callId, signedRole: CallWire.roleUpdateAnswer, parties: asCaller), peer.pinned, true),
            ("signed for another seq", try await updateEvent(d, v, by: peer, callId: callId, seq: 2, signedSeq: 1, parties: asCaller), peer.pinned, true),
            ("signed for another media", try await updateEvent(d, v, by: peer, callId: callId, media: "audio", signedMedia: "video", parties: asCaller), peer.pinned, true),
            ("another vault's vouch", try await updateEvent(d, v, by: peer, callId: callId, parties: asCaller, voucher: other.vault), peer.pinned, true),
            ("another peer_ik", try await updateEvent(d, v, by: peer, callId: callId, parties: asCaller, peerIk: other.vault.publicKey), peer.pinned, true),
            ("seq 0", try await updateEvent(d, v, by: peer, callId: callId, seq: 0, signedSeq: 1, parties: asCaller), peer.pinned, true),
            ("seq 65536", try await updateEvent(d, v, by: peer, callId: callId, seq: 65536, signedSeq: 1, parties: asCaller), peer.pinned, true),
            ("empty sdp", try await updateEvent(d, v, by: peer, callId: callId, parties: asCaller, sdp: ""), peer.pinned, true),
            ("an offer without exp", try await updateEvent(d, v, by: peer, callId: callId, parties: asCaller, exp: false), peer.pinned, true),
            ("an answer with exp", try await updateEvent(d, v, by: peer, callId: callId, role: "answer", parties: asCallee, exp: true), peer.pinned, false),
            ("a call id that is none", try await updateEvent(d, v, by: peer, callId: "x", parties: asCaller), peer.pinned, true),
        ]
        for (what, event, fp, caller) in bad {
            #expect(throws: CallMessageError.self, "\(what)") { try api.callUpdateVerified(event, pinnedFingerprint: fp, caller: caller) }
        }
    }

    @Test func anUpdateThatCarriesWhatItMustNotIsNotUsed() async throws {
        let (d, v) = try await pairedDevice(store: InMemoryDeviceStateStore(), secrets: try DeviceSecrets.generate())
        let api = VaultApi(device: d)
        let peer = try CallPeer()
        let callId = Ulid.new()
        let parties = try CallWire.Parties(caller: v.ik.publicKey, callee: peer.vault.publicKey)
        for extra in [("suites", "[1]"), ("suite", "1"), ("confirm", #""AAAA""#), ("ek", #""AAAA""#), ("enc", #""AAAA""#), ("ek_sig", #""AAAA""#), ("device_sig2", #""AAAA""#), ("vault_sig2", #""AAAA""#), ("offered", "[1]"), ("enc_sig", #""AAAA""#), ("ek_sig2", #""AAAA""#)] {
            let event = try await updateEvent(d, v, by: peer, callId: callId, parties: parties, extra: [extra])
            #expect(throws: CallMessageError.self, "\(extra.0)") { try api.callUpdateVerified(event, pinnedFingerprint: peer.pinned, caller: true) }
        }
    }

    @Test func membersThatAreNoneOfTheUpdatesAreIgnored() async throws {
        let (d, v) = try await pairedDevice(store: InMemoryDeviceStateStore(), secrets: try DeviceSecrets.generate())
        let api = VaultApi(device: d)
        let peer = try CallPeer()
        let callId = Ulid.new()
        let parties = try CallWire.Parties(caller: v.ik.publicKey, callee: peer.vault.publicKey)
        let event = try await updateEvent(d, v, by: peer, callId: callId, parties: parties, extra: [("keepalive", "true"), ("future", #"{"a":1}"#)])
        #expect(try api.callUpdateVerified(event, pinnedFingerprint: peer.pinned, caller: true).callId == callId)
    }

    @Test func anOffersExpMustBeAfterNowAndAtMostNinetySecondsAhead() async throws {
        let (d, v) = try await pairedDevice(store: InMemoryDeviceStateStore(), secrets: try DeviceSecrets.generate())
        let api = VaultApi(device: d)
        let peer = try CallPeer()
        let callId = Ulid.new()
        let parties = try CallWire.Parties(caller: v.ik.publicKey, callee: peer.vault.publicKey)
        for ahead in [0.0, -5, 91, 3600] {
            let event = try await updateEvent(d, v, by: peer, callId: callId, parties: parties, expAhead: ahead)
            #expect(throws: CallMessageError.self, "\(ahead)") { try api.callUpdateVerified(event, pinnedFingerprint: peer.pinned, caller: true) }
        }
        for ahead in [89.0, 90] {
            let ok = try await updateEvent(d, v, by: peer, callId: callId, parties: parties, expAhead: ahead)
            #expect(try api.callUpdateVerified(ok, pinnedFingerprint: peer.pinned, caller: true).exp != nil, "\(ahead)")
        }
    }

    // `seq` is an integer 1 to 65,535 written as one.
    @Test func aSeqThatIsNotAPlainIntegerIsRefused() async throws {
        let (d, v) = try await pairedDevice(store: InMemoryDeviceStateStore(), secrets: try DeviceSecrets.generate())
        let api = VaultApi(device: d)
        let peer = try CallPeer()
        let parties = try CallWire.Parties(caller: v.ik.publicKey, callee: peer.vault.publicKey)
        // ("01" is not JSON at all: nothing of the device layer lets it through, which the last line shows.)
        #expect(throws: (any Error).self) { _ = try StrictJson.parseObject(Array(#"{"seq":01}"#.utf8)) }
        for raw in ["1.0", "1e0", "-1", #""1""#, ""] {
            let event = try await updateEvent(d, v, by: peer, callId: Ulid.new(), parties: parties, rawSeq: raw)
            #expect(throws: CallMessageError.self, "seq \(raw.isEmpty ? "absent" : raw)") {
                try api.callUpdateVerified(event, pinnedFingerprint: peer.pinned, caller: true)
            }
        }
    }

    // An answer carries neither `exp` nor `now`: one of them alone is refused as both are.
    @Test func anAnswerWithOnlyExpOrOnlyNowIsRefused() async throws {
        let (d, v) = try await pairedDevice(store: InMemoryDeviceStateStore(), secrets: try DeviceSecrets.generate())
        let api = VaultApi(device: d)
        let peer = try CallPeer()
        let parties = try CallWire.Parties(caller: peer.vault.publicKey, callee: v.ik.publicKey)
        let at = try ts(millis(Date()))
        for member in ["exp", "now"] {
            let event = try await updateEvent(d, v, by: peer, callId: Ulid.new(), role: "answer", parties: parties, extra: [(member, #""\#(at)""#)])
            #expect(throws: CallMessageError.self, "\(member)") { try api.callUpdateVerified(event, pinnedFingerprint: peer.pinned, caller: false) }
        }
    }

    // The reply is read as JSON, strictly: an empty or unreadable one is no `{}`. (The device layer refuses most of these itself
    // before the op sees them; the reading is checked here directly.)
    @Test func anEmptyOrUnreadableReplyIsNotAnEmptyObject() throws {
        #expect(try VaultApi.updateReply(Array("{}".utf8), .answer) == CallUpdateReply(exp: nil, now: nil))
        for reply in ["", "x", "[]", "{", #"{"a":1,"a":2}"#, #"{"a":1}"#, "null", " "] {
            #expect(throws: CallMessageError.self, "\(reply)") { _ = try VaultApi.updateReply(Array(reply.utf8), .answer) }
        }
        #expect(throws: CallMessageError.self) { _ = try VaultApi.updateReply([], .offer) }
    }

    // An ok reply with no body at all is read as `{}` by `VaultMessage.body`: for call.update it is no reply. (The device layer
    // refuses such a reply itself; the check is the second lock.)
    @Test func aReplyWithNoBodyIsNoReply() throws {
        func reply(_ body: [UInt8], status: String = Inner.statusOK) -> VaultMessage {
            VaultMessage(inner: Inner(id: Ulid.new(), type: "call.update", ts: Date(), re: Ulid.new(), status: status, body: body))
        }
        #expect(throws: CallMessageError.self) { _ = try VaultApi.updateReplyBody(reply([])) }
        #expect(try VaultApi.updateReplyBody(reply(Array("{}".utf8))) == Array("{}".utf8))
        #expect(throws: VaultOpError.self) { _ = try VaultApi.updateReplyBody(reply([], status: Inner.statusError)) }
    }

    // What an update is called in a log line holds neither the SDP nor a key nor a signature.
    @Test func anUpdateAndItsEventAreRedactedWhateverWayTheyAreWritten() async throws {
        let (d, v) = try await pairedDevice(store: InMemoryDeviceStateStore(), secrets: try DeviceSecrets.generate())
        let api = VaultApi(device: d)
        let peer = try CallPeer()
        let callId = Ulid.new()
        let event = try await updateEvent(d, v, by: peer, callId: callId, parties: try CallWire.Parties(caller: v.ik.publicKey, callee: peer.vault.publicKey))
        let u = try api.callUpdateVerified(event, pinnedFingerprint: peer.pinned, caller: true)
        let ev = CallEvent.update(event)
        for text in ["\(u)", String(reflecting: u), "\(ev)", String(reflecting: ev), String(dumping: u), String(dumping: ev)] {
            #expect(!text.contains("v=0") && !text.contains("opus") && !text.contains("device_sig") && !text.contains("update_sig"), "\(text)")
            #expect(!text.contains(Base64s.encodeStd(peer.device.publicKey)), "no key")
        }
    }

    @Test func anUpdateEventIsACallEventForItsCall() async throws {
        let (d, v) = try await pairedDevice(store: InMemoryDeviceStateStore(), secrets: try DeviceSecrets.generate())
        let peer = try CallPeer()
        let callId = Ulid.new()
        let event = try await updateEvent(d, v, by: peer, callId: callId, parties: try CallWire.Parties(caller: v.ik.publicKey, callee: peer.vault.publicKey))
        let events = callEventsIn(AsyncStream<VaultMessage> { $0.yield(event); $0.finish() })
        var got: [CallEvent] = []
        for try await e in events { got.append(e) }
        #expect(got.count == 1 && got[0].updateCallId == callId && "\(got[0])" == "CallEvent(update)")
        #expect(callEventTypes.contains("call.update"))
    }
}

private extension String {
    init(dumping value: some Any) {
        var out = ""
        dump(value, to: &out)
        self = out
    }
}

// swiftlint:enable line_length
