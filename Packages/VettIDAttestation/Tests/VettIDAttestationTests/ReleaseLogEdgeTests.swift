import Foundation
import Testing
@testable import VettIDAttestation
import VettIDCrypto

// Checks stay on one line each.
// swiftlint:disable line_length

/// Edges of the release log check (VAULT-MESSAGING §11.10.1; ANDROID-PLAN 0.1.151 "The release log check", Tests): the
/// cached manifest is checked again, the entry is checked only for the document the manifest was verified from, the
/// phone's clock changes no result, and an inclusion proof's index must lie inside its tree.
@Suite struct ReleaseLogEdgeTests {
    let log = TestReleaseLog()
    let t0: Date

    init() throws { t0 = try date("2026-12-07T12:00:00Z") }

    func verifier(fromSerial: UInt64 = 1, keys: [ManifestKey]? = nil) throws -> ManifestVerifier {
        let pins = ReleaseLogPins(root: try ReleaseLogRoot(json: log.rootJson()), host: log.host, fromSerial: fromSerial)
        return ManifestVerifier(pinned: try keys ?? [try log.signer.manifestKey], releaseLog: pins)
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

    /// A stored document that verifies but fails the release log check is not returned by ``ReleaseManifestManager/cached()``.
    @Test func cachedIsNilForAStoredDocumentThatFailsTheLogCheck() throws {
        let store = InMemoryReleaseStateStore()
        let mgr = ReleaseManifestManager(verifier: try verifier(), store: store)
        store.highestSerial = 5
        var absent = TestReleaseLog.Scenario()
        absent.tlog = .absent
        var broken = TestReleaseLog.Scenario()
        broken.tlog = .notBase64
        for s in [absent, broken] {
            let served = try log.serve(s)
            // It verifies as a manifest: only line 2 refuses it.
            #expect(try verifier().verify(served).serial == 5)
            store.servedManifest = served
            #expect(mgr.cached() == nil)
        }
        // Below the cutover: refused too.
        store.servedManifest = try log.serve(TestReleaseLog.Scenario())
        #expect(ReleaseManifestManager(verifier: try verifier(fromSerial: 6), store: store).cached() == nil)
        // The same document with its entry is returned, with the entry.
        #expect(mgr.cached()?.loggedEntry?.logIndex == 123_456_789)
    }

    /// ``ManifestVerifier/logged(_:served:)`` checks the entry of the document the manifest was verified from: a served
    /// document naming another key, even a pinned one, with the same manifest, is a mismatch, before its envelope is
    /// looked at; so is a manifest no pinned key verified.
    @Test func loggedRequiresTheManifestsOwnKey() throws {
        let other = ManifestSigner()
        let v = try verifier(keys: [try log.signer.manifestKey, try other.manifestKey])
        let served = try log.serve(TestReleaseLog.Scenario())
        let m = try v.verify(served)
        #expect(try v.logged(m, served: served).loggedEntry != nil)
        let ownID = try log.signer.manifestKey.keyID
        let otherID = try other.manifestKey.keyID
        let renamed = Array(try #require(String(bytes: served, encoding: .utf8)).replacingOccurrences(of: "\"key_id\":\"\(ownID)\"", with: "\"key_id\":\"\(otherID)\"").utf8)
        #expect(renamed != served)
        #expect(failure { _ = try v.logged(m, served: renamed) } == .manifestMismatch)
        // A manifest that no pinned key verified (no key id) is never logged.
        let unverified = try ReleaseManifest.parse(try ServedManifest.parse(served).manifestBytes)
        #expect(unverified.keyID == nil)
        #expect(failure { _ = try v.logged(unverified, served: served) } == .manifestMismatch)
    }

    /// The phone's clock set a year ahead or behind changes no result: the check reads no clock (a log key's validity is
    /// judged at the entry's integrated time), so the same document passes with the same entry, and a failing one fails
    /// for the same reason, whatever the date the manager is given.
    @Test func thePhoneClockAYearAheadOrBehindChangesNothing() throws {
        let year: TimeInterval = 365 * 24 * 3600
        let good = try log.serve(TestReleaseLog.Scenario())
        var absentScenario = TestReleaseLog.Scenario()
        absentScenario.tlog = .absent
        let absent = try log.serve(absentScenario)
        // A log key valid only for a window around the integrated time (1_796_000_000, 2026-11-29).
        let windowed = ReleaseLogPins(root: try ReleaseLogRoot(json: log.rootJson(start: "2026-11-01T00:00:00Z", end: "2026-12-31T00:00:00Z")), host: log.host, fromSerial: 1)
        var entries: [LoggedEntry?] = []
        for now in [t0, t0.addingTimeInterval(year), t0.addingTimeInterval(-year), Date(), Date().addingTimeInterval(year), Date().addingTimeInterval(-year)] {
            entries.append(try ReleaseManifestManager(verifier: try verifier(), store: InMemoryReleaseStateStore()).accept(good, now: now).loggedEntry)
            let w = ManifestVerifier(pinned: [try log.signer.manifestKey], releaseLog: windowed)
            entries.append(try ReleaseManifestManager(verifier: w, store: InMemoryReleaseStateStore()).accept(good, now: now).loggedEntry)
            #expect(failure { _ = try ReleaseManifestManager(verifier: try verifier(), store: InMemoryReleaseStateStore()).accept(absent, now: now) } == .tlogMissing)
        }
        #expect(entries.allSatisfy { $0 != nil && $0 == entries[0] })
    }

    /// An inclusion proof whose index is at or past its tree size proves nothing, whatever its path.
    @Test func anIndexAtOrPastTheTreeSizeIsRefused() {
        let leaves = (0..<4).map { Merkle.leafHash([UInt8($0)]) }
        let path = [leaves[1], Merkle.nodeHash(leaves[2], leaves[3])]
        #expect(Merkle.root(leaf: leaves[0], index: 0, size: 4, path: path) == TestReleaseLog.mth(leaves))
        for index: UInt64 in [4, 5, 8, UInt64.max] {
            #expect(Merkle.root(leaf: leaves[0], index: index, size: 4, path: path) == nil, "index \(index) of 4")
            #expect(Merkle.root(leaf: leaves[0], index: index, size: 4, path: []) == nil, "index \(index) of 4, no path")
        }
        #expect(Merkle.root(leaf: leaves[0], index: 0, size: 0, path: []) == nil, "an empty tree")
    }
}

// swiftlint:enable line_length
