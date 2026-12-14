import Foundation
import VettIDAltChan
import VettIDAttestation

/// The environment a build talks to, fixed by its build configuration
/// (IOS-PLAN §5 "Build configurations"). The values come from
/// `Config/<configuration>.xcconfig` through the app's Info.plist.
struct AppEnvironment: Equatable, Sendable {
    enum Kind: String, Sendable {
        case production
        case staging
        case debug
        case devstack

        /// The development builds (Debug, DevStack) allow screenshots from the start (ID10, the screen catalog).
        var screenshotsByDefault: Bool { self == .debug || self == .devstack }
    }

    let kind: Kind
    let accountHost: String
    /// The relay's host (`relay.vettid.org`; the dev stack's `relay.vettid.test`, mapped to its port).
    let relayHost: String
    /// Where the release manifest is served (`vettid.org`, `staging.vettid.org`; the dev stack's member API).
    let manifestHost: String
    /// The manifest keys a Staging, Debug or DevStack build pins (SPKI DER, base64, comma-separated): the staging
    /// channel's key A in Staging and Debug. Release ignores it and pins ``ManifestKeys/production``, which is in code.
    let manifestKeys: [String]
    /// The public votes site (`votes.vettid.org`, `votes.staging.vettid.org`); nil on the dev stack, which has none.
    let votesHost: String?
    /// The bundle that holds this build's release log pins (`releaselog-pins-production/`, in a Release build only); the
    /// tests pass a bundle of their own. Asked only in the production environment.
    let pinsBundle: Bundle

    /// Reads the environment from an Info.plist dictionary; `nil` when a
    /// key is missing or unknown.
    init?(infoDictionary: [String: Any], pinsBundle: Bundle = .main) {
        guard
            let raw = infoDictionary["VettIDEnvironment"] as? String,
            let kind = Kind(rawValue: raw),
            let host = infoDictionary["VettIDAccountHost"] as? String,
            !host.isEmpty,
            let relay = infoDictionary["VettIDRelayHost"] as? String,
            !relay.isEmpty,
            let manifest = infoDictionary["VettIDManifestHost"] as? String,
            !manifest.isEmpty
        else { return nil }
        self.kind = kind
        self.accountHost = host
        self.relayHost = relay
        self.manifestHost = manifest
        let keys = (infoDictionary["VettIDManifestKeys"] as? String) ?? ""
        self.manifestKeys = keys.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let votes = ((infoDictionary["VettIDVotesHost"] as? String) ?? "").trimmingCharacters(in: .whitespaces)
        self.votesHost = votes.isEmpty ? nil : votes
        self.pinsBundle = pinsBundle
    }

    /// This build's environment. A build without one is misconfigured.
    static let current: AppEnvironment = {
        guard let env = AppEnvironment(infoDictionary: Bundle.main.infoDictionary ?? [:]) else {
            preconditionFailure("Info.plist lacks the VettID environment keys")
        }
        return env
    }()

    /// The dev stack's member API and manifest are plain HTTP on the Mac (vettid-vault `cmd/devstack`); everything
    /// else is HTTPS.
    private var scheme: String { kind == .devstack ? "http" : "https" }

    /// The member API origin, which setup codes name exactly (VAULT-MESSAGING §11.12.1).
    var apiOrigin: String { "\(scheme)://\(accountHost)" }

    var manifestURL: String { "\(scheme)://\(manifestHost)\(MemberApiClient.manifestPath)" }

    /// The relay base URL tokens name (`aud`): always HTTPS (the dev stack maps it to its port).
    var relayURL: String { "https://\(relayHost)" }

    /// The public votes site's base URL, always HTTPS; nil where the build has no site.
    var votesURL: String? { votesHost.map { "https://\($0)" } }

    /// The pinned Nitro root and manifest keys (§11.2, §11.10.1): production's in Release; the staging channel's key A
    /// in Staging and Debug. The dev stack's TEST-ONLY anchors come from its control port, in the VettIDDevStack app only
    /// (AppDevStack/DevStackWiring.swift); the VettID app built in the DevStack configuration pins what Debug pins and
    /// verifies nothing the dev stack serves.
    func trust() throws -> AltTrust {
        guard kind != .production else { return .production(releaseLog: ReleaseLogPinned.production(in: pinsBundle)) }
        return AltTrust(
            nitroRoots: [NitroRoot.der], manifestKeys: try manifestKeys.map { try ManifestKey(base64: $0) }, timeScales: timeScales,
            releaseLog: releaseLog
        )
    }

    /// The release log values this build pins (VAULT-MESSAGING §11.10.1; IOS-PLAN §4.22), in VettIDAttestation per channel,
    /// never in an xcconfig: production's are loaded from the Release build's own resources (``ReleaseLogPinned/production(in:)``,
    /// asked only here, in the production environment) and staging's are ``ReleaseLogPinned/staging`` (not yet). Debug,
    /// Staging and the dev stack hold no production pins and never ask for them; their attestation screen shows line 2 "Not
    /// checked".
    var releaseLog: ReleaseLogPins? {
        switch kind {
        case .production: ReleaseLogPinned.production(in: pinsBundle)
        case .staging: ReleaseLogPinned.staging
        case .debug, .devstack: nil
        }
    }

    /// The signed tag prefix of this build's channel (VAULT-RELEASES §5.2; ANDROID-PLAN 0.1.124 "Source" on the attestation
    /// screen): Debug talks to staging; nil on the dev stack, whose releases no tag names.
    var releaseTagPrefix: String? {
        switch kind {
        case .production: "release/prod/"
        case .staging, .debug: "release/staging/"
        case .devstack: nil
        }
    }

    /// The time scales this build accepts from a vault (STAGING-TIME-SCALE §4 item 4, §5.2): production only 1 (in
    /// ``AltTrust/production``); Staging and Debug, which talk to staging, 1 and 24; DevStack the dev stack's 1 to 86,400.
    var timeScales: TimeScalePolicy {
        switch kind {
        case .production: .production
        case .staging, .debug: .staging
        case .devstack: .development
        }
    }
}
