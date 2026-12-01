import Foundation
import VettIDCrypto

// `call.update` (VAULT-MESSAGING 0.98.0 §10.10 "Changing a call", C4): a new SDP offer or answer inside an active call, for an
// ICE restart or to add or drop video. This file has the wire format and its checks only: what the device does with an update
// (the sequence, the glare, the timers, the media) is not here. An update carries no share, `suites`, `suite` or `confirm`:
// the call's keys stay those of the call.

/// Whether a `call.update` is an offer or an answer.
public enum CallUpdateRole: String, Sendable, Equatable {
    case offer
    case answer

    /// The role of the signed transcript (``CallWire/roleUpdateOffer``, ``CallWire/roleUpdateAnswer``).
    var signedRole: String { self == .offer ? CallWire.roleUpdateOffer : CallWire.roleUpdateAnswer }
}

/// What a vault answers to a device's `call.update`: an offer gets `{exp, now}` once the vault has accepted it, an answer `{}`.
/// Both times are the vault's clock: a device counts `exp` − `now` from the moment it receives them (§10.10 "What a device does").
public struct CallUpdateReply: Equatable, Sendable {
    /// For an offer, when it expires (the vault's clock); nil for an answer.
    public let exp: Date?
    /// For an offer, the vault's clock when it accepted it; nil for an answer.
    public let now: Date?
}

/// The vault refused a device's `call.update` (VAULT-MESSAGING §10.10 "What a vault checks before it relays"). Any other error
/// of the request (no answer, a locked vault, an `internal` error) is thrown as it is.
public enum CallUpdateRefused: Error, Equatable, Sendable, CustomStringConvertible {
    /// No such call for this device: it does not exist, is not active, or is another device's.
    case notFound
    /// The body or the signature was refused, or the form 1 call cannot be updated, or the `seq` is wrong. [highest]: for a stale
    /// `seq`, the highest the vault has accepted, so that the device catches up.
    case badRequest(highest: Int?)
    /// An offer is open.
    case busy
    /// The rate cap: [max] offers in 10 minutes.
    case limit(max: Int)
    /// A vault release without `call.update`.
    case unsupportedType
    /// Refused here, nothing sent: the call is in form 1, which has no `caller_ik` and `callee_ik` to sign under (VAULT-MESSAGING
    /// §10.10 "Who may send it"; the vault would answer `bad_request`).
    case formOneCall

    public var description: String {
        switch self {
        case .notFound: "call.update refused: not_found"
        case .badRequest: "call.update refused: bad_request"
        case .busy: "call.update refused: busy"
        case .limit: "call.update refused: limit"
        case .unsupportedType: "call.update refused: unsupported_type"
        case .formOneCall: "call.update not sent: a form 1 call cannot be updated"
        }
    }

    /// The refusal [e] says, or nil for an error that is none of ``CallUpdateRefused``'s.
    init?(_ e: VaultOpError) {
        let o = e.body.map(VaultJSON.object)
        switch e.code {
        case "not_found": self = .notFound
        case "busy": self = .busy
        case "unsupported_type": self = .unsupportedType
        case "bad_request":
            let h = o.flatMap { try? $0.optUint("highest", min: 0, max: UInt64(CallWire.maxUpdateSeq)) }.flatMap { $0 }
            self = .badRequest(highest: h.map(Int.init))
        case "limit":
            guard let o, VaultJSON.string(o, "limit") == "call_updates",
                  let m = try? o.uint("max", min: 1, max: 1 << 16) else { return nil }
            self = .limit(max: Int(m))
        default: return nil
        }
    }
}

/// A `call.update` from the peer, **verified**: the signatures check under the connection's key as the app shows it. It holds an
/// SDP (addresses): ``description`` shows none.
public struct CallUpdate: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public let callId: String
    public let seq: Int
    public let role: CallUpdateRole
    /// In an offer the media the call has if the offer is accepted, in an answer the media it accepts.
    public let media: String
    public let sdp: String
    /// The peer device that signed it. It is not yet known to be the call's other device: the caller checks it equals the
    /// `device_ik` that signed the call's offer or answer (``IncomingCall/peerDeviceIk``, ``AcceptedCall/peerDeviceIk``).
    public let deviceIk: [UInt8]
    /// An offer's `exp` and the vault's `now` (§10.10): both, or neither for an answer.
    public let exp: Date?
    public let now: Date?

    public var description: String { "CallUpdate(\(callId), \(role.rawValue) \(seq), \(media))" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [:]) }
}

