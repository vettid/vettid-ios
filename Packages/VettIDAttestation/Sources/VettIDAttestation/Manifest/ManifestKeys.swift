import Foundation
import VettIDCrypto

/// The manifest public keys pinned in the app (VAULT-MESSAGING §11.10.1: apps and images MAY pin two keys to allow
/// rotation; `key_id` selects one).
///
/// VettID's production keys (VAULT-RELEASES §6.1), the same two that the production enclave images pin and vettid.org's
/// `manifestKeys`:
///  - key A: AWS KMS ECC_NIST_P256 in vettid-vault-prod, signs every manifest;
///  - key B: an offline YubiKey (PIV, P-256, PIN and touch on every use), the standby if key A is ever lost.
///
/// Changing either is an app release; the tests pin their key ids. The staging channel's key is not here: only the
/// Staging and Debug builds pin it, so it lives in the app target (with the unlock flow), never in Release.
/// Never pin the §16 test key (private scalar 32 × 0x21 is public) in a build. Tests and the local dev stack pass their
/// keys explicitly. Mirrors vettid-android `ManifestKeys`.
public enum ManifestKeys {
    /// Key A (SPKI DER, base64); key_id 4353463f85c4012f.
    public static let keyASPKIBase64 =
        "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAE7xDU6CSVsFDJvP7UXigsN9SDB+KIppU85Y3DRvo0oMQZYKHZ1S/3OaNdFk2/HJX+hohYdyU6QIFPXiDBirflCQ=="

    /// Key B, the offline standby (SPKI DER, base64); key_id 1abd49da96970b6e.
    public static let keyBSPKIBase64 =
        "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEIcIodW3liYaxACuOdB0If8igq/oWfVOcLGbWTy1vUNzTlvsVNe3ljfqpqfTCZwtR611EYk7UPTCfjaEEMPLxfQ=="

    /// The pinned keys of production builds.
    public static let production: [ManifestKey] = [keyASPKIBase64, keyBSPKIBase64].map { b64 in
        do {
            return try ManifestKey(base64: b64)
        } catch {
            preconditionFailure("pinned manifest key")
        }
    }
}

/// The release log check's pinned values per channel (VAULT-MESSAGING §11.10.1 "What is pinned"; IOS-PLAN §4.22), beside
/// the manifest keys: the channel's Sigstore TrustedRoot (a resource of the app, in its own environment's builds only, byte for byte a file of vettid.org
/// `vault/release-log/<channel>/` on `master`), its Rekor v1 host and its cutover serial `C`. Never fetched, never in an
/// xcconfig, changed only by an app release.
///
/// A channel without its values is not checked: its builds ignore `tlog` (§11.10.1 "What is kept"), keep no log entry,
/// and their attestation screen shows line 2 "Not checked", never "Passed", as a Debug build's does (IOS-PLAN §4.22).
public enum ReleaseLogPinned {
    /// The production values (VAULT-RELEASES §7.1 "Cutover, per channel", step 2).
    static let productionChannel = "production"
    static let productionHost = "rekor.sigstore.dev"
    static let productionFromSerial: UInt64 = 1
    /// SHA-256 of vettid.org `vault/release-log/production/trusted_root.json` (6,787 bytes).
    static let productionRootSHA256Hex = "6494e21ea73fa7ee769f85f57d5a3e6a08725eae1e38c755fc3517c9e6bc0b66"

    /// The folder of the production pins in the app bundle (a resource of the VettID app target in the Release
    /// configuration only; project.yml). A staging pin later gets `releaselog-pins-staging`, in Staging only.
    public static let productionDirectory = "releaselog-pins-production"

    /// Production (`rekor.sigstore.dev`, `C` = 1): the TrustedRoot and values of [bundle]'s `releaselog-pins-production/`,
    /// which only a Release build holds. The app asks only in the production environment, so Debug and Staging never
    /// ask. A missing or wrong resource stops the app: it is a build defect that the Release archive gate catches before
    /// shipping, and it must never read as "no pins" (line 2 "Not checked") in production, so nothing here yields nil.
    /// The resource-file design (a `pins.json` that scripts/release-check.sh reads from the compiled app too) is (chosen;
    /// not in the spec). The expected hash and values stay in code in every configuration: they are a hash and strings,
    /// not a root, and a build of another environment never asks for them.
    public static func production(in bundle: Bundle) -> ReleaseLogPins {
        do {
            return try loadProduction(in: bundle)
        } catch {
            preconditionFailure("the production release log pins are missing or wrong in the app: \(error)")
        }
    }

    /// Loads and checks the production pins from [bundle]'s `releaselog-pins-production/`; throws for a missing file, a
    /// value other than the constants above, or a root of another SHA-256 or that does not parse.
    public static func loadProduction(in bundle: Bundle) throws -> ReleaseLogPins {
        func file(_ name: String) throws -> Data {
            guard let url = bundle.url(forResource: name, withExtension: nil, subdirectory: productionDirectory) else {
                throw AttestationError.format("release log pins: no \(name)")
            }
            return try Data(contentsOf: url)
        }
        struct PinsFile: Decodable {
            let channel: String
            let host: String
            let from_serial: UInt64 // swiftlint:disable:this identifier_name
        }
        let pins = try JSONDecoder().decode(PinsFile.self, from: try file("pins.json"))
        guard pins.channel == productionChannel, pins.host == productionHost, pins.from_serial == productionFromSerial else {
            throw AttestationError.format(
                "release log pins: pins.json is not \(productionChannel), \(productionHost), serial \(productionFromSerial)"
            )
        }
        let rootBytes = [UInt8](try file("trusted_root.json"))
        guard Bytes.hex(Bytes.sha256(rootBytes)) == productionRootSHA256Hex else {
            throw AttestationError.format("release log pins: trusted_root.json is not the pinned production root")
        }
        return ReleaseLogPins(root: try ReleaseLogRoot(json: rootBytes), host: pins.host, fromSerial: pins.from_serial)
    }

    /// Staging (`rekor.sigstage.dev`): not pinned yet. Its cutover serial is not defined yet (VAULT-RELEASES §7.1
    /// "Cutover, per channel", step 3: staging builds pin it once it is known, and check only after a serial at or above
    /// it is served). Its root is not bundled: the staging root never goes into a Release build.
    public static let staging: ReleaseLogPins? = nil
}
