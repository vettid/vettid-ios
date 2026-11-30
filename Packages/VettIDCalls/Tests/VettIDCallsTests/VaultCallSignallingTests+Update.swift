import Foundation
import Testing
import VettIDCrypto
@testable import VettIDCalls
@testable import VettIDVault

/// (C4) `call.update` through the signalling (VAULT-MESSAGING 0.98.0 §10.10 "Changing a call"): an update of the peer reaches
/// the call only for a call this device is in, verified against that call's connection; this device's own goes out signed
/// with the connection's key as shown.
extension VaultCallSignallingTests {
    func update(_ id: String = callId) -> CallEvent { .update(message("call.update", #"{"call_id":"\#(id)"}"#)) }

    func verifiedUpdate(_ id: String = callId, role: CallUpdateRole = .offer) -> CallUpdate {
        CallUpdate(
            callId: id, seq: 1, role: role, media: "video", sdp: "v=0", deviceIk: Self.key8,
            exp: role == .offer ? at(30_000) : nil, now: role == .offer ? at(0) : nil
        )
    }

    /// A C2 signalling with a call this device placed to "conn-1" and had answered.
    func activeAsCaller() async throws -> VaultCallSignalling {
        let s = await c2Signalling()
        gateway.startResult = { try self.outgoingCall($0, pinned: $1) }
        _ = try await s.start(connectionId: "conn-1", sdp: "v=0", suites: [s1])
        gateway.acceptResult = { AcceptedCall(callId: $0.callId, sdp: "v=0 answer", keys: self.keys()) }
        gateway.send(answerEvent())
        await settle()
        out.removeAll()
        gateway.asked.removeAll()
        return s
    }

    @Test func anUpdateOfTheCallsPeerIsVerifiedAgainstTheConnectionOfTheCall() async throws {
        let s = try await activeAsCaller()
        gateway.verifyUpdateResult = { _, _ in self.verifiedUpdate() }
        gateway.send(update())
        await settle()
        #expect(gateway.asked == ["verifyUpdate(\(identities["conn-1"] ?? "?"), caller)"])
        guard case .update(let u)? = out.first, out.count == 1 else { throw Unexpected() }
        #expect(u == verifiedUpdate())
        _ = s
    }

    @Test func anUpdateIsCheckedAsTheCalleeForACallThisDeviceAnswered() async throws {
        let s = await c2Signalling()
        gateway.incomingResult = { _ in try self.incomingCall() }
        gateway.send(offerEvent())
        await settle()
        gateway.answerKeys = keys()
        _ = try await s.answer(callId: callId, sdp: "v=0", suites: [s1])
        out.removeAll()
        gateway.asked.removeAll()
        gateway.verifyUpdateResult = { _, _ in self.verifiedUpdate() }
        gateway.send(update())
        await settle()
        #expect(gateway.asked.count == 1 && gateway.asked[0].hasSuffix(", callee)"))
        #expect(out.count == 1)
    }

    @Test func anUpdateThatDoesNotVerifyOrIsForNoCallHereIsNotDelivered() async throws {
        let s = try await activeAsCaller()
        // It does not verify: counted, nothing delivered, and the next event is still handled.
        gateway.verifyUpdateResult = { _, _ in throw CallMessageError("call update") }
        gateway.send(update())
        await settle()
        #expect(out.isEmpty && s.refused == 1 && s.errors == 0)
        // A call this device is not in: not even asked.
        gateway.asked.removeAll()
        gateway.verifyUpdateResult = { _, _ in self.verifiedUpdate("other") }
        gateway.send(update("other"))
        await settle()
        #expect(out.isEmpty && gateway.asked.isEmpty)
        gateway.verifyUpdateResult = { _, _ in self.verifiedUpdate() }
        gateway.send(update())
        await settle()
        #expect(out.count == 1)
        // The call ended: its updates are nobody's.
        gateway.send(.ended(CallEnded(callId: callId, reason: "hangup", supersededBy: nil)))
        await settle()
        out.removeAll()
        gateway.asked.removeAll()
        gateway.send(update())
        await settle()
        #expect(out.isEmpty && gateway.asked.isEmpty)
    }

    @Test func aDevicesUpdateGoesOutWithTheConnectionsKeyAsShown() async throws {
        let s = try await activeAsCaller()
        gateway.updateResult = .success(CallUpdateReply(exp: at(30_000), now: at(0)))
        let reply = try await s.update(callId: callId, seq: 2, role: .offer, media: "video", sdp: "v=0", innerID: "id-1")
        #expect(reply == CallUpdateReply(exp: at(30_000), now: at(0)))
        #expect(gateway.asked == ["update(\(callId), 2, offer, video, ik 32, caller, id-1)"])
        // Not a call this device is in, or a vault's refusal: told as it is.
        await #expect(throws: CallSecurityError.self) {
            _ = try await s.update(callId: "other", seq: 1, role: .offer, media: "video", sdp: "v=0", innerID: nil)
        }
        gateway.updateResult = .failure(CallUpdateRefused.badRequest(highest: 4))
        await #expect(throws: CallUpdateRefused.badRequest(highest: 4)) {
            _ = try await s.update(callId: callId, seq: 1, role: .offer, media: "video", sdp: "v=0", innerID: nil)
        }
    }

    @Test func noUpdateGoesOutWithAKeyThatIsNotTheOneShown() async throws {
        identities["conn-1"] = try IkFingerprint.format(Self.key7)
        var key: [UInt8]? = Self.key7
        let s = await c2Signalling(key: { key })
        gateway.startResult = { try self.outgoingCall($0, pinned: $1) }
        _ = try await s.start(connectionId: "conn-1", sdp: "v=0", suites: [s1])
        gateway.acceptResult = { AcceptedCall(callId: $0.callId, sdp: "v=0 answer", keys: self.keys()) }
        gateway.send(answerEvent())
        await settle()
        gateway.asked.removeAll()
        for k in [Self.key8, nil] {
            key = k
            await #expect(throws: CallSecurityError.self) {
                _ = try await s.update(callId: callId, seq: 1, role: .offer, media: "video", sdp: "v=0", innerID: nil)
            }
        }
        #expect(gateway.asked.isEmpty)
    }
}