extension CallEvent {
    /// For an update, the call it names; not yet verified.
    public var updateCallId: String? {
        guard case .update(let m) = self else { return nil }
        return VaultJSON.string(m.object, "call_id")
    }
}

extension VaultApi {
    /// The members an update must not carry (§10.10: no share, no `suites`, no `suite`, no `confirm`): a device that finds one
    /// ignores the update and does not use its SDP. Any other unknown member is ignored (§10.1).
    private static let updateForbiddenMembers: Set<String> = [
        "ek", "enc", "ek_sig", "enc_sig", "ek_sig2", "device_sig2", "vault_sig2", "suites", "suite", "offered", "confirm",
    ]

    /// How far ahead an offer's `exp` may be: the 90 s of §10.10 "What a vault checks before it relays", check 3.
    private static let maxUpdateAhead: TimeInterval = 90

    private static func checkUpdateFields(_ seq: Int, _ media: String, _ sdp: String) throws {
        guard (1...CallWire.maxUpdateSeq).contains(seq) else { throw CallMessageError("update seq") }
        guard media == CallWire.mediaAudio || media == CallWire.mediaVideo else { throw CallMessageError("update media") }
        // 1 byte to 32 KiB; "Sections" limits what it holds, which is the media layer's.
        guard !sdp.isEmpty, sdp.utf8.count <= CallLimits.maxSdp else { throw CallMessageError("update sdp size") }
    }

    /// `exp` after `now` and at most ``maxUpdateAhead`` after it, both the vault's clock.
    private static func checkUpdateTimes(_ exp: Date, _ now: Date) throws {
        let ahead = exp.timeIntervalSince(now)
        guard ahead > 0, ahead <= maxUpdateAhead else { throw CallMessageError("update exp") }
    }

    /// `call.update`: this device's [role] message for the active call [callId], with this device's SDP [sdp]. [peerIk] is the
    /// connection's identity key as this device's vault gives it, [caller] whether this device placed the call: with this
    /// device's own vault key they are the call's two members (`caller_ik`, `callee_ik`), as in form 2. The device signs
    /// `update_sig` (not the SDP). The reply: an offer's `{exp, now}` once the vault accepted it, an answer's `{}`.
    /// Throws ``CallUpdateRefused`` for the vault's refusals, ``CallMessageError`` for an input that is not allowed (nothing is
    /// sent) or a reply that does not read. [innerID]: the retransmission of the same request (§10.10 "What a device does"
    /// asks for one, with the same inner `id`).
    public func callUpdate( // swiftlint:disable:this function_parameter_count
        callId: String, seq: Int, role: CallUpdateRole, media: String, sdp: String, peerIk: [UInt8], caller: Bool,
        timeout: TimeInterval? = nil, innerID: String? = nil
    ) async throws -> CallUpdateReply {
        guard Ulid.isValid(callId) else { throw CallMessageError("call_id") }
        try Self.checkUpdateFields(seq, media, sdp)
        let parties = try checked("call parties") {
            let own = try device.vaultIdentityKey()
            return caller ? try CallWire.Parties(caller: own, callee: peerIk) : try CallWire.Parties(caller: peerIk, callee: own)
        }
        let mu = try checked("update") {
            try CallWire.updateMessage(role: role.signedRole, callId: callId, seq: seq, media: media, parties: parties)
        }
        let body = JsonBuilder().string("call_id", callId).uint("seq", UInt64(seq)).string("role", role.rawValue).string("media", media)
            .string("sdp", sdp).base64("update_sig", try device.signCallUpdate(mu))
        let reply: [UInt8]
        do {
            let r = try await device.request("call.update", body: body.bytes(), timeout: timeout, innerID: innerID)
            reply = try Self.updateReplyBody(r)
        } catch let e as VaultOpError {
            throw CallUpdateRefused(e) ?? e
        }
        return try Self.updateReply(reply, role)
    }

    /// The body of an ok reply, or the refusal. An empty body is read as `{}` by `VaultMessage.body`: for this request it is no reply.
    static func updateReplyBody(_ r: VaultMessage) throws -> [UInt8] {
        let body = try VaultDevice.okBody("call.update", r)
        guard !r.inner.body.isEmpty else { throw CallMessageError("update reply") }
        return body
    }

