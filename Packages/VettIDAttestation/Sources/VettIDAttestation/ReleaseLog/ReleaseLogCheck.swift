import CryptoKit
import Foundation
import VettIDCrypto

/// The values a build pins for its channel's release log (VAULT-MESSAGING §11.10.1 "What is pinned"): built in, never
/// fetched, changed only by an app release.
public struct ReleaseLogPins: Sendable {
    public let root: ReleaseLogRoot
    /// The channel's Rekor v1 host: `rekor.sigstore.dev` in production, `rekor.sigstage.dev` in staging. Only the
    /// root's `tlogs[]` whose `baseUrl` is exactly `https://` and this host are accepted.
    public let host: String
    /// The channel's cutover serial `C` (production: 1).
    public let fromSerial: UInt64

    public init(root: ReleaseLogRoot, host: String, fromSerial: UInt64) {
        self.root = root
        self.host = host
        self.fromSerial = fromSerial
    }
}

/// The verified entry, kept with the manifest that verification used for the attestation screen's "Logged publicly"
/// line (VAULT-MESSAGING §11.10.1 "What is kept").
public struct LoggedEntry: Sendable, Equatable {
    public let host: String
    /// The log's ID (`logId.keyId`, SHA-256 of its key's SubjectPublicKeyInfo DER), which with the host names the log.
    public let logID: [UInt8]
    /// The entry's global log index.
    public let logIndex: UInt64
    public let integratedTime: Date

    /// An entry as the check returned it, or as the phone stored it with the verification record.
    public init(host: String, logID: [UInt8], logIndex: UInt64, integratedTime: Date) {
        self.host = host
        self.logID = logID
        self.logIndex = logIndex
        self.integratedTime = integratedTime
    }
}

/// The release log check (VAULT-MESSAGING §11.10.1, 0.99.0; VAULT-RELEASES §7.1; IOS-PLAN §4.22): a manifest is
/// trusted only with a DSSE envelope over its bytes, signed by the manifest key, whose Rekor v1 `dsse` 0.0.1 entry is
/// included in a log the pinned root accepts. Checked offline; the phone's clock is not used. Runs after the manifest's
/// signature, format and serial rule, before the serial is stored or the manifest is used.
public struct ReleaseLogCheck: Sendable {
    public static let payloadType = "application/vnd.vettid.pcr-manifest+json"

    private let pins: ReleaseLogPins
    private let manifestKeys: [ManifestKey]

    public init(pins: ReleaseLogPins, manifestKeys: [ManifestKey]) {
        self.pins = pins
        self.manifestKeys = manifestKeys
    }

    /// Checks [served], whose manifest [manifest] (parsed from `served`'s own bytes) already verified under its
    /// signature, format and serial rule.
    public func check(_ served: ServedManifest, manifest: ReleaseManifest) throws(ReleaseLogFailure) -> LoggedEntry {
        // 1. A low-s `sig` under a pinned key (line 1), then the serial (line 2): line 1 is judged first, so a document
        // with both faults fails line 1.
        guard EcdsaDer.isLowS(served.sig) else { throw .manifestSigHighS }
        guard let key = manifestKeys.first(where: { Bytes.constantTimeEquals(Array($0.keyID.utf8), Array(served.keyID.utf8)) })
        else { throw .manifestKeyUnknown }
        let bytes = served.manifestBytes
        guard manifest.bytes == bytes else { throw .manifestMismatch }
        guard manifest.serial >= pins.fromSerial else { throw .serialBelowCutover }

        // 2. The bundle.
        let bundle = try LogBundle.parse(try tlogBytes(served.tlog))
        let e = bundle.entry

        // 3. The envelope, with its payload set to the manifest bytes.
        let envelopeSignature = try Self.checkEnvelope(bundle, manifest: bytes, key: key)

        // 4. The entry is this envelope.
        try Self.checkBody(e, manifest: bytes, key: key, envelopeSignature: envelopeSignature)

        // 5. The log.
        return try checkLog(e)
    }

    /// Step 3: the envelope's one low-s signature verifies over PAE under the manifest key; returns its DER bytes.
    private static func checkEnvelope(_ bundle: LogBundle, manifest: [UInt8], key: ManifestKey) throws(ReleaseLogFailure) -> [UInt8] {
        guard bundle.payloadType.sameBytes(payloadType) else { throw .payloadType }
        guard bundle.signatures.count == 1 else { throw .envelopeSignatureCount }
        let der = bundle.signatures[0]
        guard let raw = EcdsaDer.raw(der) else { throw .envelopeSignatureEncoding }
        guard EcdsaDer.isLowS(raw) else { throw .envelopeSignatureHighS }
        guard let sig = try? P256.Signing.ECDSASignature(rawRepresentation: raw),
              key.publicKey.isValidSignature(sig, for: pae(payloadType, manifest))
        else { throw .envelopeSignatureInvalid }
        return der
    }

