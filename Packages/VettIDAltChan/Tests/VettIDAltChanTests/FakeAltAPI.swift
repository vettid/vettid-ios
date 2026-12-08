import CryptoKit
import Foundation
import Testing
@testable import VettIDAltChan
import VettIDAltChanTesting
import VettIDAttestation
import VettIDCrypto
import VettIDRelay
import VettIDTesting

// Fixtures stay on one line each.
// swiftlint:disable line_length

/// The fake member API and its enclaves, with the switches the flow tests use.
final class FakeAltAPI: @unchecked Sendable {
    let server = FakeHTTPServer()
    let signer = P256.Signing.PrivateKey()
    let lock = NSLock()
    var enclaves: [FakeEnclave]
    var manifestSerial: UInt64 = 7
    var instanceMovedFirst = false
    var manifestFailFirst = false
    var enrolledVaultIDs: [String] = []
    var requests: [(path: String, body: [UInt8])] = []
    var slots: [String: String] = [:]
    var polled: Set<String> = []
    var resultFor: ((String, Inner) -> String?)?
    /// The next slots, in order, answer this instead of the sealed result: "expired", or "etk" (done, `etk_unknown`).
    var slotOverrides: [String] = []
    /// A clear code the host adds beside the sealed result (`recovery_registered`).
    var slotCode: String?
    /// The manifest route answers this status instead of the manifest.
    var manifestStatus: Int?
    /// The next manifest fetches, in order, answer these statuses (nil: the manifest) instead of [manifestStatus].
    var manifestStatuses: [Int?] = []
    /// The served manifest carries this log's `tlog` (and a low-s `sig`) while [tlogServed].
    var releaseLog: TestReleaseLogServing?
    var tlogServed = true
    /// The next manifest fetches served without `tlog`.
    var tlogMissingFetches = 0
    weak var party: TestParty?

    init(_ enclaves: [FakeEnclave]) { self.enclaves = enclaves }

    var manifestKey: ManifestKey { get throws { try ManifestKey(spki: Array(signer.publicKey.derRepresentation)) } }

    func served(tlog: Bool? = nil) throws -> [UInt8] {
        let entry = JsonBuilder().uint("release", 3).string("pcr0", FakeEnclave.pcr0).string("pcr1", String(repeating: "11", count: 48)).string("pcr2", String(repeating: "22", count: 48)).string("seal_key", "arn:aws:kms:us-east-1:000000000000:key/test").string("status", "active").string("published_at", "2026-09-01T00:00:00Z").string("notes", "https://vettid.org/releases/3").build()
        let m = JsonBuilder().uint("v", 1).uint("serial", manifestSerial).string("issued_at", "2026-10-02T12:00:00Z").raw("releases", JsonBuilder.array([entry])).bytes()
        var sig = Array(try signer.signature(for: Array(ReleaseManifest.label.utf8) + [0] + m).rawRepresentation)
        guard let releaseLog else { return JsonBuilder().base64("manifest", m).base64("sig", sig).string("key_id", try manifestKey.keyID).bytes() }
        sig = TestReleaseLogServing.lowS(sig)
        let doc = JsonBuilder().base64("manifest", m).base64("sig", sig).string("key_id", try manifestKey.keyID)
        return (tlog ?? tlogServed ? doc.base64("tlog", try releaseLog.bundle(m, manifestKey: signer)) : doc).bytes()
    }

    func start() {
        server.handle { [weak self] r in self?.answer(r) ?? .empty(500) }
    }

