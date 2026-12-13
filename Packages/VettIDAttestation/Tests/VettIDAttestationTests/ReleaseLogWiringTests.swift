import CryptoKit
import Foundation
import Testing
@testable import VettIDAttestation
import VettIDCrypto

// Checks stay on one line each.
// swiftlint:disable line_length

/// Where the release log check runs and what it keeps (VAULT-MESSAGING §11.10.1 "When", "What is kept"; IOS-PLAN §4.22):
/// after the manifest's signature, format and serial rule, before the serial is stored, in the manifest manager and the
/// canary installation; the verified entry kept with the manifest and recorded as the attestation screen's line 2. A build
/// that does not pin the values (staging today, Debug always) ignores `tlog`, keeps no entry, and its line 2 reads
/// "Not checked", never "Passed". Under the synthetic log of ``TestReleaseLog``, pinned as a channel's values are.
@Suite struct ReleaseLogWiringTests {
    let log = TestReleaseLog()
    let t0: Date

    init() throws { t0 = try date("2026-12-07T12:00:00Z") }

    func pins(fromSerial: UInt64 = 1) throws -> ReleaseLogPins {
        ReleaseLogPins(root: try ReleaseLogRoot(json: log.rootJson()), host: log.host, fromSerial: fromSerial)
    }

    func verifier(_ pins: ReleaseLogPins?) throws -> ManifestVerifier {
        ManifestVerifier(pinned: [try log.signer.manifestKey], releaseLog: pins)
    }

    /// The enclave's record for [m]: an enclave of the release the synthetic manifest lists (PCR0 ab…).
    func record(_ m: ReleaseManifest) throws -> EnclaveRecord {
        var nsm = FakeNsm(pki: try TestPki.load())
        nsm.pcr0 = hexRep("ab")
        let etk = try KemPrivateKey.generate().publicKey
        let desc = Descriptor.marshal(instanceID: "i-test-1", etk: etk, release: hexRep("ab"), notAfter: t0.addingTimeInterval(24 * 3600))
        let att = try nsm.attest(at: t0, userData: AltChannel.etkUserData(desc))
        return EnclaveVerifier(nitro: NitroVerifier(roots: [nsm.pki.root])).verify(descriptor: desc, attestation: att, manifest: m, enroll: true, now: t0).record
    }

    func failure(_ body: () throws -> Void) -> ReleaseLogFailure? {
        do {
            try body()
            return nil
        } catch let f as ReleaseLogFailure {
            return f
        } catch {
            return nil
        }
    }

    // MARK: A build that pins the values

    @Test func aGoodEntryPassesAndIsKeptWithTheManifest() throws {
        let served = try log.serve(TestReleaseLog.Scenario())
        let store = InMemoryReleaseStateStore()
        let mgr = ReleaseManifestManager(verifier: try verifier(try pins()), store: store)
        let m = try mgr.accept(served, now: t0)
        let e = try #require(m.loggedEntry)
        #expect(e.host == "rekor.sigstage.dev" && e.logIndex == 123_456_789 && e.logID == log.logID)
        #expect(e.integratedTime == Date(timeIntervalSince1970: 1_796_000_000))
        #expect(store.highestSerial == 5 && store.servedManifest == served)
        // The cached manifest is checked again and carries the same entry.
        #expect(mgr.cached()?.loggedEntry == e)
        // The verification of an enclave against it records line 2 passed, with the entry of this manifest.
        let r = try record(m)
        #expect(r.result(.log) == .passed && r.allPassed && r.loggedEntry == e)
    }

