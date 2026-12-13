import CryptoKit
import Foundation
import Testing
@testable import VettIDAttestation
import VettIDCrypto

// Checks stay on one line each.
// swiftlint:disable line_length

/// The production release log pins bundled in the app (``ReleaseLogPinned/production``; IOS-PLAN §4.22; VAULT-RELEASES §7.1
/// "Cutover, per channel", step 2): vettid.org `vault/release-log/production/trusted_root.json` byte for byte, with its
/// host and cutover serial; the staging root is never bundled.
@Suite struct ReleaseLogPinnedTests {
    static let productionSha256 = "6494e21ea73fa7ee769f85f57d5a3e6a08725eae1e38c755fc3517c9e6bc0b66"
    static let stagingSha256 = "44deb991d4bbf2150751ccee235d9810bce4434383c26d8898c1bcadbace6ed8"

    func bundled(_ name: String) throws -> Data {
        let url = try #require(ReleaseLogPinned.resourceBundle.url(forResource: name, withExtension: nil, subdirectory: "releaselog-pins/production"))
        return try Data(contentsOf: url)
    }

    @Test func theBundledProductionRootIsTheSizeAndHashOfVettidOrgs() throws {
        let root = try bundled("trusted_root.json")
        #expect(root.count == 6787)
        #expect(Bytes.hex(Bytes.sha256([UInt8](root))) == Self.productionSha256)
    }

    @Test func productionPinsTheRootItsHostAndTheCutoverSerial() throws {
        let pins = try #require(ReleaseLogPinned.production)
        #expect(pins.host == "rekor.sigstore.dev" && pins.fromSerial == 1)
        let file = try JSONSerialization.jsonObject(with: try bundled("pins.json")) as? [String: Any]
        #expect(file?["channel"] as? String == "production" && file?["host"] as? String == "rekor.sigstore.dev" && (file?["from_serial"] as? Int) == 1)
        // The root parses and holds a P-256 key for https://rekor.sigstore.dev.
        let logs = pins.root.logs.filter { $0.baseUrl == "https://rekor.sigstore.dev" }
        #expect(logs.count == 1 && logs.first?.key != nil && logs.first?.keyDetails == "PKIX_ECDSA_P256_SHA_256")
        #expect(!pins.root.logs.contains { $0.baseUrl == "https://rekor.sigstage.dev" })
    }

    @Test func theStagingRootIsNotAResourceOfTheMainTarget() throws {
        let bundle = ReleaseLogPinned.resourceBundle
        #expect(bundle.url(forResource: "trusted_root.json", withExtension: nil, subdirectory: "releaselog-pins/staging") == nil)
        let files = try #require(FileManager.default.enumerator(at: bundle.bundleURL, includingPropertiesForKeys: nil))
        var seen = 0
        for case let url as URL in files where !url.hasDirectoryPath {
            seen += 1
            let bytes = [UInt8](try Data(contentsOf: url))
            #expect(Bytes.hex(Bytes.sha256(bytes)) != Self.stagingSha256, "\(url.lastPathComponent)")
            #expect(String(bytes: bytes, encoding: .utf8)?.contains("rekor.sigstage.dev") != true, "\(url.lastPathComponent)")
        }
        #expect(seen >= 2)
    }

    /// The test-only copy of Sigstore's public root is the same file as the bundled production root.
    @Test func theTestCopyOfSigstoresRootIsTheBundledOne() throws {
        let url = try #require(Bundle.module.url(forResource: "sigstore-trusted-root.json", withExtension: nil, subdirectory: "releaselog"))
        #expect(try Data(contentsOf: url) == bundled("trusted_root.json"))
    }

    // MARK: Fail closed

    /// A bundle whose files are missing or wrong is refused (the app stops on it rather than pin nothing).
    @Test func missingOrWrongPinsAreRefused() throws {
        func copy(_ edit: (URL) throws -> Void) throws -> Bundle {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let p = dir.appendingPathComponent("releaselog-pins/production")
            try FileManager.default.createDirectory(at: p, withIntermediateDirectories: true)
            for name in ["trusted_root.json", "pins.json"] { try bundled(name).write(to: p.appendingPathComponent(name)) }
            try edit(p)
            return try #require(Bundle(url: dir))
        }
        // The control: an unedited copy loads.
        #expect(throws: Never.self) { _ = try ReleaseLogPinned.loadProduction(in: try copy { _ in }) }
        #expect(throws: (any Error).self) { _ = try ReleaseLogPinned.loadProduction(in: try copy { try FileManager.default.removeItem(at: $0.appendingPathComponent("trusted_root.json")) }) }
        #expect(throws: (any Error).self) { _ = try ReleaseLogPinned.loadProduction(in: try copy { try FileManager.default.removeItem(at: $0.appendingPathComponent("pins.json")) }) }
        for bad in [#"{"channel":"production","host":"rekor.sigstore.dev","from_serial":2}"#, #"{"channel":"production","host":"rekor.sigstage.dev","from_serial":1}"#, #"{"channel":"staging","host":"rekor.sigstore.dev","from_serial":1}"#, "{}"] {
            #expect(throws: (any Error).self, "\(bad)") { _ = try ReleaseLogPinned.loadProduction(in: try copy { try Data(bad.utf8).write(to: $0.appendingPathComponent("pins.json")) }) }
        }
        #expect(throws: (any Error).self) { _ = try ReleaseLogPinned.loadProduction(in: try copy { try Data("{}".utf8).write(to: $0.appendingPathComponent("trusted_root.json")) }) }
        // A root that parses and lists the same log, but is not the pinned file (one byte more), is refused too.
        #expect(throws: (any Error).self) {
            _ = try ReleaseLogPinned.loadProduction(in: try copy { try (try bundled("trusted_root.json") + Data("\n".utf8)).write(to: $0.appendingPathComponent("trusted_root.json")) })
        }
    }
}

// swiftlint:enable line_length
