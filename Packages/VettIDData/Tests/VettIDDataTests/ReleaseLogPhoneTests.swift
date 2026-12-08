import CryptoKit
import Foundation
import Testing
import VettIDAltChan
import VettIDAttestation
import VettIDCrypto
@testable import VettIDData
import VettIDDataTesting
import VettIDKeys

// Expected texts stay on one line each.
// swiftlint:disable line_length

/// The release log check on the phone (VAULT-MESSAGING §11.10.1; ANDROID-PLAN 0.1.151 "The release log check"): a
/// manifest refused by it fails the enrollment with one of its two messages (the record's line 2 is the alternate
/// channel's tests'); a
/// canary manifest without a valid entry is not installed. ``FakeVaultService`` serves manifests without `tlog`, so a phone
/// that pins the values (here a TrustedRoot of a log made by the test) refuses them.
@MainActor
@Suite(.serialized) struct ReleaseLogPhoneTests {
    /// A TrustedRoot listing one log, of a key made here: nothing the fake service serves is in it.
    static func pins(fromSerial: UInt64 = 1) throws -> ReleaseLogPins {
        let key = P256.Signing.PrivateKey().publicKey.derRepresentation
        let root = """
        {"mediaType":"\(ReleaseLogRoot.mediaType)","tlogs":[{"baseUrl":"https://rekor.sigstage.dev","hashAlgorithm":"SHA2_256",\
        "publicKey":{"rawBytes":"\(key.base64EncodedString())","keyDetails":"PKIX_ECDSA_P256_SHA_256",\
        "validFor":{"start":"2021-01-01T00:00:00Z"}},"logId":{"keyId":"\(Base64s.encodeStd(Bytes.sha256(Array(key))))"}}],\
        "ctlogs":[],"certificateAuthorities":[],"timestampAuthorities":[]}
        """
        return ReleaseLogPins(root: try ReleaseLogRoot(json: Array(root.utf8)), host: "rekor.sigstage.dev", fromSerial: fromSerial)
    }

    @Test func theTwoMessagesAreTheApprovedTexts() {
        #expect(FailureKind.releaseLogUpdateApp.message == "Update the app to continue. This version can't check VettID's latest release list.")
        #expect(FailureKind.releaseLogFailed.message == "VettID's release list could not be checked against the public log. Try again.")
        #expect(FailureKind.releaseLogUpdateApp.messageKey == "release_log_update_app")
        #expect(FailureKind.releaseLogFailed.messageKey == "release_log_failed")
        // Each failure maps to the message VAULT-MESSAGING §11.10.1 gives it.
        for f in [ReleaseLogFailure.logUnknown, .logNotAccepted, .logKeyUnsupported, .entryApiVersion] {
            #expect((VaultFailures.map(f) as? VaultFailure)?.kind == .releaseLogUpdateApp)
        }
        for f in [ReleaseLogFailure.tlogMissing, .serialBelowCutover, .entryKind, .inclusionProof, .checkpointKeyID, .signedEntryTimestamp] {
            #expect((VaultFailures.map(f) as? VaultFailure)?.kind == .releaseLogFailed)
        }
    }

    @Test func aManifestWithoutAValidEntryFailsTheEnrollmentWithNothingSent() async throws {
        let service = try FakeVaultService()
        service.releaseLog = try Self.pins()
        let phone = try TestVaultPhone(service: service)
        defer { phone.close() }
        let m = phone.manager
        _ = try await m.redeemSetupCode(.secret(service.secret))
        do {
            try await m.enroll(pin: "402817") { _ in }
            Issue.record("enrolled")
        } catch let f as VaultFailure {
            #expect(f.kind == .releaseLogFailed && f.code == VaultFailures.codeReleaseLog)
        }
        #expect(m.phase != .unlocked)
        // Refused before anything is kept: the phone's manifest serial is not raised.
        #expect((m.session?.device.altState.manifestSerial ?? 0) == 0)
    }

    /// A published manifest refused by the release log check refuses the canary installation as "could not be checked",
    /// before the canary's own checks: a canary never masks it.
    @Test func aPublishedManifestWithoutAValidEntryRefusesTheCanary() async throws {
        let service = try FakeVaultService()
        service.releaseLog = try Self.pins()
        let phone = try TestVaultPhone(service: service)
        defer { phone.close() }
        let canary = phone.manager.canary
        do {
            _ = try await canary.installCanaryManifest(try service.canaryDocument(serial: 8))
            Issue.record("installed")
        } catch let f as VaultFailure {
            #expect(f.kind == .manifest && f.code == CanaryManifestCodes.unchecked && f.cause is ReleaseLogFailure)
        }
        #expect(canary.canaryManifest == nil)
    }

    /// An installed canary without a valid entry is dropped when it is read at the start and when it is read again: the
    /// release log check runs at every selection, not only at the installation.
    @Test func anInstalledCanaryWithoutAValidEntryIsDroppedWhenRead() async throws {
        let service = try FakeVaultService()
        let phone = try TestVaultPhone(service: service)
        defer { phone.close() }
        let store = CanaryManifestStore(file: EncryptedFileStore(
            url: phone.directory.appendingPathComponent("canary-release-log"), purpose: VaultFiles.canary, keys: phone.fileKeys,
            protectedData: phone.protectedData
        ))
        let doc = try service.canaryDocument(serial: 8)
        let unpublished: @Sendable () async throws -> [UInt8] = { throw MemberApiError(status: 404, code: MemberApiError.manifestUnavailable) }
        try store.save(doc)
        // A phone that pins nothing keeps it.
        let plain = CanaryManifestManager(store: store, trust: try service.trust, seen: { 0 }, published: unpublished)
        plain.loadIfNeeded()
        #expect(plain.canaryManifest?.serial == 8 && store.served() == doc)
        // One that pins the values drops it at the start…
        service.releaseLog = try Self.pins()
        let pinned = CanaryManifestManager(store: store, trust: try service.trust, seen: { 0 }, published: unpublished)
        pinned.loadIfNeeded()
        #expect(pinned.canaryManifest == nil && store.served() == nil)
        // …and when it reads the file again.
        try store.save(doc)
        pinned.reload()
        #expect(pinned.canaryManifest == nil && store.served() == nil)
    }

    @Test func aCanaryWithoutAValidEntryIsNotInstalled() async throws {
        let service = try FakeVaultService()
        service.releaseLog = try Self.pins()
        service.publishedSerial = nil
        let phone = try TestVaultPhone(service: service)
        defer { phone.close() }
        let canary = phone.manager.canary
        let doc = try service.canaryDocument(serial: 8)
        do {
            _ = try await canary.installCanaryManifest(doc)
            Issue.record("installed")
        } catch let f as VaultFailure {
            #expect(f.kind == .releaseLogFailed && f.code == CanaryManifestCodes.releaseLog)
        }
        #expect(canary.canaryManifest == nil)
    }

    /// A phone that pins nothing (production today) installs and uses the same documents, `tlog` ignored.
    @Test func withoutPinsTheSameCanaryInstalls() async throws {
        #expect(AltTrust.production.releaseLog == nil)
        let service = try FakeVaultService()
        service.publishedSerial = nil
        let phone = try TestVaultPhone(service: service)
        defer { phone.close() }
        let v = try await phone.manager.canary.installCanaryManifest(try service.canaryDocument(serial: 8))
        #expect(v.serial == 8)
    }
}

// swiftlint:enable line_length
