import CryptoKit
import Foundation
@testable import VettIDAttestation
import VettIDCrypto

// swiftlint:disable line_length

/// What a test scenario serves as `tlog`.
enum TestTlog { case bundle, absent, null, notString, notBase64, raw([UInt8]) }

/// A synthetic Rekor v1 log and publisher for the release log check's tests: a manifest key, a log key and a
/// TrustedRoot made in the test, and a served document whose `tlog` holds a DSSE envelope, its `dsse` 0.0.1 entry,
/// an RFC 9162 inclusion proof, a checkpoint and a signed entry timestamp. Every field can be changed, before signing
/// (the result is validly signed, as the spec's mutation-only vectors are) or after (as an edited live bundle is).
/// Test only; nothing here is a Sigstore or VettID key.
struct TestReleaseLog {
    let signer = ManifestSigner()
    let logKey = P256.Signing.PrivateKey()
    let host = "rekor.sigstage.dev"

    var logSpki: [UInt8] { Array(logKey.publicKey.derRepresentation) }
    var logID: [UInt8] { Bytes.sha256(logSpki) }

    /// Knobs, all valid by default.
    struct Scenario {
        var serial: UInt64 = 5
        var manifestSigHighS = false
        // The bundle.
        var tlog: TestTlog = .bundle
        var mediaType = LogBundle.mediaType
        var payload: String? = ""
        var certificate = false
        var entries = 1
        var timestamp: String?
        var extraTop: String? // members added to the bundle object, `"name":value`
        var extraMaterial: String? // members added to verificationMaterial
        // The envelope.
        var payloadType = ReleaseLogCheck.payloadType
        var envelopeSigner: P256.Signing.PrivateKey?
        var envelopeSigs: (([UInt8]) -> [[UInt8]])? // from the low-s DER signature
        // The body.
        var kind = "dsse"
        var apiVersion = "0.0.1"
        var kindVersion: (String, String)?
        var payloadHashOf: [UInt8]?
        var verifierPem: [UInt8]?
        var bodySigs: (([UInt8]) -> [[UInt8]])?
        var editBody: ((String) -> String)? // the body's JSON text, edited before it is logged
        // The tree and proof.
        var leaves = 11
        var index: UInt64 = 5
        var proofTreeSize: UInt64? // a valid proof for a larger tree holding the same leaves
        var editPath: (([[UInt8]]) -> [[UInt8]])?
        // The checkpoint.
        var origin: String?
        var extraNoteLines: [String] = []
        var checkpointSigner: P256.Signing.PrivateKey?
        var checkpointKeyID: [UInt8]?
        var checkpointName: String?
        var checkpointSigLines = 1
        var witnessLine = false
        var checkpointHighS = false
        var checkpointRaw: String?
        var checkpointRoot: [UInt8]? // a validly signed checkpoint over another root of the same size
        // The entry and its SET.
        var logIndex: UInt64 = 123_456_789
        var integratedTime: UInt64 = 1_796_000_000
        var bundleLogID: [UInt8]?
        var setSigner: P256.Signing.PrivateKey?
        var setLogIndex: UInt64?
        var setIntegratedTime: UInt64?
        var setLogID: [UInt8]?
        var setBody: [UInt8]?
        var setHighS = false
        var editSet: (([UInt8]) -> [UInt8])?
    }

    // MARK: The pinned values

    func rootJson(baseUrl: String? = nil, keyDetails: String = "PKIX_ECDSA_P256_SHA_256", spki: [UInt8]? = nil, start: String = "2021-01-01T00:00:00Z", end: String? = nil, extraLog: String? = nil) -> [UInt8] {
        let validFor = end.map { "{\"start\":\"\(start)\",\"end\":\"\($0)\"}" } ?? "{\"start\":\"\(start)\"}"
        let key = spki ?? logSpki
        return Array("""
        {"mediaType":"\(ReleaseLogRoot.mediaType)","tlogs":[{"baseUrl":"\(baseUrl ?? "https://" + host)","hashAlgorithm":"SHA2_256","publicKey":{"rawBytes":"\(Base64s.encodeStd(key))","keyDetails":"\(keyDetails)","validFor":\(validFor)},"logId":{"keyId":"\(Base64s.encodeStd(logID))"}}\(extraLog.map { "," + $0 } ?? "")],"ctlogs":[],"certificateAuthorities":[],"timestampAuthorities":[]}
        """.utf8)
    }