    private func answer(_ r: FakeHTTPServer.Request) -> FakeHTTPServer.Answer {
        lock.withLock {
            requests.append((r.path, r.body))
            if r.path == MemberApiClient.manifestPath {
                let status = manifestStatuses.isEmpty ? manifestStatus : manifestStatuses.removeFirst()
                if let s = status { return .json(s, #"{"error":"x"}"#) }
                let withTlog = tlogServed && tlogMissingFetches == 0
                tlogMissingFetches = max(0, tlogMissingFetches - 1)
                return (try? served(tlog: withTlog)).map { .bytes(200, $0) } ?? .empty(500)
            }
            guard let e = enclaves.first else { return .json(503, #"{"error":"vault_unavailable"}"#) }
            switch r.path {
            case "/api/vault/enclave":
                return .json(200, #"{"instance_id":"\#(e.instanceID)","release":"\#(FakeEnclave.pcr0)","descriptor":"\#(Base64s.encodeStd(e.descriptor))","attestation":"AA=="}"#)
            case "/api/vault/enroll", "/api/vault/unlock":
                return sealed(r, e, enroll: r.path.hasSuffix("enroll"))
            case "/api/vault/recovery/register":
                return sealed(r, e, enroll: false, type: AltResults.typeRecoveryResult)
            case "/api/vault/lock":
                let rid = (try? StrictJson.parseObject(r.body).string("request_id")) ?? ""
                slots[rid] = #"{"status":"done"}"#
                return .json(202, "{}")
            case let p where p.hasPrefix("/api/vault/requests/"):
                // The first poll of each slot is still queued (the enclave has not answered yet).
                let rid = String(p.split(separator: "/").last ?? "")
                if polled.insert(rid).inserted { return .json(200, #"{"status":"queued"}"#) }
                return .json(200, slots.removeValue(forKey: rid) ?? #"{"status":"expired"}"#)
            default:
                return .json(404, #"{"error":"not_found"}"#)
            }
        }
    }

    private func sealed(_ r: FakeHTTPServer.Request, _ e: FakeEnclave, enroll: Bool, type recovery: String? = nil) -> FakeHTTPServer.Answer {
        guard let o = try? StrictJson.parseObject(r.body), let iid = try? o.string("instance_id"), let rid = try? o.string("request_id"),
              let env = try? Base64s.decodeStd(try o.string("envelope")), let kem = party?.kem.publicKey
        else { return .json(400, #"{"error":"bad_request"}"#) }
        guard iid == e.instanceID else { return .json(409, #"{"error":"instance_moved","code":"instance_moved"}"#) }
        if instanceMovedFirst {
            instanceMovedFirst = false
            enclaves.removeFirst()
            return .json(409, #"{"error":"instance_moved","code":"instance_moved"}"#)
        }
        guard env.count == AltChannel.requestEnvelopeSize, let inner = try? e.open(env), inner.id == rid else { return .json(400, #"{"error":"bad_request"}"#) }
        if enroll, let vid = try? o.string("vault_id") { enrolledVaultIDs.append(vid) }
        let result = answer(r.path, inner, enroll: enroll, recovery: recovery != nil)
        let type = recovery ?? (enroll ? AltResults.typeEnrollResult : AltResults.typeUnlockResult)
        guard let sealed = try? FakeEnclave.sealResult(kem, type, rid, result) else { return .empty(500) }
        if !slotOverrides.isEmpty {
            slots[rid] = slotOverrides.removeFirst() == "expired" ? #"{"status":"expired"}"# : #"{"status":"done","code":"etk_unknown"}"#
        } else {
            let code = slotCode.map { #","code":"\#($0)""# } ?? ""
            slots[rid] = #"{"status":"done","envelope":"\#(Base64s.encodeStd(sealed))"\#(code)}"#
        }
        return .json(202, #"{"vault_id":"0123456789abcdef0123456789abcdef","request_id":"\#(rid)"}"#)
    }

    /// The sealed result of one request.
    private func answer(_ path: String, _ inner: Inner, enroll: Bool, recovery: Bool) -> String {
        if manifestFailFirst {
            manifestFailFirst = false
            return enroll ? #"{"ok":false,"code":"manifest"}"# : #"{"ok":false,"code":"manifest","header_seq":0,"retry_after":0}"#
        }
        if let custom = resultFor?(path, inner) { return custom }
        if recovery { return #"{"ok":true}"# }
        if enroll { return #"{"ok":true,"vault_id":"0123456789abcdef0123456789abcdef"}"# }
        return #"{"ok":true,"state_seq":5,"header_seq":3,"token":"v4.public.t","release":"\#(FakeEnclave.pcr0)","release_number":3,"release_status":"active","manifest_serial":\#(manifestSerial)}"#
    }

    /// The request bodies the enclave opened, by path.
    func openedBodies(_ path: String) throws -> [JsonObject] {
        let (reqs, e) = lock.withLock { (requests.filter { $0.path == path }, enclaves) }
        return try reqs.compactMap { req in
            let o = try StrictJson.parseObject(req.body)
            let env = try Base64s.decodeStd(try o.string("envelope"))
            for enc in e { if let inner = try? enc.open(env) { return try StrictJson.parseObject(inner.body) } }
            return nil
        }
    }
}

// swiftlint:enable line_length