    @Test func aFailureRefusesTheManifestBeforeItsSerialIsStored() throws {
        let store = InMemoryReleaseStateStore()
        let mgr = ReleaseManifestManager(verifier: try verifier(try pins(fromSerial: 1)), store: store)
        var s = TestReleaseLog.Scenario()
        s.tlog = .absent
        let missing = failure { _ = try mgr.accept(try log.serve(s), now: t0) }
        #expect(missing == .tlogMissing && missing?.message == .couldNotCheck && missing?.attestationLine == 2)
        #expect(store.highestSerial == 0 && store.servedManifest == nil && store.lastFetchAt == nil)
        // A serial below the cutover: "could not be checked", line 2.
        let below = ReleaseManifestManager(verifier: try verifier(try pins(fromSerial: 6)), store: store)
        let f = failure { _ = try below.accept(try log.serve(TestReleaseLog.Scenario()), now: t0) }
        #expect(f == .serialBelowCutover && f?.message == .couldNotCheck && f?.attestationLine == 2)
        #expect(store.highestSerial == 0)
        // A log the pinned root does not list: "Update the app".
        let other = TestReleaseLog()
        let unknownRoot = ReleaseLogPins(root: try ReleaseLogRoot(json: other.rootJson()), host: log.host, fromSerial: 1)
        let u = failure { _ = try ReleaseManifestManager(verifier: try verifier(unknownRoot), store: store).accept(try log.serve(TestReleaseLog.Scenario()), now: t0) }
        #expect(u == .logUnknown && u?.message == .updateApp)
        #expect(store.highestSerial == 0)
        // The signature, format and serial rule come first: an older manifest fails as such, not as the log, also when
        // its `tlog` is missing or broken.
        store.highestSerial = 9
        expectAttestation(.manifestSerial) { _ = try mgr.accept(try log.serve(TestReleaseLog.Scenario()), now: t0) }
        var broken = TestReleaseLog.Scenario()
        broken.tlog = .notBase64
        for bad in [s, broken] {
            expectAttestation(.manifestSerial) { _ = try mgr.accept(try log.serve(bad), now: t0) }
        }
        #expect(store.highestSerial == 9 && store.servedManifest == nil)
    }

    @Test func aRefusedEntryIsRecordedOnLineTwo() throws {
        let m = try verifier(try pins()).verify(try log.serve(TestReleaseLog.Scenario()))
        let r = EnclaveRecord.logFailed(.inclusionProof, manifest: m, at: t0)
        #expect(r.result(.manifest) == .passed && r.result(.log) == .failed && r.failed == .log)
        #expect(AttestationCheck.allCases.dropFirst(2).allSatisfy { r.result($0) == .notRun })
        #expect(r.manifestKeyID == m.keyID && r.manifestSerial == 5 && r.loggedEntry == nil)
        // A high-s `sig` fails line 1.
        let high = EnclaveRecord.logFailed(.manifestSigHighS, manifest: m, at: t0)
        #expect(high.failed == .manifest && high.result(.log) == .notRun && high.manifestKeyID == nil)
    }

    @Test func aCanaryWithoutAValidEntryIsNotInstalled() throws {
        let v = try verifier(try pins())
        let good = try CanaryManifests.check(verifier: v, served: try log.serve(TestReleaseLog.Scenario()), seen: 0, published: 4)
        #expect(good.loggedEntry?.logIndex == 123_456_789)
        var s = TestReleaseLog.Scenario()
        s.tlog = .notBase64
        #expect(failure { _ = try CanaryManifests.check(verifier: v, served: try log.serve(s), seen: 0, published: 4) } == .bundleMalformed)
        // The serial rules come first: an older or already published canary with a broken `tlog` fails as such.
        #expect(throws: CanaryManifestError.published) { _ = try CanaryManifests.check(verifier: v, served: try log.serve(s), seen: 0, published: 5) }
        #expect(throws: CanaryManifestError.older) { _ = try CanaryManifests.check(verifier: v, served: try log.serve(s), seen: 6, published: 4) }
        var absent = TestReleaseLog.Scenario()
        absent.tlog = .absent
        #expect(throws: CanaryManifestError.older) { _ = try CanaryManifests.check(verifier: v, served: try log.serve(absent), seen: 6, published: nil) }
    }

    // MARK: A build that does not pin them

