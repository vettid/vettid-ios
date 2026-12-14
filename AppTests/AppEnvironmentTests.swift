import Foundation
import Testing
import VettIDAltChan
@testable import VettIDAttestation
@testable import VettID

struct AppEnvironmentTests {
    static var production: [String: Any] {
        [
            "VettIDEnvironment": "production", "VettIDAccountHost": "account.vettid.org", "VettIDRelayHost": "relay.vettid.org",
            "VettIDManifestHost": "vettid.org", "VettIDManifestKeys": "", "VettIDVotesHost": "votes.vettid.org",
        ]
    }

    @Test func debugBuildTalksToStaging() throws {
        // The tests run in the Debug configuration (`com.vettid.app.dev`).
        let env = AppEnvironment.current
        #expect(env.kind == .debug)
        #expect(env.accountHost == "account.staging.vettid.org")
        #expect(env.apiOrigin == "https://account.staging.vettid.org")
        #expect(env.relayURL == "https://relay.vettid.org")
        #expect(env.manifestURL == "https://staging.vettid.org/.well-known/vettid/pcr-manifest.json")
        #expect(env.votesURL == "https://votes.staging.vettid.org")
        // The staging channel's key A (key id e9b3a403423120ac), and only it.
        #expect(try env.trust().manifestKeys.map(\.keyID) == ["e9b3a403423120ac"])
    }

    @Test func refusesMissingOrUnknownValues() {
        #expect(AppEnvironment(infoDictionary: [:]) == nil)
        var unknown = Self.production
        unknown["VettIDEnvironment"] = "elsewhere"
        #expect(AppEnvironment(infoDictionary: unknown) == nil)
        for key in ["VettIDAccountHost", "VettIDRelayHost", "VettIDManifestHost"] {
            var empty = Self.production
            empty[key] = ""
            #expect(AppEnvironment(infoDictionary: empty) == nil, "\(key)")
        }
    }

    @Test func readsAKnownEnvironment() throws {
        let env = try #require(AppEnvironment(infoDictionary: Self.production))
        #expect(env.kind == .production)
        #expect(env.accountHost == "account.vettid.org")
        #expect(env.apiOrigin == "https://account.vettid.org" && env.relayURL == "https://relay.vettid.org")
        #expect(env.manifestURL == "https://vettid.org/.well-known/vettid/pcr-manifest.json")
        #expect(env.votesURL == "https://votes.vettid.org")
        // Release pins the production keys in code, whatever its Info.plist says.
        var planted = Self.production
        planted["VettIDManifestKeys"] = "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEok8gqeC5VcGx4KL+B5fL7UgENBXf"
            + "+59RigkR0TZ0NqjiWM2VK6V1+paNoqRTBx7nXXN3L/2ehjsTb31GGVkEAw=="
        let pinned = try #require(AppEnvironment(infoDictionary: planted, pinsBundle: Self.testPins)).trust().manifestKeys.map(\.keyID)
        #expect(pinned == ManifestKeys.production.map(\.keyID))
    }

    /// The dev stack's member API is plain HTTP on the Mac; its relay URL is the one tokens name.
    @Test func theDevStackAddresses() throws {
        let env = try #require(AppEnvironment(infoDictionary: [
            "VettIDEnvironment": "devstack", "VettIDAccountHost": "127.0.0.1:18081", "VettIDRelayHost": "relay.vettid.test",
            "VettIDManifestHost": "127.0.0.1:18081",
        ]))
        #expect(env.apiOrigin == "http://127.0.0.1:18081" && env.relayURL == "https://relay.vettid.test")
        #expect(env.manifestKeys.isEmpty)
        // No votes site on the dev stack: nothing is fetched.
        #expect(env.votesHost == nil && env.votesURL == nil)
    }

    /// STAGING-TIME-SCALE §4 item 4: a Release build accepts only real time; Staging and Debug 1 and 24; DevStack its own.
    @Test func eachBuildAcceptsItsTimeScales() throws {
        let release = try #require(AppEnvironment(infoDictionary: Self.production, pinsBundle: Self.testPins))
        let releaseTrust = try release.trust()
        #expect(release.timeScales == .production && releaseTrust.timeScales == .production)
        #expect(!releaseTrust.timeScales.accepts(24))
        // The configuration these tests run in, whichever it is.
        let current = AppEnvironment.current
        let expected: TimeScalePolicy = switch current.kind {
        case .production: .production
        case .staging, .debug: .staging
        case .devstack: .development
        }
        let currentTrust = try current.trust()
        #expect(current.timeScales == expected && currentTrust.timeScales == expected)
        var staging = Self.production
        staging["VettIDEnvironment"] = "staging"
        #expect(try #require(AppEnvironment(infoDictionary: staging)).timeScales == .staging)
        var dev = Self.production
        dev["VettIDEnvironment"] = "devstack"
        #expect(try #require(AppEnvironment(infoDictionary: dev)).timeScales == .development)
    }

    /// The tests' own copy of the production pins folder (the same `ReleaseLogPins/releaselog-pins-production` the Release
    /// build bundles; a Debug app holds none).
    final class BundleToken {}
    static var testPins: Bundle { Bundle(for: BundleToken.self) }

    /// IOS-PLAN §4.22: the release log values are VettIDAttestation's per channel, never the Info.plist's. Production loads
    /// its pins (`rekor.sigstore.dev`, cutover serial 1, the TrustedRoot) from the pins bundle, a Release build's own
    /// resources; staging has no cutover serial yet, so its builds ignore `tlog` and their attestation screen shows line 2
    /// "Not checked", never "Passed". Debug, Staging and the dev stack hold no production pins and never ask for them:
    /// they are built here with the Debug app's bundle, which has none, and a request would stop the test.
    @Test func onlyProductionPinsTheReleaseLog() throws {
        for kind in ["production", "staging", "debug", "devstack"] {
            var info = Self.production
            info["VettIDEnvironment"] = kind
            if kind == "production" {
                let env = try #require(AppEnvironment(infoDictionary: info, pinsBundle: Self.testPins))
                let pins = try #require(env.releaseLog)
                #expect(pins.host == "rekor.sigstore.dev" && pins.fromSerial == 1)
                let trust = try env.trust()
                #expect(trust.releaseLog?.host == pins.host && trust.releaseLog?.fromSerial == pins.fromSerial)
            } else {
                let env = try #require(AppEnvironment(infoDictionary: info))
                let held = Bundle.main.url(forResource: "pins.json", withExtension: nil, subdirectory: ReleaseLogPinned.productionDirectory)
                #expect(held == nil, "\(kind)")
                let trust = try env.trust()
                #expect(env.releaseLog == nil && trust.releaseLog == nil, "\(kind)")
            }
        }
        #expect(ReleaseLogPinned.staging == nil)
        // The tests run a Debug build: it never pins them.
        #expect(try AppEnvironment.current.trust().releaseLog == nil)
    }

    /// The Info.plist's VettIDReleaseLogProduction says "pinned" because production does pin the release log (its pins are
    /// loadable, here from the tests' copy of the folder): scripts/release-check.sh reads it, with the pins in the
    /// compiled app, to refuse shipping a Release archive whose production pins nothing (IOS-PLAN §4.22, VAULT-RELEASES
    /// §7.1 step 2).
    @Test func theInfoPlistSaysProductionPinsTheReleaseLog() throws {
        let marker = Bundle.main.object(forInfoDictionaryKey: "VettIDReleaseLogProduction") as? String
        #expect(marker == "pinned")
        _ = try ReleaseLogPinned.loadProduction(in: Self.testPins)
    }
}
