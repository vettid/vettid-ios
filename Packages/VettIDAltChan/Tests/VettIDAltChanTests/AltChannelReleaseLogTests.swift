import Foundation
import Testing
@testable import VettIDAltChan
import VettIDAttestation
import VettIDCrypto
import VettIDRelay
import VettIDTesting

// Calls stay on one line each.
// swiftlint:disable line_length

/// The release log check in the alternate channel's flows (VAULT-MESSAGING §11.10.1): every manifest a build that pins the
/// values would use, served or canary, is checked after its signature, format and serial rule and before anything is
/// sealed or sent; a failure is handled as a failed signature (fetched once more, then refused, line 2 failed). A build
/// that does not pin them (production today) ignores `tlog` and keeps no entry.
@Suite struct AltChannelReleaseLogTests {
    let vaultID = "0123456789abcdef0123456789abcdef"

    func setUp(releaseLog: ReleaseLogPins?, serving log: TestReleaseLogServing?, canary: CanaryManifestSource? = nil, records: EnclaveRecords? = nil) throws -> (FakeAltAPI, TestParty, AltChannelFlow) { // swiftlint:disable:this large_tuple
        let api = FakeAltAPI([try FakeEnclave("inst-a")])
        api.releaseLog = log
        let party = try TestParty()
        api.party = party
        api.start()
        let client = Self.client(api)
        let trust = AltTrust(nitroRoots: [], manifestKeys: [try api.manifestKey], releaseLog: releaseLog)
        let flow = AltChannelFlow(api: client, trust: trust, canary: canary, verifyEnclave: { _, _, m, _, _ in
            let e = api.lock.withLock { api.enclaves.first }
            var v = FakeEnclave.verification { try #require(e).verified(m) }
            var r = v.record
            r.loggedEntry = m.loggedEntry
            v = (try? v.enclave()).map { EnclaveVerification($0, record: r) } ?? v
            return v
        }, records: records)
        return (api, party, flow)
    }

    static func client(_ api: FakeAltAPI) -> MemberApiClient {
        MemberApiClient(apiBase: api.server.baseURL, manifestURL: api.server.baseURL + MemberApiClient.manifestPath, transport: HTTPTransport(session: api.server.session, sleep: { _ in }), auth: .bearer("guid-1"), sleep: { _ in })
    }

    func manifestFetches(_ api: FakeAltAPI) -> Int { api.lock.withLock { api.requests.filter { $0.path == MemberApiClient.manifestPath }.count } }

    @Test func aLoggedManifestIsUsedWithItsEntry() async throws {
        let log = TestReleaseLogServing()
        let sink = RecordSink()
        let (_, p, f) = try setUp(releaseLog: try log.pins(), serving: log, records: sink)
        let m = try await f.manifest(seen: 0)
        #expect(m.loggedEntry?.host == "rekor.sigstage.dev" && m.loggedEntry?.logIndex == 987_654_321 && m.loggedEntry?.logID == log.logID)
        _ = try await f.enroll(party: p, vaultID: vaultID, userGuid: "guid-1", pin: "246802", attester: SoftAttester())
        #expect(sink.last?.result(.log) == .passed && sink.last?.loggedEntry?.logIndex == 987_654_321)
    }

    @Test func aManifestWithoutAValidEntryIsFetchedOnceMoreThenRefusedAndNothingIsSent() async throws {
        let log = TestReleaseLogServing()
        let sink = RecordSink()
        let (api, p, f) = try setUp(releaseLog: try log.pins(), serving: log, records: sink)
        api.tlogServed = false
        await #expect(throws: ReleaseLogFailure.tlogMissing) {
            _ = try await f.enroll(party: p, vaultID: vaultID, userGuid: "guid-1", pin: "246802", attester: SoftAttester())
        }
        #expect(manifestFetches(api) == 2)
        #expect(api.lock.withLock { api.requests.allSatisfy { $0.path == MemberApiClient.manifestPath } })
        let r = try #require(sink.last)
        #expect(r.result(.manifest) == .passed && r.result(.log) == .failed && r.failed == .log && r.manifestSerial == 7)
        // A serial below the cutover is refused the same way.
        let (api2, p2, f2) = try setUp(releaseLog: try log.pins(fromSerial: 8), serving: log)
        p2.vaultID = vaultID
        await #expect(throws: ReleaseLogFailure.serialBelowCutover) {
            _ = try await f2.unlock(party: p2, userGuid: "guid-1", pin: "246802", attester: SoftAttester())
        }
        #expect(api2.lock.withLock { api2.requests.allSatisfy { $0.path == MemberApiClient.manifestPath } })
    }

    /// Refetched once: a valid entry on the second fetch is used.
    @Test func theRefetchCanSucceed() async throws {
        let log = TestReleaseLogServing()
        let (api, _, f) = try setUp(releaseLog: try log.pins(), serving: log)
        api.tlogMissingFetches = 1
        let m = try await f.manifest(seen: 0)
        #expect(m.loggedEntry != nil && manifestFetches(api) == 2)
    }

    /// A canary manifest without a valid entry is retired and not used: the published one is, or nothing when none is
    /// published.
    @Test func aCanaryWithoutAValidEntryIsRetired() async throws {
        let log = TestReleaseLogServing()
        let (api, _, _) = try setUp(releaseLog: try log.pins(), serving: log)
        api.manifestSerial = 8
        let unlogged = try api.served(tlog: false)
        let logged = try api.served(tlog: true)
        api.manifestSerial = 7
        // Published 7 with its entry, canary 8 without: the canary is retired, 7 used.
        let canary = TestCanary(unlogged)
        let withCanary = AltChannelFlow(api: Self.client(api), trust: AltTrust(nitroRoots: [], manifestKeys: [try api.manifestKey], releaseLog: try log.pins()), canary: canary)
        let m = try await withCanary.manifest(seen: 0)
        #expect(m.serial == 7 && m.loggedEntry != nil && canary.retired == 1)
        // Nothing published (404): a canary without an entry is retired and nothing is used.
        api.manifestStatus = 404
        let again = TestCanary(unlogged)
        let flow404 = AltChannelFlow(api: Self.client(api), trust: AltTrust(nitroRoots: [], manifestKeys: [try api.manifestKey], releaseLog: try log.pins()), canary: again)
        await #expect(throws: MemberApiError.self) { _ = try await flow404.manifest(seen: 0) }
        #expect(again.retired == 1)
        // With its entry, the canary is used while nothing is published.
        let good = TestCanary(logged)
        let flowGood = AltChannelFlow(api: Self.client(api), trust: AltTrust(nitroRoots: [], manifestKeys: [try api.manifestKey], releaseLog: try log.pins()), canary: good)
        let c = try await flowGood.manifest(seen: 0)
        #expect(c.serial == 8 && c.loggedEntry != nil && good.retired == 0)
    }

    func canaryFlow(_ api: FakeAltAPI, _ log: TestReleaseLogServing, _ canary: TestCanary, records: EnclaveRecords? = nil) throws -> AltChannelFlow {
        AltChannelFlow(api: Self.client(api), trust: AltTrust(nitroRoots: [], manifestKeys: [try api.manifestKey], releaseLog: try log.pins()), canary: canary, records: records)
    }

    /// A canary with a valid entry (8) never masks a published manifest (7) whose release log check fails: the published
    /// one is checked whatever canary is chosen, the request is refused with line 2 failed, and the canary stays.
    @Test func aLoggedCanaryNeverMasksAPublishedManifestThatFailsTheLog() async throws {
        let log = TestReleaseLogServing()
        let sink = RecordSink()
        let (api, _, _) = try setUp(releaseLog: try log.pins(), serving: log)
        api.manifestSerial = 8
        let canary = TestCanary(try api.served(tlog: true))
        api.manifestSerial = 7
        api.tlogServed = false
        let flow = try canaryFlow(api, log, canary, records: sink)
        await #expect(throws: ReleaseLogFailure.tlogMissing) { _ = try await flow.manifest(seen: 0, record: true) }
        #expect(manifestFetches(api) == 2 && canary.retired == 0)
        let r = try #require(sink.last)
        #expect(r.failed == .log && r.result(.manifest) == .passed && r.manifestSerial == 7)
        // The published manifest logged: the canary, newer, is used with its own entry.
        api.tlogServed = true
        let m = try await flow.manifest(seen: 0)
        #expect(m.serial == 8 && m.loggedEntry != nil && canary.retired == 0)
    }

    /// The canary is retired only once the published manifest that reached its serial passed the release log check.
    @Test func theCanaryIsRetiredOnlyByAPublishedManifestThatPassedTheLog() async throws {
        let log = TestReleaseLogServing()
        let (api, _, _) = try setUp(releaseLog: try log.pins(), serving: log)
        api.manifestSerial = 8
        let canary = TestCanary(try api.served(tlog: true))
        api.tlogServed = false
        let flow = try canaryFlow(api, log, canary)
        // Published 8 without a valid entry: refused, and the canary stays installed.
        await #expect(throws: ReleaseLogFailure.tlogMissing) { _ = try await flow.manifest(seen: 0) }
        #expect(canary.retired == 0 && canary.served() != nil)
        // Published 8 with its entry: used, and the canary retired.
        api.tlogServed = true
        let m = try await flow.manifest(seen: 0)
        #expect(m.serial == 8 && m.loggedEntry != nil && canary.retired == 1)
    }

    /// Production pins no release log values (``ReleaseLogPinned/production``): its manifests are used as before, `tlog`
    /// absent or broken alike, with no entry, and the record's line 2 is "Not checked", never "Passed".
    @Test func productionIgnoresTlogAndNeverRecordsTheLogAsPassed() async throws {
        #expect(AltTrust.production.releaseLog == nil)
        let log = TestReleaseLogServing()
        let sink = RecordSink()
        let (api, p, f) = try setUp(releaseLog: AltTrust.production.releaseLog, serving: log, records: sink)
        for served in [true, false] {
            api.tlogServed = served
            let m = try await f.manifest(seen: 0)
            #expect(m.loggedEntry == nil)
        }
        _ = try await f.enroll(party: p, vaultID: vaultID, userGuid: "guid-1", pin: "246802", attester: SoftAttester())
        let r = try #require(sink.last)
        #expect(r.result(.log) == .notRun && r.result(.match) == .passed && r.loggedEntry == nil)
    }
}

/// An installed canary document, counting its retirements.
final class TestCanary: CanaryManifestSource, @unchecked Sendable {
    let lock = NSLock()
    private var doc: [UInt8]?
    private var retiredCount = 0
    init(_ d: [UInt8]) { doc = d }
    var retired: Int { lock.withLock { retiredCount } }
    func served() -> [UInt8]? { lock.withLock { doc } }
    func retire(_ served: [UInt8]) {
        lock.withLock {
            retiredCount += 1
            doc = nil
        }
    }
}

// swiftlint:enable line_length