    /// Production pins the release log check (``ReleaseLogPinned/production``: `rekor.sigstore.dev`, `C` = 1), so a
    /// production build never skips it: a manifest at serial 1 or above with no `tlog`, or a broken one, or one logged in
    /// a log the production root does not list, is refused, and the attestation screen's line 2 is never "Not checked".
    @Test func productionChecksTheLogAndRefusesWhatItCannotCheck() throws {
        let pinned = try #require(ReleaseLogPinned.production)
        #expect(pinned.host == "rekor.sigstore.dev" && pinned.fromSerial == 1)
        let v = try verifier(pinned)
        #expect(v.checksReleaseLog)
        var broken = TestReleaseLog.Scenario()
        broken.tlog = .notBase64
        var absent = TestReleaseLog.Scenario()
        absent.tlog = .absent
        // The synthetic log is not one of the production root's.
        let expected: [(TestReleaseLog.Scenario, ReleaseLogFailure)] = [(absent, .tlogMissing), (broken, .bundleMalformed), (TestReleaseLog.Scenario(), .logUnknown)]
        for (s, why) in expected {
            let served = try log.serve(s)
            let store = InMemoryReleaseStateStore()
            let mgr = ReleaseManifestManager(verifier: v, store: store)
            #expect(failure { _ = try mgr.accept(served, now: t0) } == why)
            #expect(store.highestSerial == 0 && store.servedManifest == nil)
            #expect(failure { _ = try CanaryManifests.check(verifier: v, served: served, seen: 0, published: nil) } == why)
            // The refusal is recorded on line 2 as failed, never as "Not checked" or passed.
            let m = try verifier(try pins()).verify(served)
            let r = EnclaveRecord.logFailed(why, manifest: m, at: t0)
            #expect(r.result(.log) == .failed && r.result(.log) != .notRun && r.result(.log) != .passed && r.loggedEntry == nil)
        }
    }

    /// Staging's cutover serial is not defined yet, so staging pins nothing either (VAULT-RELEASES §7.1 "Cutover, per
    /// channel", step 3).
    @Test func stagingPinsNothingUntilItsCutoverIsKnown() {
        #expect(ReleaseLogPinned.staging == nil)
    }

    /// A stored record of a build that does not check the log reads back with line 2 "Not checked"; a stored "Passed"
    /// without the entry does not read as passed.
    @Test func aRecordWithoutAnEntryNeverShowsLineTwoPassed() throws {
        let r = EnclaveRecord(at: t0, passed: AttestationCheck.allCases.count, failed: false)
        #expect(r.result(.log) == .notRun && r.completed && !r.allPassed)
        var logged = r
        logged.loggedEntry = LoggedEntry(host: log.host, logID: log.logID, logIndex: 7, integratedTime: t0)
        #expect(logged.result(.log) == .passed && logged.verified(.log) && logged.allPassed)
    }

    /// The results of a record stored before the release log check have no line 2: they read as a run with line 2 "Not
    /// checked" (ANDROID-PLAN 0.1.151 "The release log check", Tests); any other line missing is no run.
    @Test func resultsWithoutLineTwoReadAsARunWithLineTwoNotChecked() throws {
        let before = AttestationCheck.allCases.filter { $0 != .log }
        let all = Dictionary(uniqueKeysWithValues: before.map { ($0, CheckResult.passed) })
        let run = try #require(EnclaveRecord.run(all))
        #expect(run.passed == AttestationCheck.allCases.count && !run.failed)
        let r = EnclaveRecord(at: t0, passed: run.passed, failed: run.failed)
        #expect(r.result(.log) == .notRun && r.completed && !r.allPassed)
        var listFailed = Dictionary(uniqueKeysWithValues: before.map { ($0, CheckResult.notRun) })
        listFailed[.manifest] = .failed
        #expect(EnclaveRecord.run(listFailed).map { [$0.passed] + [$0.failed ? 1 : 0] } == [0, 1])
        var chainFailed = listFailed
        chainFailed[.manifest] = .passed
        chainFailed[.chain] = .failed
        #expect(EnclaveRecord.run(chainFailed).map { [$0.passed] + [$0.failed ? 1 : 0] } == [2, 1])
        var missing = all
        missing[.recent] = nil
        #expect(EnclaveRecord.run(missing) == nil)
    }
}

// swiftlint:enable line_length
