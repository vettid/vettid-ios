import Foundation
import VettIDCrypto

/// The Sigstore bundle of a manifest's release log entry (`tlog`, VAULT-MESSAGING §11.10.1 step 2), parsed strictly:
/// bundle v0.3, a DSSE envelope whose payload is empty or absent, exactly one transparency-log entry with its inclusion
/// proof, checkpoint and signed entry timestamp, and no certificates. The RFC 3161 timestamp is not read. Members this
/// profile does not name are ignored, as protobuf JSON allows.
struct LogBundle {
    static let mediaType = "application/vnd.dev.sigstore.bundle.v0.3+json"
    static let maxBytes = 16_384

    struct Entry {
        /// The global index (`logIndex`), the one the signed entry timestamp covers.
        let logIndex: UInt64
        let logID: [UInt8]
        let kind: String
        let version: String
        let integratedTime: UInt64
        let signedEntryTimestamp: [UInt8]
        /// The leaf's index in its shard's tree, the one the inclusion proof is for.
        let proofIndex: UInt64
        let treeSize: UInt64
        let rootHash: [UInt8]
        let hashes: [[UInt8]]
        let checkpoint: String
        let body: [UInt8]
    }

    let payloadType: String
    let signatures: [[UInt8]]
    let entry: Entry

    static func parse(_ b: [UInt8]) throws(ReleaseLogFailure) -> LogBundle {
        guard b.count <= maxBytes else { throw .tlogTooLarge }
        let o: JsonObject
        do { o = try StrictJson.parseObject(b) } catch { throw .bundleMalformed }
        return try map {
            guard try o.string("mediaType") == mediaType else { throw ReleaseLogFailure.bundleMalformed }
            let vm = try o.obj("verificationMaterial")
            guard !vm.has("certificate"), !vm.has("x509CertificateChain") else {
                throw ReleaseLogFailure.bundleHasCertificates
            }
            let entries = try vm.array("tlogEntries")
            guard entries.count == 1 else { throw ReleaseLogFailure.entryCount }
            guard !o.has("messageSignature") else { throw ReleaseLogFailure.bundleMalformed }
            let env = try o.obj("dsseEnvelope")
            if env.has("payload") {
                guard try env.string("payload").isEmpty else { throw ReleaseLogFailure.payloadNotEmpty }
            }
            let sigs = try env.array("signatures").map { try $0.asObject().base64("sig") }
            return LogBundle(payloadType: try env.string("payloadType"), signatures: sigs, entry: try entry(try entries[0].asObject()))
        }
    }

    private static func entry(_ e: JsonObject) throws -> Entry {
        let kv = try e.obj("kindVersion")
        let proof = try e.obj("inclusionProof")
        return Entry(
            logIndex: try int64(e, "logIndex"),
            logID: try e.obj("logId").base64("keyId", 32),
            kind: try kv.string("kind"),
            version: try kv.string("version"),
            integratedTime: try int64(e, "integratedTime"),
            signedEntryTimestamp: try e.obj("inclusionPromise").base64("signedEntryTimestamp"),
            proofIndex: try int64(proof, "logIndex"),
            treeSize: try int64(proof, "treeSize"),
            rootHash: try proof.base64("rootHash", 32),
            hashes: try proof.array("hashes").map { try Base64s.decodeStd(try $0.asString(), 32) },
            checkpoint: try proof.obj("checkpoint").string("envelope"),
            body: try e.base64("canonicalizedBody")
        )
    }

    /// A protobuf int64 in JSON: a decimal string (how Sigstore writes it) or a number, no sign or leading zero.
    private static func int64(_ o: JsonObject, _ name: String) throws -> UInt64 {
        switch o[name] {
        case .string(_, let s):
            let b = Array(s.utf8)
            guard !b.isEmpty, b.count <= 19, b.allSatisfy({ (0x30...0x39).contains($0) }), b.count == 1 || b[0] != 0x30,
                  let v = UInt64(s), v <= UInt64(Int64.max)
            else { throw CryptoError.format("json: \(name)") }
            return v
        case .number:
            return try o.uint(name, min: 0, max: StrictJson.maxSafeInteger)
        default:
            throw CryptoError.format("json: \(name)")
        }
    }

    /// Runs [body], turning a format error into `.bundleMalformed` and keeping a ``ReleaseLogFailure`` as it is.
    private static func map<T>(_ body: () throws -> T) throws(ReleaseLogFailure) -> T {
        do { return try body() } catch let f as ReleaseLogFailure { throw f } catch { throw .bundleMalformed }
    }
}
