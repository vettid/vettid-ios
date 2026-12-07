import CryptoKit
import Foundation
import Testing
@testable import VettIDAttestation
import VettIDCrypto

// Checks stay on one line each.
// swiftlint:disable line_length

/// The release log check (VAULT-MESSAGING §11.10.1 "The release log check", IOS-PLAN §4.22) against a synthetic Rekor
/// v1 log (``TestReleaseLog``). Each failing case asserts the check's own reason, its message and its attestation
/// line, so no case passes by failing an earlier step. The vectors of vettid.org `testdata/release-log/` are added when
/// they exist.
@Suite struct ReleaseLogCheckTests {
    let log = TestReleaseLog()
    typealias Scenario = TestReleaseLog.Scenario

    private func scenario(_ edit: (inout Scenario) -> Void) -> Scenario {
        var s = Scenario()
        edit(&s)
        return s
    }

    /// Expects the scenario to fail with [reason].
    private func expectFailure(_ reason: ReleaseLogFailure, _ edit: (inout Scenario) -> Void, fromSerial: UInt64 = 1, root: [UInt8]? = nil, sourceLocation: SourceLocation = #_sourceLocation) throws {
        switch try log.run(scenario(edit), fromSerial: fromSerial, root: root) {
        case .success: Issue.record("expected \(reason), the check passed", sourceLocation: sourceLocation)
        case .failure(let f): #expect(f == reason, sourceLocation: sourceLocation)
        }
    }

    private func expectPass(_ edit: (inout Scenario) -> Void = { _ in }, root: [UInt8]? = nil, sourceLocation: SourceLocation = #_sourceLocation) throws -> LoggedEntry? {
        switch try log.run(scenario(edit), root: root) {
        case .success(let e): return e
        case .failure(let f):
            Issue.record("expected a pass, got \(f)", sourceLocation: sourceLocation)
            return nil
        }
    }

    // MARK: Passing

    @Test func aValidEntryPassesAndIsKept() throws {
        let e = try #require(try expectPass())
        #expect(e == LoggedEntry(host: "rekor.sigstage.dev", logIndex: 123_456_789, integratedTime: Date(timeIntervalSince1970: 1_796_000_000)))
    }

    @Test func anAbsentPayloadPasses() throws { _ = try expectPass { $0.payload = nil } }

    @Test func extraNoteLinesAfterTheRootHashPass() throws { _ = try expectPass { $0.extraNoteLines = ["Timestamp: 1796000000", "more"] } }

    @Test func aWitnessSignatureLineIsIgnored() throws { _ = try expectPass { $0.witnessLine = true } }

    @Test func aBrokenTimestampIsNotRead() throws { _ = try expectPass { $0.timestamp = "{\"rfc3161Timestamps\":[{\"signedTimestamp\":\"broken\"}]}" } }

    /// The log signs with Go's ECDSA, which does not normalize s: the checkpoint and the SET may be high s.
    @Test func highSLogSignaturesPass() throws { _ = try expectPass { $0.checkpointHighS = true; $0.setHighS = true } }

    @Test func theFirstEntryOfEachProofPositionPasses() throws {
        for (leaves, index) in [(1, 0), (2, 0), (2, 1), (7, 6), (8, 7), (13, 0), (13, 12), (16, 9)] as [(Int, UInt64)] {
            _ = try expectPass { $0.leaves = leaves; $0.index = index }
        }
    }

    // MARK: 1. The serial and `sig`

    @Test func aSerialBelowTheCutoverFailsLine2() throws {
        try expectFailure(.serialBelowCutover, { $0.serial = 5 }, fromSerial: 6)
        #expect(ReleaseLogFailure.serialBelowCutover.attestationLine == 2)
        #expect(ReleaseLogFailure.serialBelowCutover.message == .couldNotCheck)
    }

    @Test func theCutoverSerialItselfIsChecked() throws {
        if case .failure(let f) = try log.run(scenario { $0.serial = 6 }, fromSerial: 6) { Issue.record("\(f)") }
    }

    @Test func aHighSManifestSigFailsLine1() throws {
        try expectFailure(.manifestSigHighS) { $0.manifestSigHighS = true }
        #expect(ReleaseLogFailure.manifestSigHighS.attestationLine == 1)
    }

    // MARK: 2. The bundle

    @Test func aMissingTlogFails() throws { try expectFailure(.tlogMissing) { $0.tlog = .absent } }
    @Test func aTlogThatIsNotAStringFails() throws { try expectFailure(.bundleMalformed) { $0.tlog = .notString } }
    @Test func aTlogThatIsNotBase64Fails() throws { try expectFailure(.bundleMalformed) { $0.tlog = .notBase64 } }
    @Test func anOversizedTlogFails() throws { try expectFailure(.tlogTooLarge) { $0.tlog = .raw([UInt8](repeating: 0x20, count: LogBundle.maxBytes + 1)) } }
    @Test func aTlogAtTheLimitIsReadAsABundle() throws { try expectFailure(.bundleMalformed) { $0.tlog = .raw([UInt8](repeating: 0x20, count: LogBundle.maxBytes)) } }
    @Test func aMalformedBundleFails() throws { try expectFailure(.bundleMalformed) { $0.tlog = .raw(Array("{\"mediaType\":".utf8)) } }
    @Test func anotherBundleVersionFails() throws { try expectFailure(.bundleMalformed) { $0.mediaType = "application/vnd.dev.sigstore.bundle.v0.2+json" } }
    @Test func aServedPayloadFails() throws { try expectFailure(.payloadNotEmpty) { $0.payload = "e30=" } }
    @Test func aCertificateFails() throws { try expectFailure(.bundleHasCertificates) { $0.certificate = true } }
    @Test func twoEntriesFail() throws { try expectFailure(.entryCount) { $0.entries = 2 } }
    @Test func noEntryFails() throws { try expectFailure(.entryCount) { $0.entries = 0 } }

