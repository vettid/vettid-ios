import Foundation

/// The app's checks of an enclave (ANDROID-PLAN 0.1.124 §4 "Attestation in detail"; VAULT-MESSAGING §11.2), in the order the
/// app makes them. Each is one line of the attestation screen. Mirrors vettid-android `EnclaveCheck`.
public enum AttestationCheck: String, CaseIterable, Codable, Sendable {
    /// The release manifest's format, its signature under a pinned key, its serial not going back (§11.10.1).
    case manifest
    /// (VAULT-MESSAGING §11.10.1 "The release log check") The manifest's entry in the release transparency log: "Logged
    /// publicly", line 2. Passed only with the entry it verified (``EnclaveRecord/loggedEntry``); a build that does not pin
    /// the check never passes it (``EnclaveRecord/result(_:)``).
    case log
    /// The document's format (a COSE_Sign1, ES384 only) and its certificate chain to the pinned AWS Nitro root.
    case chain
    /// The document's COSE_Sign1 ES384 signature by the chain's leaf.
    case signature
    /// The descriptor's format, and user_data = SHA-256("vettid/vms/2/etk" ‖ descriptor).
    case key
    /// Less than 26 hours old, at most 5 minutes ahead of the phone's clock.
    case recent
    /// No debug PCRs.
    case notDebug
    /// The descriptor's `release` equals PCR0.
    case ownRelease
    /// `not_after` in the future and at most 24 h + 5 min after the document.
    case validity
    /// PCR0–2 equal to an entry of the manifest.
    case match

    var index: Int { Self.allCases.firstIndex(of: self) ?? 0 }
}

/// One line's state. "Passed" only with a recorded pass; anything not run is ``notRun``.
public enum CheckResult: String, Codable, Sendable {
    case passed, failed, notRun
}

/// Why a verification whose nine checks all passed was still refused (ANDROID-PLAN 0.1.124: "Every check passed, but…";
/// the reasons 0.1.125). Mirrors vettid-android `EnclaveRefusal`.
public enum EnclaveRefusal: String, Codable, Sendable {
    /// The release is not `active`, and this was an enrollment.
    case notActive
    /// The release is older than one this phone has unlocked into (§11.10.6).
    case olderRelease
    /// The verified descriptor names another instance than the one the request would go to.
    case otherInstance
    /// (STAGING-TIME-SCALE §4 item 4) The release's time scale is one this build does not accept.
    case timeScale
}

/// The record of one verification of the enclave instance the vault runs on (ANDROID-PLAN 0.1.124 §4 "Attestation in
/// detail", IOS-PLAN §6.9): each check's result, the values the attestation screen shows, and when it was made. Public
/// material only: nothing of the account, the phone or a secret.
///
/// A value is in the record only once what carries it has been read; whether it may be shown plainly is
/// ``verified(_:)`` of the checks it rests on (the screen says "Not verified" otherwise). The results can only be made by
/// ``results(passed:failed:)``, so a "Passed" never follows a check that did not pass. Mirrors vettid-android
/// `EnclaveRecord`.
public struct EnclaveRecord: Equatable, Sendable {
    public var at: Date
    public private(set) var results: [AttestationCheck: CheckResult]
    /// The manifest's signing key id and serial: once ``AttestationCheck/manifest`` passed.
    public var manifestKeyID: String?
    public var manifestSerial: UInt64?
    /// The verified release log entry of the manifest this verification used (VAULT-MESSAGING §11.10.1 "What is kept"):
    /// once ``AttestationCheck/log`` passed; nil in a build that does not check the log.
    public var loggedEntry: LoggedEntry?
    public var pcr0: String?
    public var pcr1: String?
    public var pcr2: String?
    /// The attestation document's timestamp.
    public var attestedAt: Date?
    /// The descriptor's `not_after`.
    public var notAfter: Date?
    /// The matching manifest entry: once ``AttestationCheck/match`` passed.
    public var releaseNumber: UInt64?
    public var releaseStatus: ReleaseStatus?
    public var releaseEndsAt: Date?
    public var refusal: EnclaveRefusal?

    /// [passed] checks passed, in order, and the next one failed when [failed].
    public init(at: Date, passed: Int, failed: Bool) {
        self.at = at
        results = Self.results(passed: passed, failed: failed)
    }

    /// [c]'s state on the screen. Line 2 ("Logged publicly") reads "Passed" only with the entry it verified: in a build that
    /// does not check the log (a Debug build, or a channel whose values are not pinned yet) the manifest goes on to the
    /// enclave's checks with no entry, and line 2 reads "Not checked", never "Passed" (IOS-PLAN §4.22).
    public func result(_ c: AttestationCheck) -> CheckResult {
        let r = results[c] ?? .notRun
        if c == .log, r == .passed, loggedEntry == nil { return .notRun }
        return r
    }