    /// Step 5: the entry is in a log the pinned root accepts, under its key: inclusion, the checkpoint and the SET,
    /// and the key valid at the integrated time.
    private func checkLog(_ e: LogBundle.Entry) throws(ReleaseLogFailure) -> LoggedEntry {
        let listed = pins.root.logs.filter { $0.logID == e.logID }
        guard !listed.isEmpty else { throw .logUnknown }
        guard let log = listed.first(where: { $0.baseUrl.sameBytes("https://" + pins.host) }) else { throw .logNotAccepted }
        guard let logKey = log.key else { throw .logKeyUnsupported }
        guard let root = Merkle.root(leaf: Merkle.leafHash(e.body), index: e.proofIndex, size: e.treeSize, path: e.hashes),
              root == e.rootHash
        else { throw .inclusionProof }
        let cp = try Checkpoint.parse(e.checkpoint)
        guard cp.size == e.treeSize, cp.rootHash == e.rootHash else { throw .checkpointMismatch }
        try cp.verify(host: pins.host, key: logKey, spki: log.spki)
        guard EcdsaDer.verify(der: e.signedEntryTimestamp, message: Self.setMessage(e), key: logKey) else {
            throw .signedEntryTimestamp
        }
        let time = Date(timeIntervalSince1970: TimeInterval(e.integratedTime))
        guard log.isValid(at: time) else { throw .logKeyNotValidAtTime }
        return LoggedEntry(host: pins.host, logID: e.logID, logIndex: e.logIndex, integratedTime: time)
    }

    /// The decoded `tlog`, which must be a base64 string.
    private func tlogBytes(_ v: JsonValue?) throws(ReleaseLogFailure) -> [UInt8] {
        guard let v else { throw .tlogMissing }
        guard case .string(_, let s) = v else { throw .bundleMalformed }
        // A decoded bundle over the limit needs more than 4/3 × 16,384 characters.
        guard s.utf8.count <= (LogBundle.maxBytes + 2) / 3 * 4 else { throw .tlogTooLarge }
        guard let b = try? Base64s.decodeStd(s) else { throw .bundleMalformed }
        return b
    }

    /// Step 4: the canonicalized body is a Rekor v1 `dsse` 0.0.1 entry of this envelope under this key.
    private static func checkBody(
        _ e: LogBundle.Entry, manifest: [UInt8], key: ManifestKey, envelopeSignature: [UInt8]
    ) throws(ReleaseLogFailure) {
        // Each fault is named as the reference check of vettid.org `testdata/release-log/` names it: a body that is not
        // a JSON object of kind `dsse` is the entry's kind; a missing part of `spec` is that part's own failure.
        guard let body = try? StrictJson.parseObject(e.body), (try? body.string("kind"))?.sameBytes("dsse") == true else {
            throw .entryKind
        }
        guard (try? body.string("apiVersion"))?.sameBytes("0.0.1") == true else { throw .entryApiVersion }
        // The bundle's own `kindVersion` names the body's kind and version (a strict v0.3 bundle, step 2).
        guard e.kind.sameBytes("dsse"), e.version.sameBytes("0.0.1") else { throw .bundleMalformed }

        let spec = try? body.obj("spec")
        guard let ph = try? spec?.obj("payloadHash"), (try? ph.string("algorithm"))?.sameBytes("sha256") == true,
              (try? ph.string("value"))?.sameBytes(Bytes.hex(Bytes.sha256(manifest))) == true
        else { throw .payloadHash }
        guard let sigs = try? spec?.array("signatures"), sigs.count == 1 else { throw .bodySignatureCount }

        let s = try? sigs[0].asObject()
        guard let verifier = try? s?.base64("verifier") else { throw .verifierKey }
        guard let signature = try? s?.base64("signature") else { throw .bodySignature }
        guard pemPublicKey(verifier) == key.spki else { throw .verifierKey }
        guard EcdsaDer.raw(signature) != nil, signature == envelopeSignature else { throw .bodySignature }
    }

    /// The DER of a PEM document that is exactly one `PUBLIC KEY` block; nil for anything else (a certificate, say).
    static func pemPublicKey(_ pem: [UInt8]) -> [UInt8]? {
        let begin = "-----BEGIN PUBLIC KEY-----"
        let end = "-----END PUBLIC KEY-----"
        guard let s = String(bytes: pem, encoding: .utf8) else { return nil }
        var lines = s.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if lines.last?.isEmpty == true { lines.removeLast() }
        guard lines.count >= 3, lines.first?.sameBytes(begin) == true, lines.last?.sameBytes(end) == true else { return nil }
        let body = lines.dropFirst().dropLast()
        guard body.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 76 }) else { return nil }
        return try? Base64s.decodeStd(body.joined())
    }

    /// PAE(type, body) = "DSSEv1" SP LEN(type) SP type SP LEN(body) SP body.
    static func pae(_ type: String, _ body: [UInt8]) -> [UInt8] {
        let t = Array(type.utf8)
        return Array("DSSEv1 \(t.count) ".utf8) + t + Array(" \(body.count) ".utf8) + body
    }

    /// What the signed entry timestamp covers: the RFC 8785 canonical JSON of exactly the body (standard base64 with
    /// padding), the integrated time, the log ID (lowercase hex) and the global log index, keys in that order.
    static func setMessage(_ e: LogBundle.Entry) -> [UInt8] {
        let body = "{\"body\":\"\(Base64s.encodeStd(e.body))\","
        let rest = "\"integratedTime\":\(e.integratedTime),\"logID\":\"\(Bytes.hex(e.logID))\",\"logIndex\":\(e.logIndex)}"
        return Array((body + rest).utf8)
    }
}

extension String {
    /// Equal as UTF-8 bytes. The release log check compares its constants and names so, never as Strings, which equate
    /// canonically equivalent text (U+212A KELVIN SIGN and "K", say).
    func sameBytes(_ other: String) -> Bool { utf8.elementsEqual(other.utf8) }
}
