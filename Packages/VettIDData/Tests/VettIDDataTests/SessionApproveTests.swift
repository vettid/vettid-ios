import Foundation
import Testing
import VettIDCrypto
@testable import VettIDData
import VettIDDataTesting
@testable import VettIDVault

// Fixtures stay on one line each.
// swiftlint:disable line_length

/// Approving an access-session request (VAULT-MESSAGING §6.8 `device.session.approve{request_id, seconds}`; ANDROID-PLAN 0.1.116
/// §4 "Approvals for devices and agents"): the `seconds` the request asks for, and the approval with the length chosen, judged
/// against the request the screen showed. Mirrors vettid-android `ApprovalParserTest` and `SocialManager`'s session tests.
@MainActor
@Suite struct SessionApproveTests {
    let ops = FakeApprovalOps()
    let connOps = FakeConnectionOps()
    let now = Date(timeIntervalSince1970: 1_791_115_200)
    let key = "device:device.session.pending:s1"

    func manager() -> ApprovalsManager {
        let ops = ops, connOps = connOps, now = now
        return ApprovalsManager(connections: ConnectionsManager(ops: { connOps }, now: { now }), ops: { ops }, now: { now })
    }

    func event(_ type: String, _ body: String) -> VaultMessage {
        VaultMessage(inner: Inner(id: Ulid.new(), type: type, ts: now, body: Array(body.utf8)))
    }

    var exp: String { Timestamps.formatMillis(now.addingTimeInterval(600)) }