    // MARK: 3. The envelope

    @Test func anotherPayloadTypeFails() throws { try expectFailure(.payloadType) { $0.payloadType = "application/vnd.in-toto+json" } }
    @Test func twoEnvelopeSignaturesFail() throws { try expectFailure(.envelopeSignatureCount) { $0.envelopeSigs = { [$0, $0] } } }
    @Test func anEnvelopeSignatureThatIsNotDerFails() throws { try expectFailure(.envelopeSignatureEncoding) { $0.envelopeSigs = { [Array(EcdsaDer.raw($0)!)] } } }
    @Test func aNonMinimalDerEnvelopeSignatureFails() throws {
        // The same r and s, r with one needless leading zero byte.
        try expectFailure(.envelopeSignatureEncoding) { $0.envelopeSigs = { [TestReleaseLog.der(EcdsaDer.raw($0)!, padR: true)] } }
    }
    @Test func aHighSEnvelopeSignatureFails() throws { try expectFailure(.envelopeSignatureHighS) { $0.envelopeSigs = { [TestReleaseLog.der(TestReleaseLog.negateS(EcdsaDer.raw($0)!))] } } }
    @Test func anEnvelopeSignedByAnotherKeyFails() throws { try expectFailure(.envelopeSignatureInvalid) { $0.envelopeSigner = P256.Signing.PrivateKey() } }

    // MARK: 4. The entry is this envelope

    @Test func aHashedrekordEntryCannotBeChecked() throws {
        try expectFailure(.entryKind) { $0.kind = "hashedrekord" }
        #expect(ReleaseLogFailure.entryKind.message == .couldNotCheck)
    }

    @Test func anotherDsseApiVersionAsksForAnUpdate() throws {
        try expectFailure(.entryApiVersion) { $0.apiVersion = "0.0.2" }
        #expect(ReleaseLogFailure.entryApiVersion.message == .updateApp)
    }

    @Test func aKindVersionUnlikeTheBodyFails() throws { try expectFailure(.bodyMalformed) { $0.kindVersion = ("dsse", "0.0.2") } }
    @Test func aPayloadHashOfOtherBytesFails() throws { try expectFailure(.payloadHash) { $0.payloadHashOf = Array("other".utf8) } }
    @Test func twoBodySignaturesFail() throws { try expectFailure(.bodySignatureCount) { $0.bodySigs = { [$0, $0] } } }
    @Test func anotherVerifierKeyFails() throws { try expectFailure(.verifierKey) { $0.verifierPem = TestReleaseLog.pem(Array(P256.Signing.PrivateKey().publicKey.derRepresentation)) } }
    @Test func theRightKeyInsideACertificateFails() throws {
        // Not a real certificate: any CERTIFICATE block is refused before it is read.
        try expectFailure(.verifierKey) { $0.verifierPem = TestReleaseLog.pem(Array(log.signer.key.publicKey.derRepresentation), type: "CERTIFICATE") }
    }
    @Test func aBodySignatureThatIsNotTheEnvelopesFails() throws {
        let other = TestReleaseLog.der(Array(try P256.Signing.PrivateKey().signature(for: [1]).rawRepresentation))
        try expectFailure(.bodySignature) { $0.bodySigs = { _ in [other] } }
    }

    // MARK: 5. The log

    @Test func aLogTheRootDoesNotListAsksForAnUpdate() throws {
        try expectFailure(.logNotAccepted) { $0.bundleLogID = Bytes.sha256([9]) }
        #expect(ReleaseLogFailure.logNotAccepted.message == .updateApp)
    }

    @Test func anEntryFromAnotherHostAsksForAnUpdate() throws {
        try expectFailure(.logNotAccepted, { _ in }, root: log.rootJson(baseUrl: "https://log2025-1.rekor.sigstage.dev"))
    }

    @Test func aLogKeyThatIsNotP256AsksForAnUpdate() throws {
        try expectFailure(.logKeyUnsupported, { _ in }, root: log.rootJson(keyDetails: "PKIX_ED25519"))
        #expect(ReleaseLogFailure.logKeyUnsupported.message == .updateApp)
    }