    func check(fromSerial: UInt64 = 1, root: [UInt8]? = nil, keys: [ManifestKey]? = nil) throws -> ReleaseLogCheck {
        let pins = ReleaseLogPins(root: try ReleaseLogRoot(json: root ?? rootJson()), host: host, fromSerial: fromSerial)
        return ReleaseLogCheck(pins: pins, manifestKeys: try keys ?? [try signer.manifestKey])
    }

    /// Runs the check on the scenario: the served document must first pass the manifest's own verification.
    func run(_ s: Scenario, fromSerial: UInt64 = 1, root: [UInt8]? = nil) throws -> Result<LoggedEntry, ReleaseLogFailure> {
        let served = try ServedManifest.parse(try serve(s))
        let manifest = try ReleaseManifest.parse(served.manifestBytes)
        do { return .success(try check(fromSerial: fromSerial, root: root).check(served, manifest: manifest)) } catch let f as ReleaseLogFailure { return .failure(f) }
    }

    // MARK: The served document

    func serve(_ s: Scenario) throws -> [UInt8] {
        let m = ManifestSigner.manifest(s.serial, ManifestSigner.entry(1, String(repeating: "ab", count: 48), "active"))
        var sig = Array(try signer.key.signature(for: ReleaseManifest.signedMessage(m)).rawRepresentation)
        sig = s.manifestSigHighS ? Self.highS(sig) : Self.lowS(sig)
        var doc = JsonBuilder().base64("manifest", m).base64("sig", sig).string("key_id", try signer.manifestKey.keyID)
        switch s.tlog {
        case .absent: break
        case .null: doc = doc.raw("tlog", "null")
        case .notString: doc = doc.uint("tlog", 1)
        case .notBase64: doc = doc.string("tlog", "not base64!")
        case .raw(let b): doc = doc.base64("tlog", b)
        case .bundle: doc = doc.base64("tlog", try bundle(s, manifest: m))
        }
        return doc.bytes()
    }