    func session(_ extra: String = #","seconds":900"#) -> VaultMessage {
        event("device.session.pending", #"{"request_id":"s1","device_id":"d1","name":"Laptop","role":"desktop","exp":"\#(exp)"\#(extra)}"#)
    }

    func request(_ m: ApprovalsManager) throws -> DeviceRequest {
        guard case .device(let d)? = m.approvals.first(where: { $0.key == key }) else { throw VaultFailure(.notFound) }
        return d
    }

    func kind(_ op: () async throws -> some Any) async -> FailureKind? {
        do {
            _ = try await op()
            return nil
        } catch {
            return (error as? VaultFailure)?.kind
        }
    }

    // MARK: - The length asked for

    @Test func theSecondsAreTheLengthAskedFor() throws {
        func seconds(_ extra: String) throws -> Int? {
            let o = try StrictJson.parseObject(Array(#"{"request_id":"s1"\#(extra)}"#.utf8))
            guard case .device(let d)? = ApprovalParser.parse("device.session.pending", o, at: now) else { throw VaultFailure(.other) }
            return d.seconds
        }
        #expect(try seconds(#","seconds":900"#) == 900)
        #expect(try seconds(#","seconds":86400"#) == 86_400)
        #expect(try seconds("") == nil, "a request that did not say")
        #expect(try seconds(#","seconds":0"#) == nil && seconds(#","seconds":-5"#) == nil)
        #expect(try seconds(#","seconds":"900""#) == nil && seconds(#","seconds":1.5"#) == nil)
        let held = try StrictJson.parseObject(Array(#"{"approval_id":"h1","role":"agent","type":"item.get","seconds":900}"#.utf8))
        guard case .device(let h)? = ApprovalParser.parse("approval.pending", held, at: now) else { throw VaultFailure(.other) }
        #expect(h.seconds == nil, "only a session request asks for a length")
    }

    // MARK: - The approval

    @Test func theLengthChosenIsSentAndTheAnswersEndIsKept() async throws {
        let m = manager()
        m.onEvent(session())
        let shown = try request(m)
        #expect(shown.seconds == 900)
        ops.sessionExpiresAt = Timestamps.formatMillis(now.addingTimeInterval(14_400))
        var read: [String] = []
        m.onDecided = { kinds, ref in read.append("\(kinds.first ?? ""):\(ref)") }
        let decision = try await m.approveSessionRequest(shown, seconds: 14_400, generation: m.forgetCount, stillShown: { true })
        #expect(ops.calls == ["sessionApprove:s1:14400"])
        #expect(decision.expiresAt == now.addingTimeInterval(14_400) && decision.result == nil)
        #expect(m.approvals.isEmpty && read == ["device.session.pending:s1"], "decided: it leaves and its feed item is read")
    }

    @Test func anAnswerWithoutAnEndHasNoEnd() async throws {
        let m = manager()
        m.onEvent(session(""))
        let decision = try await m.approveSessionRequest(try request(m), seconds: 3_600, generation: m.forgetCount, stillShown: { true })
        #expect(decision.expiresAt == nil && ops.calls == ["sessionApprove:s1:3600"])
    }

    @Test func onlyWhatWasShownIsApprovedForALengthTheVaultTakes() async throws {
        let m = manager()
        m.onEvent(session())
        let shown = try request(m)
        let g = m.forgetCount
        // The length: 1 minute to 24 hours, as the pairing's first session.
        #expect(await kind { try await m.approveSessionRequest(shown, seconds: 59, generation: g, stillShown: { true }) } == .notSupported)
        #expect(await kind { try await m.approveSessionRequest(shown, seconds: 86_401, generation: g, stillShown: { true }) } == .notSupported)
        // Not shown as it is now, or dropped since it was shown.
        #expect(await kind { try await m.approveSessionRequest(shown, seconds: 900, generation: g, stillShown: { false }) } == .requestChanged)
        #expect(await kind { try await m.approveSessionRequest(shown, seconds: 900, generation: g + 1, stillShown: { true }) } == .requestChanged)
        var other = shown
        other.deviceName = "Another"
        #expect(await kind { try await m.approveSessionRequest(other, seconds: 900, generation: g, stillShown: { true }) } == .requestChanged)
        // Not a session request, or one that is not held.
        var held = shown
        held.type = "approval.pending"
        #expect(await kind { try await m.approveSessionRequest(held, seconds: 900, generation: g, stillShown: { true }) } == .notSupported)
        var gone = shown
        gone.id = "s9"
        #expect(await kind { try await m.approveSessionRequest(gone, seconds: 900, generation: g, stillShown: { true }) } == .notFound)
        #expect(ops.calls.isEmpty && m.approvals.map(\.key) == [key], "nothing was sent")
    }

    /// `decide` awaits the vault's session before it sends: what happens to the request meanwhile is judged at the send.
    @Test func aRequestThatGoesOrChangesWhileTheSessionIsOpenedIsNotSent() async throws {
        for change in ["goes", "changes"] {
            let gate = TestDeferred<Void>(), reached = GateMark()
            let (ops, connOps, now) = (ops, connOps, now)
            let m = ApprovalsManager(
                connections: ConnectionsManager(ops: { connOps }, now: { now }),
                ops: {
                    reached.reached = true
                    try await gate.value()
                    return ops
                }, now: { now }
            )
            m.onEvent(session())
            let shown = try request(m)
            let task = Task { try await m.approveSessionRequest(shown, seconds: 900, generation: m.forgetCount, stillShown: { true }) }
            #expect(await eventually { reached.reached }, Comment(rawValue: change))
            if change == "goes" {
                m.dropAsks(ofDevice: "d1")
            } else {
                m.onEvent(event("device.session.pending", #"{"request_id":"s1","device_id":"d1","name":"Other","role":"desktop","exp":"\#(exp)","seconds":900}"#))
            }
            gate.complete(())
            do {
                _ = try await task.value
                Issue.record("\(change): sent")
            } catch let f as VaultFailure {
                #expect(f.kind == (change == "goes" ? .notFound : .requestChanged), Comment(rawValue: change))
            }
            #expect(ops.calls.isEmpty, Comment(rawValue: change))
        }
    }

    @Test func aRequestTheVaultDoesNotKnowLeaves() async throws {
        let m = manager()
        m.onEvent(session())
        ops.errors["sessionApprove"] = FakeApprovalOps.error("not_found")
        let shown = try request(m)
        #expect(await kind { try await m.approveSessionRequest(shown, seconds: 900, generation: m.forgetCount, stillShown: { true }) } == .notFound)
        #expect(m.approvals.isEmpty)
    }
}

// swiftlint:enable line_length
