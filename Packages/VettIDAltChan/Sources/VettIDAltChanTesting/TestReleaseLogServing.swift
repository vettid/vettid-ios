import CryptoKit
import Foundation
import VettIDAttestation
import VettIDCrypto

// swiftlint:disable line_length

/// TEST ONLY: a synthetic Rekor v1 log of one entry for the flows' and the phone's tests (VAULT-MESSAGING §11.10.1): its TrustedRoot,
/// pinned as a channel's values are, and the `tlog` bundle of a manifest signed by [manifestKey]: a DSSE envelope over
/// the manifest bytes, its `dsse` 0.0.1 entry as the only leaf of the tree, the checkpoint and the signed entry timestamp.
/// Its keys are made by the test; nothing here is a Sigstore or VettID key. VettIDAttestation's tests cover each failure.
public struct TestReleaseLogServing: Sendable {
    public let logKey = P256.Signing.PrivateKey()
    public let host = "rekor.sigstage.dev"
    public let logIndex: UInt64 = 987_654_321
    public let integratedTime: UInt64 = 1_796_000_000
    public static let payloadType = "application/vnd.vettid.pcr-manifest+json"

    public init() {}

    public var logID: [UInt8] { Bytes.sha256(Array(logKey.publicKey.derRepresentation)) }

    public func pins(fromSerial: UInt64 = 1) throws -> ReleaseLogPins {
        let root = """
        {"mediaType":"\(ReleaseLogRoot.mediaType)","tlogs":[{"baseUrl":"https://\(host)","hashAlgorithm":"SHA2_256","publicKey":{"rawBytes":"\(Base64s.encodeStd(Array(logKey.publicKey.derRepresentation)))","keyDetails":"PKIX_ECDSA_P256_SHA_256","validFor":{"start":"2021-01-01T00:00:00Z"}},"logId":{"keyId":"\(Base64s.encodeStd(logID))"}}],"ctlogs":[],"certificateAuthorities":[],"timestampAuthorities":[]}
        """
        return ReleaseLogPins(root: try ReleaseLogRoot(json: Array(root.utf8)), host: host, fromSerial: fromSerial)
    }

    /// The `tlog` bundle of [manifest] signed by [manifestKey].
    public func bundle(_ manifest: [UInt8], manifestKey: P256.Signing.PrivateKey) throws -> [UInt8] {
        let pae = Array("DSSEv1 \(Self.payloadType.utf8.count) \(Self.payloadType) \(manifest.count) ".utf8) + manifest
        let envSig = Self.der(Self.lowS(Array(try manifestKey.signature(for: pae).rawRepresentation)))
        let pem = Self.pem(Array(manifestKey.publicKey.derRepresentation))
        let body = Array("""
        {"apiVersion":"0.0.1","kind":"dsse","spec":{"envelopeHash":{"algorithm":"sha256","value":"\(String(repeating: "0", count: 64))"},"payloadHash":{"algorithm":"sha256","value":"\(Bytes.hex(Bytes.sha256(manifest)))"},"signatures":[{"signature":"\(Base64s.encodeStd(envSig))","verifier":"\(Base64s.encodeStd(pem))"}]}}
        """.utf8)
        // One leaf: the root is the leaf hash, the proof empty.
        let root = Bytes.sha256([0], body)
        let note = "\(host) - 2605736670972794746\n1\n\(Base64s.encodeStd(root))\n"
        let cpSig = Array(logID.prefix(4)) + Self.der(Self.lowS(Array(try logKey.signature(for: Array(note.utf8)).rawRepresentation)))
        let checkpoint = note + "\n— \(host) \(Base64s.encodeStd(cpSig))\n"
        let setMessage = "{\"body\":\"\(Base64s.encodeStd(body))\",\"integratedTime\":\(integratedTime),\"logID\":\"\(Bytes.hex(logID))\",\"logIndex\":\(logIndex)}"
        let set = Self.der(Self.lowS(Array(try logKey.signature(for: Array(setMessage.utf8)).rawRepresentation)))
        let cpJson = "\"" + checkpoint.replacingOccurrences(of: "\n", with: "\\n") + "\""
        let entry = """
        {"logIndex":"\(logIndex)","logId":{"keyId":"\(Base64s.encodeStd(logID))"},"kindVersion":{"kind":"dsse","version":"0.0.1"},"integratedTime":"\(integratedTime)","inclusionPromise":{"signedEntryTimestamp":"\(Base64s.encodeStd(set))"},"inclusionProof":{"logIndex":"0","rootHash":"\(Base64s.encodeStd(root))","treeSize":"1","hashes":[],"checkpoint":{"envelope":\(cpJson)}},"canonicalizedBody":"\(Base64s.encodeStd(body))"}
        """
        return Array("""
        {"mediaType":"application/vnd.dev.sigstore.bundle.v0.3+json","verificationMaterial":{"publicKey":{"hint":""},"tlogEntries":[\(entry)]},"dsseEnvelope":{"payloadType":"\(Self.payloadType)","signatures":[{"sig":"\(Base64s.encodeStd(envSig))","keyid":""}]}}
        """.utf8)
    }