    @Test func aBrokenInclusionProofFails() throws { try expectFailure(.inclusionProof) { $0.editPath = { p in var p = p; p[0][0] ^= 1; return p } } }
    @Test func aShortInclusionProofFails() throws { try expectFailure(.inclusionProof) { $0.editPath = { Array($0.dropLast()) } } }
    @Test func aLongInclusionProofFails() throws { try expectFailure(.inclusionProof) { $0.editPath = { $0 + [Bytes.sha256([1])] } } }
    @Test func aProofOfAnotherTreeSizeFails() throws { try expectFailure(.checkpointMismatch) { $0.proofTreeSize = 12 } }

    @Test func aMalformedCheckpointFails() throws { try expectFailure(.checkpointMalformed) { $0.checkpointRaw = "rekor.sigstage.dev - 1\n11\n" } }
    @Test func aCheckpointWithAnotherOriginFails() throws { try expectFailure(.checkpointOrigin) { $0.origin = "rekor.sigstore.dev - 2605736670972794746" } }
    @Test func aCheckpointOriginWithoutATreeIDFails() throws { try expectFailure(.checkpointOrigin) { $0.origin = "rekor.sigstage.dev - " } }
    @Test func aWrongNoteKeyIDFails() throws { try expectFailure(.checkpointKeyID) { $0.checkpointKeyID = [0, 0, 0, 0] } }
    /// A note's names hold no spaces, so a line named by the whole origin is not a signature line at all.
    @Test func aSignatureLineNamedByTheOriginFails() throws { try expectFailure(.checkpointMalformed) { $0.checkpointName = "rekor.sigstage.dev - 2605736670972794746" } }
    @Test func aSignatureLineNamedByAnotherHostFails() throws { try expectFailure(.checkpointKeyID) { $0.checkpointName = "rekor.sigstore.dev" } }
    @Test func aCheckpointSignedByAnUnpinnedKeyFails() throws { try expectFailure(.checkpointSignature) { $0.checkpointSigner = P256.Signing.PrivateKey() } }
    @Test func twoMatchingSignatureLinesFail() throws { try expectFailure(.checkpointTwoSignatures) { $0.checkpointSigLines = 2 } }

    @Test func aBadSignedEntryTimestampFails() throws { try expectFailure(.signedEntryTimestamp) { $0.editSet = { var s = $0; s[s.count - 1] ^= 1; return s } } }
    @Test func aSetSignedByAnotherKeyFails() throws { try expectFailure(.signedEntryTimestamp) { $0.setSigner = P256.Signing.PrivateKey() } }
    @Test func aSetOverAnotherIndexFails() throws { try expectFailure(.signedEntryTimestamp) { $0.setLogIndex = 123_456_790 } }
    @Test func aSetOverAnotherTimeFails() throws { try expectFailure(.signedEntryTimestamp) { $0.setIntegratedTime = 1_796_000_001 } }

    @Test func aLogKeyNotYetValidAtTheIntegratedTimeFails() throws {
        try expectFailure(.logKeyNotValidAtTime, { _ in }, root: log.rootJson(start: "2027-01-01T00:00:00Z"))
    }

    @Test func aLogKeyExpiredAtTheIntegratedTimeFails() throws {
        try expectFailure(.logKeyNotValidAtTime, { _ in }, root: log.rootJson(end: "2026-01-01T00:00:00Z"))
    }

    // MARK: The pinned root

    @Test func aRootWhoseLogIDIsNotItsKeysIsRefused() throws {
        #expect(throws: AttestationError.self) { try ReleaseLogRoot(json: log.rootJson(spki: Array(P256.Signing.PrivateKey().publicKey.derRepresentation))) }
    }

    @Test func aRootOfAnotherMediaTypeIsRefused() throws {
        let json = (String(bytes: log.rootJson(), encoding: .utf8) ?? "").replacingOccurrences(of: "version=0.1", with: "version=0.2")
        #expect(throws: AttestationError.self) { try ReleaseLogRoot(json: Array(json.utf8)) }
    }

    // MARK: Messages

    @Test func onlyAnUnacceptedLogOrKeyOrApiVersionAsksForAnUpdate() {
        let update: Set<String> = ["logNotAccepted", "logKeyUnsupported", "entryApiVersion"]
        let all: [ReleaseLogFailure] = [
            .serialBelowCutover, .manifestSigHighS, .manifestKeyUnknown, .tlogMissing, .tlogTooLarge, .bundleMalformed, .payloadNotEmpty,
            .bundleHasCertificates, .entryCount, .payloadType, .envelopeSignatureCount, .envelopeSignatureEncoding, .envelopeSignatureHighS,
            .envelopeSignatureInvalid, .bodyMalformed, .entryKind, .entryApiVersion, .payloadHash, .bodySignatureCount, .verifierKey,
            .bodySignature, .logNotAccepted, .logKeyUnsupported, .inclusionProof, .checkpointMalformed, .checkpointMismatch, .checkpointOrigin,
            .checkpointKeyID, .checkpointTwoSignatures, .checkpointSignature, .signedEntryTimestamp, .logKeyNotValidAtTime,
        ]
        for f in all {
            #expect((f.message == .updateApp) == update.contains("\(f)"), "\(f)")
        }
    }
}

// swiftlint:enable line_length
