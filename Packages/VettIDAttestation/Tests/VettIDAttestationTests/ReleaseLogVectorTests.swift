import Foundation
import Testing
@testable import VettIDAttestation
import VettIDCrypto

/// The release log check against vettid.org's vectors (`testdata/release-log/`, VAULT-MESSAGING §11.10.1, IOS-PLAN §7;
/// Resources/SOURCE.md): every vector of `mutation/expected.json`, under the synthetic setting of `synthetic/config.json`
/// loaded in place of the pinned values. A passing vector must pass; a failing one must fail for one of its
/// `acceptable_reasons`, with its message key and attestation line, so that none passes by failing an earlier step.
@Suite struct ReleaseLogVectorTests {
    static let dir = "releaselog-vectors"

    struct Vector: Sendable, CustomTestStringConvertible {
        let file: String
        let pass: Bool
        let acceptable: [String]
        let message: String?
        let line: Int?
        var testDescription: String { file }
    }

    /// The vectors as `expected.json` lists them.
    static let vectors: [Vector] = {
        guard let o = try? resourceObject(dir + "/mutation", "expected.json"), let list = try? o.array("vectors") else { return [] }
        return list.compactMap { v -> Vector? in
            guard let e = try? v.asObject(), let file = try? e.string("file"), let result = try? e.string("result"),
                  result == "pass" || result == "fail", let reasons = try? e.array("acceptable_reasons")
            else { return nil }
            let acceptable = reasons.compactMap { try? $0.asString() }
            guard acceptable.count == reasons.count else { return nil }
            let line = (try? e.uint("attestation_line", min: 1, max: 2)).map(Int.init)
            return Vector(file: file, pass: result == "pass", acceptable: acceptable, message: try? e.string("message"), line: line)
        }
    }()

    /// The synthetic pins and manifest keys of `synthetic/config.json`.
    static func setting() throws -> (check: ReleaseLogCheck, keys: [ManifestKey]) {
        let c = try resourceObject(dir + "/synthetic", "config.json")
        let root = try ReleaseLogRoot(json: try resource(dir + "/synthetic", try c.string("trusted_root")))
        let base = try c.string("log_base_url")
        let host = try #require(base.hasPrefix("https://") ? String(base.dropFirst("https://".count)) : nil)
        let keys = try c.array("manifest_keys").map { k -> ManifestKey in
            let o = try k.asObject()
            let key = try ManifestKey(base64: try o.string("spki"))
            #expect(key.keyID == (try o.string("key_id")))
            return key
        }
        let pins = ReleaseLogPins(root: root, host: host, fromSerial: try c.uint("from_serial", min: 0, max: StrictJson.maxSafeInteger))
        return (ReleaseLogCheck(pins: pins, manifestKeys: keys), keys)
    }

    /// The vectors' name for each of this check's reasons (SOURCE.md "Expected results"; the line-1 failures as the
    /// reference check `scripts/release-log/vectors_test.go` names them).
    static func reason(_ f: ReleaseLogFailure) -> String { // swiftlint:disable:this cyclomatic_complexity
        switch f {
        case .serialBelowCutover: "serial_below_cutover"
        case .manifestSigHighS, .manifestKeyUnknown, .manifestMismatch: "line1"
        case .tlogMissing: "tlog_missing"
        case .tlogTooLarge: "tlog_too_large"
        case .bundleMalformed, .bundleHasCertificates, .entryCount: "bundle_malformed"
        case .payloadNotEmpty: "payload_not_empty"
        case .payloadType: "envelope_payload_type"
        case .envelopeSignatureCount: "envelope_signature_count"
        case .envelopeSignatureEncoding, .envelopeSignatureHighS: "envelope_signature_encoding"
        case .envelopeSignatureInvalid: "envelope_signature_invalid"
        case .entryKind: "entry_kind"
        case .entryApiVersion: "entry_api_version"
        case .payloadHash: "body_payload_hash"
        case .bodySignatureCount, .bodySignature: "body_signature"
        case .verifierKey: "body_verifier"
        case .logUnknown: "log_unknown"
        case .logNotAccepted, .logKeyUnsupported: "log_not_accepted"
        case .inclusionProof: "inclusion_proof"
        case .checkpointMismatch: "proof_checkpoint_mismatch"
        case .checkpointMalformed: "checkpoint_malformed"
        case .checkpointKeyID, .checkpointSignature: "checkpoint_no_signature"
        case .checkpointTwoSignatures: "checkpoint_duplicate_signature"
        case .checkpointOrigin: "checkpoint_origin"
        case .signedEntryTimestamp: "set_invalid"
        case .logKeyNotValidAtTime: "log_key_not_valid"
        }
    }

    static func messageKey(_ m: ReleaseLogMessage) -> String {
        switch m {
        case .updateApp: "release_log_update_app"
        case .couldNotCheck: "release_log_failed"
        }
    }

    @Test func everyVectorIsListed() throws {
        // 21 at the source commit: a vector that disappears from expected.json must not pass unnoticed.
        #expect(Self.vectors.count == 21)
        #expect(Self.vectors.filter(\.pass).count == 4)
    }

    @Test(arguments: vectors) func theVectorGivesItsResult(_ v: Vector) throws {
        let (check, keys) = try Self.setting()
        let parts = v.file.split(separator: "/").map(String.init)
        let raw = try resource(Self.dir + "/" + parts.dropLast().joined(separator: "/"), try #require(parts.last))
        let served = try ServedManifest.parse(raw)
        let manifest = try ManifestVerifier(pinned: keys, releaseLog: nil).verify(served)
        do {
            let entry = try check.check(served, manifest: manifest)
            #expect(v.pass, "\(v.file) passed; expected one of \(v.acceptable)")
            #expect(entry.host == "rekor.vectors.test")
        } catch {
            #expect(!v.pass, "\(v.file) failed with \(error) (\(Self.reason(error))); expected a pass")
            #expect(v.acceptable.contains(Self.reason(error)), "\(v.file): \(error) (\(Self.reason(error))), not one of \(v.acceptable)")
            #expect(Self.messageKey(error.message) == v.message, "\(v.file): message")
            #expect(error.attestationLine == v.line, "\(v.file): attestation line")
        }
    }
}