    func bundle(_ s: Scenario, manifest m: [UInt8]) throws -> [UInt8] {
        // The envelope.
        let envKey = s.envelopeSigner ?? signer.key
        let envDer = Self.der(Self.lowS(Array(try envKey.signature(for: ReleaseLogCheck.pae(s.payloadType, m)).rawRepresentation)))
        let envSigs = s.envelopeSigs?(envDer) ?? [envDer]
        // The body.
        let pem = s.verifierPem ?? Self.pem(Array(signer.key.publicKey.derRepresentation))
        let bodySigs = s.bodySigs?(envSigs[0]) ?? [envSigs[0]]
        let sigsJson = bodySigs.map { "{\"signature\":\"\(Base64s.encodeStd($0))\",\"verifier\":\"\(Base64s.encodeStd(pem))\"}" }.joined(separator: ",")
        let bodyText = """
        {"apiVersion":"\(s.apiVersion)","kind":"\(s.kind)","spec":{"envelopeHash":{"algorithm":"sha256","value":"\(String(repeating: "0", count: 64))"},"payloadHash":{"algorithm":"sha256","value":"\(Bytes.hex(Bytes.sha256(s.payloadHashOf ?? m)))"},"signatures":[\(sigsJson)]}}
        """
        let body = Array((s.editBody?(bodyText) ?? bodyText).utf8)
        // The tree: leaf [index] is the body, the others filler.
        let size = s.proofTreeSize ?? UInt64(s.leaves)
        let leaves = (0..<Int(size)).map { i in i == Int(s.index) ? Merkle.leafHash(body) : Merkle.leafHash(Array("leaf \(i)".utf8)) }
        let checkpointLeaves = Array(leaves.prefix(s.leaves))
        let root = Self.mth(leaves)
        var path = Self.path(Int(s.index), leaves)
        path = s.editPath?(path) ?? path
        // The checkpoint, of the tree of [s.leaves] leaves.
        let cpRoot = Self.mth(checkpointLeaves)
        let checkpoint = try s.checkpointRaw ?? self.checkpoint(s, size: UInt64(s.leaves), root: s.checkpointRoot ?? cpRoot)
        // The SET.
        let entry = LogBundle.Entry(
            logIndex: s.setLogIndex ?? s.logIndex, logID: s.setLogID ?? s.bundleLogID ?? logID, kind: s.kind, version: s.apiVersion,
            integratedTime: s.setIntegratedTime ?? s.integratedTime, signedEntryTimestamp: [], proofIndex: s.index,
            treeSize: size, rootHash: root, hashes: path, checkpoint: checkpoint, body: s.setBody ?? body
        )
        var setRaw = Array(try (s.setSigner ?? logKey).signature(for: ReleaseLogCheck.setMessage(entry)).rawRepresentation)
        setRaw = s.setHighS ? Self.highS(setRaw) : Self.lowS(setRaw)
        var set = Self.der(setRaw)
        set = s.editSet?(set) ?? set
        let kv = s.kindVersion ?? (s.kind, s.apiVersion)

        let tlogEntry = """
        {"logIndex":"\(s.logIndex)","logId":{"keyId":"\(Base64s.encodeStd(s.bundleLogID ?? logID))"},"kindVersion":{"kind":"\(kv.0)","version":"\(kv.1)"},"integratedTime":"\(s.integratedTime)","inclusionPromise":{"signedEntryTimestamp":"\(Base64s.encodeStd(set))"},"inclusionProof":{"logIndex":"\(s.index)","rootHash":"\(Base64s.encodeStd(root))","treeSize":"\(size)","hashes":[\(path.map { "\"\(Base64s.encodeStd($0))\"" }.joined(separator: ","))],"checkpoint":{"envelope":\(Self.jsonString(checkpoint))}},"canonicalizedBody":"\(Base64s.encodeStd(body))"}
        """
        var vm = "\"publicKey\":{\"hint\":\"\"},\"tlogEntries\":[\(Array(repeating: tlogEntry, count: s.entries).joined(separator: ","))]"
        if s.certificate { vm += ",\"certificate\":{\"rawBytes\":\"MAA=\"}" }
        if let ts = s.timestamp { vm += ",\"timestampVerificationData\":\(ts)" }
        if let extra = s.extraMaterial { vm += "," + extra }
        let top = s.extraTop.map { "," + $0 } ?? ""
        let payload = s.payload.map { "\"payload\":\"\($0)\"," } ?? ""
        let sigs = envSigs.map { "{\"sig\":\"\(Base64s.encodeStd($0))\",\"keyid\":\"\"}" }.joined(separator: ",")
        return Array("""
        {"mediaType":"\(s.mediaType)","verificationMaterial":{\(vm)},"dsseEnvelope":{\(payload)"payloadType":"\(s.payloadType)","signatures":[\(sigs)]}\(top)}
        """.utf8)
    }