    /// [served] (`manifest`, `sig`, `key_id`, signed by [manifestKey]) as served with this log's `tlog`, its signature
    /// made low-s.
    public func logged(_ served: [UInt8], manifestKey: P256.Signing.PrivateKey) throws -> [UInt8] {
        let s = try ServedManifest.parse(served)
        let tlog = try bundle(s.manifestBytes, manifestKey: manifestKey)
        return JsonBuilder().base64("manifest", s.manifestBytes).base64("sig", Self.lowS(s.sig)).string("key_id", s.keyID).base64("tlog", tlog).bytes()
    }

    // MARK: Helpers

    /// P-256's group order n.
    static let order: [UInt8] = [
        0xFF, 0xFF, 0xFF, 0xFF, 0x00, 0x00, 0x00, 0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
        0xBC, 0xE6, 0xFA, 0xAD, 0xA7, 0x17, 0x9E, 0x84, 0xF3, 0xB9, 0xCA, 0xC2, 0xFC, 0x63, 0x25, 0x51,
    ]

    /// r || s with s ≤ n/2 (n − s otherwise).
    public static func lowS(_ raw: [UInt8]) -> [UInt8] {
        let s = Array(raw[32...])
        // s ≤ n/2 ⇔ 2s ≤ n.
        var doubled = [UInt8](repeating: 0, count: 33)
        var carry = 0
        for i in stride(from: 31, through: 0, by: -1) {
            let v = Int(s[i]) * 2 + carry
            doubled[i + 1] = UInt8(v & 0xFF)
            carry = v >> 8
        }
        doubled[0] = UInt8(carry)
        if doubled.lexicographicallyPrecedes([0] + order) || doubled == [0] + order { return raw }
        var out = [UInt8](repeating: 0, count: 32)
        var borrow = 0
        for i in stride(from: 31, through: 0, by: -1) {
            var d = Int(order[i]) - Int(s[i]) - borrow
            borrow = d < 0 ? 1 : 0
            if d < 0 { d += 256 }
            out[i] = UInt8(d)
        }
        return Array(raw[..<32]) + out
    }

    /// Strict DER of r || s.
    static func der(_ raw: [UInt8]) -> [UInt8] {
        func int(_ v: [UInt8]) -> [UInt8] {
            var b = Array(v.drop { $0 == 0 })
            if b.isEmpty { b = [0] }
            if b[0] & 0x80 != 0 { b.insert(0, at: 0) }
            return [0x02, UInt8(b.count)] + b
        }
        let body = int(Array(raw[..<32])) + int(Array(raw[32...]))
        return [0x30, UInt8(body.count)] + body
    }

    static func pem(_ der: [UInt8]) -> [UInt8] {
        let b64 = Base64s.encodeStd(der)
        var lines: [String] = []
        var i = b64.startIndex
        while i < b64.endIndex {
            let j = b64.index(i, offsetBy: 64, limitedBy: b64.endIndex) ?? b64.endIndex
            lines.append(String(b64[i..<j]))
            i = j
        }
        return Array("-----BEGIN PUBLIC KEY-----\n\(lines.joined(separator: "\n"))\n-----END PUBLIC KEY-----\n".utf8)
    }
}

// swiftlint:enable line_length
