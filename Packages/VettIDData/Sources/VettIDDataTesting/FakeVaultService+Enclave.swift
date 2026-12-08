import Foundation
import VettIDAltChan
import VettIDAttestation
import VettIDCrypto

extension FakeVaultService {
    /// What the phone pins: the TEST manifest key, the time scales and the release log values (VAULT-MESSAGING §11.10.1;
    /// ``releaseLog``, nil: the phone does not check the log).
    public var trust: AltTrust {
        get throws { AltTrust(nitroRoots: [], manifestKeys: [try manifestKey], timeScales: timeScales, releaseLog: releaseLog) }
    }

    /// ``enclaveCheck``: the descriptor as served and the manifest's entry for its release, recorded as every check passed;
    /// a descriptor that does not parse fails "Covers the key", a release in no entry the match.
    static func fakeVerification(_ descriptor: [UInt8], _ manifest: ReleaseManifest, _ now: Date) -> EnclaveVerification {
        guard let d = try? Descriptor.parse(descriptor) else {
            return EnclaveVerification(failure: .format("descriptor"), record: EnclaveRecord(at: now, passed: 4, failed: true))
        }
        guard let r = manifest.byPcr0(d.release) else {
            return EnclaveVerification(
                failure: .release("not listed", unknown: true), record: EnclaveRecord(at: now, passed: 9, failed: true)
            )
        }
        var rec = EnclaveRecord(at: now, passed: AttestationCheck.allCases.count, failed: false)
        rec.manifestKeyID = manifest.keyID
        rec.manifestSerial = manifest.serial
        rec.loggedEntry = manifest.loggedEntry
        rec.pcr0 = r.pcr0
        rec.pcr1 = r.pcr1
        rec.pcr2 = r.pcr2
        rec.notAfter = d.notAfter
        rec.releaseNumber = r.number
        rec.releaseStatus = r.status
        rec.releaseEndsAt = r.endsAt
        return EnclaveVerification(VerifiedEnclave(descriptor: d, measurements: r.measurements, release: r), record: rec)
    }
}