    func checkpoint(_ s: Scenario, size: UInt64, root: [UInt8]) throws -> String {
        var text = "\(s.origin ?? "\(host) - 2605736670972794746")\n\(size)\n\(Base64s.encodeStd(root))\n"
        for l in s.extraNoteLines { text += l + "\n" }
        let key = s.checkpointSigner ?? logKey
        var raw = Array(try key.signature(for: Array(text.utf8)).rawRepresentation)
        raw = s.checkpointHighS ? Self.highS(raw) : Self.lowS(raw)
        let blob = (s.checkpointKeyID ?? Array(logID.prefix(4))) + Self.der(raw)
        let line = "— \(s.checkpointName ?? host) \(Base64s.encodeStd(blob))\n"
        var sigs = String(repeating: line, count: s.checkpointSigLines)
        if s.witnessLine {
            let w = P256.Signing.PrivateKey()
            let wraw = Array(try w.signature(for: Array(text.utf8)).rawRepresentation)
            sigs = "— witness.example \(Base64s.encodeStd([1, 2, 3, 4] + Self.der(wraw)))\n" + sigs
        }
        return text + "\n" + sigs
    }

    // MARK: Helpers

    /// RFC 9162 MTH over leaf hashes.
    static func mth(_ leaves: [[UInt8]]) -> [UInt8] {
        if leaves.count == 1 { return leaves[0] }
        let k = split(leaves.count)
        return Merkle.nodeHash(mth(Array(leaves[..<k])), mth(Array(leaves[k...])))
    }

    /// RFC 9162 PATH(m, D[n]).
    static func path(_ m: Int, _ leaves: [[UInt8]]) -> [[UInt8]] {
        if leaves.count <= 1 { return [] }
        let k = split(leaves.count)
        return m < k ? path(m, Array(leaves[..<k])) + [mth(Array(leaves[k...]))] : path(m - k, Array(leaves[k...])) + [mth(Array(leaves[..<k]))]
    }

    /// The largest power of two smaller than [n].
    static func split(_ n: Int) -> Int {
        var k = 1
        while k << 1 < n { k <<= 1 }
        return k
    }

    /// n − s for the s of r || s.
    static func negateS(_ raw: [UInt8]) -> [UInt8] {
        let s = Array(raw[32...])
        var out = [UInt8](repeating: 0, count: 32)
        var borrow = 0
        for i in stride(from: 31, through: 0, by: -1) {
            var d = Int(EcdsaDer.order[i]) - Int(s[i]) - borrow
            borrow = d < 0 ? 1 : 0
            if d < 0 { d += 256 }
            out[i] = UInt8(d)
        }
        return Array(raw[..<32]) + out
    }

    static func lowS(_ raw: [UInt8]) -> [UInt8] { EcdsaDer.isLowS(raw) ? raw : negateS(raw) }
    static func highS(_ raw: [UInt8]) -> [UInt8] { EcdsaDer.isLowS(raw) ? negateS(raw) : raw }

    /// Strict DER of r || s; with [padR], r carries one needless leading zero byte (not DER).
    static func der(_ raw: [UInt8], padR: Bool = false) -> [UInt8] {
        func int(_ v: [UInt8], pad: Bool = false) -> [UInt8] {
            var b = Array(v.drop { $0 == 0 })
            if b.isEmpty { b = [0] }
            if b[0] & 0x80 != 0 { b.insert(0, at: 0) }
            if pad { b.insert(0, at: 0) }
            return [0x02, UInt8(b.count)] + b
        }
        let body = int(Array(raw[..<32]), pad: padR) + int(Array(raw[32...]))
        return [0x30, UInt8(body.count)] + body
    }

    static func pem(_ der: [UInt8], type: String = "PUBLIC KEY") -> [UInt8] {
        let b64 = Base64s.encodeStd(der)
        var lines: [String] = []
        var i = b64.startIndex
        while i < b64.endIndex {
            let j = b64.index(i, offsetBy: 64, limitedBy: b64.endIndex) ?? b64.endIndex
            lines.append(String(b64[i..<j]))
            i = j
        }
        return Array("-----BEGIN \(type)-----\n\(lines.joined(separator: "\n"))\n-----END \(type)-----\n".utf8)
    }

    static func jsonString(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"").replacingOccurrences(of: "\n", with: "\\n") + "\""
    }
}

// swiftlint:enable line_length