    /// Every one of [checks] passed.
    public func verified(_ checks: AttestationCheck...) -> Bool { checks.allSatisfy { result($0) == .passed } }

    /// The check that failed, or nil.
    public var failed: AttestationCheck? { AttestationCheck.allCases.first { result($0) == .failed } }

    /// Every line reads "Passed": line 2 only with its entry, so a verification by a build that does not check the log is
    /// never "every check passed" (its line 2 reads "Not checked").
    public var allPassed: Bool { AttestationCheck.allCases.allSatisfy { result($0) == .passed } }

    /// Every check ran and none failed: line 2 also when this build does not check the log (it reads "Not checked"). A
    /// refusal comes only after such a run (``refusal``).
    public var completed: Bool { AttestationCheck.allCases.allSatisfy { results[$0] == .passed } }

    /// How many checks passed, in order (the run so far; line 2 counted also when this build does not check the log).
    public var passedCount: Int { AttestationCheck.allCases.prefix { results[$0] == .passed }.count }

    /// This record with [passed] checks passed and the next one failed when [failed]; every later one not run.
    func with(passed: Int, failed: Bool) -> EnclaveRecord {
        var r = self
        r.results = Self.results(passed: passed, failed: failed)
        return r
    }

    /// The results when [passed] passed, in order, and the next one failed ([failed]); every later check is
    /// ``CheckResult/notRun``.
    static func results(passed: Int, failed: Bool) -> [AttestationCheck: CheckResult] {
        Dictionary(uniqueKeysWithValues: AttestationCheck.allCases.map { c in
            let i = c.index
            return (c, i < passed ? .passed : failed && i == passed ? .failed : .notRun)
        })
    }

    /// [results] read back (a stored record): only a run, the passes in order followed by at most one failure and nothing
    /// after it; anything else is nil, so the screen never shows a pass that was not recorded in order.
    /// Line 2 stored "Not checked" while a later line ran is the record of a build that does not check the log: read as
    /// part of the run, and still "Not checked" on screen unless the record holds the entry. A record stored before the
    /// release log check has no line 2 at all: read the same way, so it shows line 2 "Not checked" (ANDROID-PLAN 0.1.151
    /// "The release log check", Tests) and is not dropped.
    public static func run(_ stored: [AttestationCheck: CheckResult]) -> (passed: Int, failed: Bool)? {
        var results = stored
        if results[.log] == nil { results[.log] = .notRun }
        guard Set(results.keys) == Set(AttestationCheck.allCases) else { return nil }
        if results[.log] == .notRun, let next = results[.chain], next != .notRun { results[.log] = .passed }
        let passed = AttestationCheck.allCases.prefix { results[$0] == .passed }.count
        let failed = passed < AttestationCheck.allCases.count && results[AttestationCheck.allCases[passed]] == .failed
        guard Self.results(passed: passed, failed: failed) == results else { return nil }
        return (passed, failed)
    }

    /// A manifest refused (its signature, key, format or serial): line 1 failed, nothing else checked.
    public static func manifestFailed(at: Date) -> EnclaveRecord { EnclaveRecord(at: at, passed: 0, failed: true) }

    /// A manifest [m] (signature, format and serial rule passed) refused by the release log check [f]: line 1 passed, with
    /// its key id and serial, line 2 failed and nothing else checked; a high-s `sig` fails line 1 instead
    /// (VAULT-MESSAGING §11.10.1, ``ReleaseLogFailure/attestationLine``).
    public static func logFailed(_ f: ReleaseLogFailure, manifest m: ReleaseManifest, at: Date) -> EnclaveRecord {
        guard f.attestationLine == 2 else { return manifestFailed(at: at) }
        var r = EnclaveRecord(at: at, passed: 1, failed: true)
        r.manifestKeyID = m.keyID
        r.manifestSerial = m.serial
        return r
    }
}

/// Where a verification's record goes: the phone keeps the last one (IOS-PLAN §6.9). Mirrors vettid-android
/// `EnclaveRecords`.
public protocol EnclaveRecords: Sendable {
    func record(_ r: EnclaveRecord)
}

/// A verification: the verified enclave, or the failure; and its record either way. Mirrors vettid-android
/// `EnclaveVerification`.
public struct EnclaveVerification: Sendable {
    public let record: EnclaveRecord
    private let verified: VerifiedEnclave?
    private let failure: AttestationError?

    public init(_ enclave: VerifiedEnclave, record: EnclaveRecord) {
        verified = enclave
        failure = nil
        self.record = record
    }

    public init(failure: AttestationError, record: EnclaveRecord) {
        verified = nil
        self.failure = failure
        self.record = record
    }

    /// The verified enclave, or the failure thrown.
    public func enclave() throws -> VerifiedEnclave {
        if let verified { return verified }
        throw failure ?? AttestationError.format("verification")
    }
}
