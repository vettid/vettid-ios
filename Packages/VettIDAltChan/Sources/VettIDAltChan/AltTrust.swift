import Foundation
import VettIDAttestation

/// What the app pins for the alternate channel (VAULT-MESSAGING §11.2, §11.10.1): the AWS Nitro root, the manifest
/// keys and the release log values. ``production`` is the Release build's; the Staging and Debug builds' (the staging
/// manifest key) and the dev stack's TEST-ONLY anchors are made by the app target, never in this package. Mirrors
/// vettid-android `AltTrust`.
public struct AltTrust: Sendable {
    public let nitroRoots: [[UInt8]]
    public let manifestKeys: [ManifestKey]
    /// The time scales this build accepts (STAGING-TIME-SCALE §4 item 4): production's (only 1) unless the build says.
    public let timeScales: TimeScalePolicy
    /// The release log check's pinned values (VAULT-MESSAGING §11.10.1, ``ReleaseLogPinned``); nil for a build that does
    /// not check the log, which ignores `tlog`. No default: every caller says which.
    public let releaseLog: ReleaseLogPins?

    public init(
        nitroRoots: [[UInt8]], manifestKeys: [ManifestKey], timeScales: TimeScalePolicy = .production, releaseLog: ReleaseLogPins?
    ) {
        self.nitroRoots = nitroRoots
        self.manifestKeys = manifestKeys
        self.timeScales = timeScales
        self.releaseLog = releaseLog
    }

    /// Production's anchors, with the release log values [releaseLog] the app loaded from its Release resources
    /// (``ReleaseLogPinned/production(in:)``). Not optional: a production trust that checks no log cannot be made.
    public static func production(releaseLog: ReleaseLogPins) -> AltTrust {
        AltTrust(nitroRoots: [NitroRoot.der], manifestKeys: ManifestKeys.production, releaseLog: releaseLog)
    }
}
