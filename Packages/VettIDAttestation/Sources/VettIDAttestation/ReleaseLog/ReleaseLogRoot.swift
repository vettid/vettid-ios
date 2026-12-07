import CryptoKit
import Foundation
import VettIDCrypto

/// The pinned Sigstore TrustedRoot of a channel's release log (VAULT-MESSAGING §11.10.1 "What is pinned"). Only its
/// `tlogs[]` are used; the timestamp authorities and certificate authorities are ignored.
public struct ReleaseLogRoot: Sendable {
    public static let mediaType = "application/vnd.dev.sigstore.trustedroot+json;version=0.1"

    struct Log: Sendable {
        let baseUrl: String
        /// `logId.keyId`: SHA-256 of the key's SubjectPublicKeyInfo DER.
        let logID: [UInt8]
        let spki: [UInt8]
        let keyDetails: String
        /// The key when it is ECDSA P-256, the only kind a v1 log signs with here; nil otherwise.
        let key: P256.Signing.PublicKey?
        let validFrom: Date?
        let validUntil: Date?

        /// Whether the root holds this key valid at [t].
        func isValid(at t: Date) -> Bool {
            if let validFrom, t < validFrom { return false }
            if let validUntil, t > validUntil { return false }
            return true
        }
    }

    let logs: [Log]

    /// Parses a TrustedRoot. A P-256 log whose `logId.keyId` is not SHA-256 of its key is refused: the pinned root
    /// would be inconsistent.
    public init(json: [UInt8]) throws {
        do {
            let o = try StrictJson.parseObject(json)
            guard try o.string("mediaType") == Self.mediaType else { throw AttestationError.format("release log root") }
            var logs: [Log] = []
            for raw in try o.array("tlogs") {
                logs.append(try Self.log(try raw.asObject()))
            }
            self.logs = logs
        } catch is CryptoError {
            throw AttestationError.format("release log root")
        }
    }

    private static func log(_ t: JsonObject) throws -> Log {
        let pk = try t.obj("publicKey")
        let spki = try pk.base64("rawBytes")
        let details = try pk.string("keyDetails")
        let logID = try t.obj("logId").base64("keyId", 32)
        var key: P256.Signing.PublicKey?
        if details == "PKIX_ECDSA_P256_SHA_256" {
            guard let k = try? P256.Signing.PublicKey(derRepresentation: spki), Bytes.sha256(spki) == logID else {
                throw AttestationError.format("release log root key")
            }
            key = k
        }
        let validFor = try pk.optObj("validFor")
        return Log(
            baseUrl: try t.string("baseUrl"), logID: logID, spki: spki, keyDetails: details, key: key,
            validFrom: try validFor?.optString("start").map(Self.time),
            validUntil: try validFor?.optString("end").map(Self.time)
        )
    }

    /// An RFC 3339 time in UTC, with or without fractional seconds.
    private static func time(_ s: String) throws -> Date {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let d = f.date(from: s) else { throw AttestationError.format("release log root time") }
        return d
    }
}
