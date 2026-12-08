import Foundation

/// What the member is told when the release log check fails (VAULT-MESSAGING §11.10.1). Both apps map each failure to
/// the same one of these.
public enum ReleaseLogMessage: Sendable, Equatable {
    /// "Update the app to continue": this build cannot check the release list and a newer one can (a log or key the
    /// pinned root lacks, or a `dsse` entry of an `apiVersion` this build does not accept).
    case updateApp
    /// "VettID's release list could not be checked against the public log", with a retry: every other failure.
    case couldNotCheck
}

/// Why the release log check refused a manifest: the check's own reason, which the tests assert so that no vector
/// passes by failing an earlier step. A failure means the manifest is not trusted (VAULT-MESSAGING §11.10.1).
public enum ReleaseLogFailure: Error, Sendable, Equatable {
    // 1. The serial and `sig`.
    case serialBelowCutover
    case manifestSigHighS
    case manifestKeyUnknown
    /// The parsed manifest handed to the check is not the served document's (a caller's mistake).
    case manifestMismatch
    // 2. The bundle.
    case tlogMissing
    case tlogTooLarge
    case bundleMalformed
    case payloadNotEmpty
    case bundleHasCertificates
    case entryCount
    // 3. The envelope.
    case payloadType
    case envelopeSignatureCount
    case envelopeSignatureEncoding
    case envelopeSignatureHighS
    case envelopeSignatureInvalid
    // 4. The entry.
    case bodyMalformed
    case entryKind
    case entryApiVersion
    case payloadHash
    case bodySignatureCount
    case verifierKey
    case bodySignature
    // 5. The log.
    /// A `logId` the pinned root does not list.
    case logUnknown
    /// A `logId` the root lists only for another host than the channel's.
    case logNotAccepted
    case logKeyUnsupported
    case inclusionProof
    case checkpointMalformed
    case checkpointMismatch
    case checkpointOrigin
    case checkpointKeyID
    case checkpointTwoSignatures
    case checkpointSignature
    case signedEntryTimestamp
    case logKeyNotValidAtTime

    /// The member-facing message (VAULT-MESSAGING §11.10.1, "A failure"). A checkpoint without a signature line under
    /// the listed log's key ID, and a listed key outside its validity at the integrated time, are bad log data, not a
    /// log this build cannot read: "could not be checked" (owner decision a, GC #23542).
    public var message: ReleaseLogMessage {
        switch self {
        case .logUnknown, .logNotAccepted, .logKeyUnsupported, .entryApiVersion: .updateApp
        default: .couldNotCheck
        }
    }

    /// The attestation screen's line that fails: a high-s `sig` fails line 1 ("Signed by VettID"), every other
    /// failure line 2 ("Logged publicly").
    public var attestationLine: Int {
        switch self {
        case .manifestSigHighS, .manifestKeyUnknown, .manifestMismatch: 1
        default: 2
        }
    }
}
