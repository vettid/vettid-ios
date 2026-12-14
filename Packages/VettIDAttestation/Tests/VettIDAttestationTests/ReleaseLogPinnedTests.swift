import CryptoKit
import Foundation
import Testing
@testable import VettIDAttestation
import VettIDCrypto

// Checks stay on one line each.
// swiftlint:disable line_length

/// The production release log pins (``ReleaseLogPinned/production(in:)``; IOS-PLAN §4.22; VAULT-RELEASES §7.1 "Cutover, per
/// channel", step 2): vettid.org `vault/release-log/production/trusted_root.json` byte for byte (here the tests' own copy,
/// which the VettID app target bundles in Release only), with its host and cutover serial. The package holds no
/// resources: no build of it carries a root of any environment.
@Suite struct ReleaseLogPinnedTests {
    static let productionSha256 = "6494e21ea73fa7ee769f85f57d5a3e6a08725eae1e38c755fc3517c9e6bc0b66"
    static let pinsJson = #"{"channel":"production","host":"rekor.sigstore.dev","from_serial":1}"#

    /// The tests' copy of Sigstore's public TrustedRoot, the same bytes the app bundles.
    static func testRoot() throws -> Data {
        let url = try #require(Bundle.module.url(forResource: "sigstore-trusted-root.json", withExtension: nil, subdirectory: "releaselog"))
        return try Data(contentsOf: url)
    }

    /// A bundle laid out as the Release app's: `releaselog-pins-production/{trusted_root.json,pins.json}`; [edit] may change it.
    static func bundle(_ edit: (URL) throws -> Void = { _ in }) throws -> Bundle {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let p = dir.appendingPathComponent(ReleaseLogPinned.productionDirectory)
        try FileManager.default.createDirectory(at: p, withIntermediateDirectories: true)
        try testRoot().write(to: p.appendingPathComponent("trusted_root.json"))
        try Data(pinsJson.utf8).write(to: p.appendingPathComponent("pins.json"))
        try edit(p)
        return try #require(Bundle(url: dir))
    }

    /// The production pins as the app loads them, for the tests of the check against them.
    static func productionPins() throws -> ReleaseLogPins { try ReleaseLogPinned.loadProduction(in: try bundle()) }

    @Test func theRootIsTheSizeAndHashOfVettidOrgs() throws {
        let root = try Self.testRoot()
        #expect(root.count == 6787)
        #expect(Bytes.hex(Bytes.sha256([UInt8](root))) == Self.productionSha256 && Self.productionSha256 == ReleaseLogPinned.productionRootSHA256Hex)
    }

    @Test func productionPinsTheRootItsHostAndTheCutoverSerial() throws {
        let pins = try ReleaseLogPinned.production(in: try Self.bundle())
        #expect(pins.host == "rekor.sigstore.dev" && pins.fromSerial == 1)
        // The root parses and holds a P-256 key for https://rekor.sigstore.dev.
        let logs = pins.root.logs.filter { $0.baseUrl == "https://rekor.sigstore.dev" }
        #expect(logs.count == 1 && logs.first?.key != nil && logs.first?.keyDetails == "PKIX_ECDSA_P256_SHA_256")
        #expect(!pins.root.logs.contains { $0.baseUrl == "https://rekor.sigstage.dev" })
    }

    /// A bundle whose files are missing or wrong is refused (the app stops on it rather than pin nothing).
    @Test func missingOrWrongPinsAreRefused() throws {
        func refused(_ what: String, _ edit: @escaping (URL) throws -> Void) {
            #expect(throws: (any Error).self, "\(what)") { _ = try ReleaseLogPinned.loadProduction(in: try Self.bundle(edit)) }
        }
        // The control: an unedited copy loads.
        #expect(throws: Never.self) { _ = try ReleaseLogPinned.loadProduction(in: try Self.bundle()) }
        refused("no root") { try FileManager.default.removeItem(at: $0.appendingPathComponent("trusted_root.json")) }
        refused("no pins") { try FileManager.default.removeItem(at: $0.appendingPathComponent("pins.json")) }
        for bad in [#"{"channel":"production","host":"rekor.sigstore.dev","from_serial":2}"#, #"{"channel":"production","host":"rekor.sigstage.dev","from_serial":1}"#, #"{"channel":"staging","host":"rekor.sigstore.dev","from_serial":1}"#, #"{"channel":"production","host":"rekor.sigstore.dev","from_serial":"1"}"#, "{}"] {
            refused(bad) { try Data(bad.utf8).write(to: $0.appendingPathComponent("pins.json")) }
        }
        refused("another root") { try Data("{}".utf8).write(to: $0.appendingPathComponent("trusted_root.json")) }
        // A root that parses and lists the same log, but is not the pinned file (one byte more), is refused too.
        refused("one byte more") { try (try Self.testRoot() + Data("\n".utf8)).write(to: $0.appendingPathComponent("trusted_root.json")) }
        // A bundle without the folder at all (a Debug or Staging app's).
        #expect(throws: (any Error).self) { _ = try ReleaseLogPinned.loadProduction(in: try #require(Bundle(url: FileManager.default.temporaryDirectory))) }
    }
}

// swiftlint:enable line_length