    /// The vault's reply, read strictly: an empty or unreadable one is no `{}`.
    static func updateReply(_ reply: [UInt8], _ role: CallUpdateRole) throws -> CallUpdateReply {
        try updateReply(try checked("update reply") { try StrictJson.parseObject(reply) }, role)
    }

    private static func updateReply(_ o: JsonObject, _ role: CallUpdateRole) throws -> CallUpdateReply {
        switch role {
        case .answer:
            // (chosen; not in the spec) Strictly `{}`.
            guard o.members.isEmpty else { throw CallMessageError("update reply") }
            return CallUpdateReply(exp: nil, now: nil)
        case .offer:
            // (chosen; not in the spec) The reply is read strictly: exactly `{exp, now}`, and `exp` after `now` by at most 90 s
            // (the bound of a peer offer's `exp`; the spec gives the reply `exp` as the vault's clock plus 30 s).
            guard Set(o.members.map(\.name)) == ["exp", "now"] else { throw CallMessageError("update reply") }
            let exp = try checked("exp") { try Timestamps.parseMillis(try o.need("exp")) }
            let now = try checked("now") { try Timestamps.parseMillis(try o.need("now")) }
            try checkUpdateTimes(exp, now)
            return CallUpdateReply(exp: exp, now: now)
        }
    }

    /// Checks a `call.update` event from the peer, as `call.answer`'s is: the shape (every member known and typed, an offer with
    /// `exp` and `now` and an answer with neither, the SDP's size, `seq` 1 to 65,535), `peer_ik` against [pinnedFingerprint] (the
    /// connection's identity as the app shows it, rule 6), the two members of the call from this device's records ([caller]:
    /// whether this device placed the call), and the signatures: `vault_sig` under `peer_ik`, `device_sig` under `device_ik`.
    /// Throws ``CallMessageError`` for an update that must not be used: nothing of it is. That `device_ik` is the call's peer
    /// device is for the caller of this to check (``VaultCallSignalling`` does).
    public func callUpdateVerified(_ event: VaultMessage, pinnedFingerprint: String, caller: Bool) throws -> CallUpdate {
        let o = event.object
        guard !o.members.contains(where: { Self.updateForbiddenMembers.contains($0.name) }) else {
            throw CallMessageError("update carries a share, suites, a suite or a confirm")
        }
        let callId = try o.callId()
        let seq = try checked("update seq") { Int(try o.uint("seq", min: 1, max: UInt64(CallWire.maxUpdateSeq))) }
        guard let role = CallUpdateRole(rawValue: try o.need("role")) else { throw CallMessageError("update role") }
        let media = try o.need("media")
        let sdp = try o.need("sdp")
        try Self.checkUpdateFields(seq, media, sdp)
        let exp = try o.optTime("exp")
        let now = try o.optTime("now")
        guard (role == .offer) == (exp != nil && now != nil), (exp == nil) == (now == nil) else { throw CallMessageError("update exp") }
        if let exp, let now { try Self.checkUpdateTimes(exp, now) }
        let deviceIk = try o.b64("device_ik", Suite.ed25519PublicSize)
        try checked("call update") {
            let peerIk = try peerIkOf(o, pinnedFingerprint)
            let own = try device.vaultIdentityKey()
            let parties = caller ? try CallWire.Parties(caller: own, callee: peerIk) : try CallWire.Parties(caller: peerIk, callee: own)
            try CallWire.verifyUpdate(
                vaultIk: peerIk, deviceIk: deviceIk,
                message: try CallWire.updateMessage(role: role.signedRole, callId: callId, seq: seq, media: media, parties: parties),
                deviceSig: try o.b64("device_sig", Suite.ed25519SignatureSize), vaultSig: try o.b64("vault_sig", Suite.ed25519SignatureSize)
            )
        }
        return CallUpdate(callId: callId, seq: seq, role: role, media: media, sdp: sdp, deviceIk: deviceIk, exp: exp, now: now)
    }
}

private extension JsonObject {
    /// An optional vault timestamp: absent is nil, present and not a timestamp does not read.
    func optTime(_ k: String) throws -> Date? {
        guard has(k) else { return nil }
        return try checked(k) { try Timestamps.parseMillis(try need(k)) }
    }
}
