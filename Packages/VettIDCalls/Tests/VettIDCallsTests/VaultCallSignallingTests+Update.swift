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

    func formTwoParties() throws -> CallWire.Parties { try CallWire.Parties(caller: Self.key7, callee: Self.key8) }

    /// A C2 signalling with a call this device placed to "conn-1" and had answered (form 2 unless [formTwo] is false), by the
    /// peer device ``key8``.
    func activeAsCaller(formTwo: Bool = true) async throws -> VaultCallSignalling {
        let s = await c2Signalling()
        let parties = formTwo ? try formTwoParties() : nil
        gateway.startResult = { try self.outgoingCall($0, pinned: $1, parties: parties) }
        _ = try await s.start(connectionId: "conn-1", sdp: "v=0", suites: [s1], media: .audio)
        gateway.acceptResult = {
            AcceptedCall(callId: $0.callId, sdp: "v=0 answer", keys: self.keys(), peerDeviceIk: Self.key8, formTwo: formTwo)
        }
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
        gateway.incomingResult = { _ in try self.incomingCall(parties: try self.formTwoParties(), peerDeviceIk: Self.key8) }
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
        // Not a call this device is in, or a vault's refusal: told as it is (the first is an ordinary error, no security failure).
        await #expect(throws: CallMessageError.self) {
            _ = try await s.update(callId: "other", seq: 1, role: .offer, media: "video", sdp: "v=0", innerID: nil)
        }
        gateway.updateResult = .failure(CallUpdateRefused.badRequest(highest: 4))
        await #expect(throws: CallUpdateRefused.badRequest(highest: 4)) {
            _ = try await s.update(callId: callId, seq: 1, role: .offer, media: "video", sdp: "v=0", innerID: nil)
        }
    }

    /// (VAULT-MESSAGING 0.100.26) A call or a connection this device does not know is no reason to say the call could not be
    /// encrypted: an ordinary error, read as a request with no reply. Only a key that is not the one shown is a security failure.
    @Test func anUpdateForACallOrConnectionNotKnownIsNoSecurityFailure() async throws {
        let s = try await activeAsCaller()
        identities["conn-1"] = nil
        do {
            _ = try await s.update(callId: callId, seq: 1, role: .offer, media: "video", sdp: "v=0", innerID: nil)
            Issue.record("an update for a connection not known went out")
        } catch let error {
            #expect(error is CallMessageError && !(error is CallSecurityError), "\(error)")
        }
        #expect(gateway.asked.isEmpty)
    }

    @Test func noUpdateGoesOutWithAKeyThatIsNotTheOneShown() async throws {
        identities["conn-1"] = try IkFingerprint.format(Self.key7)
        var key: [UInt8]? = Self.key7
        let s = await c2Signalling(key: { key })
        let parties = try formTwoParties()
        gateway.startResult = { try self.outgoingCall($0, pinned: $1, parties: parties) }
        _ = try await s.start(connectionId: "conn-1", sdp: "v=0", suites: [s1], media: .audio)
        gateway.acceptResult = { AcceptedCall(callId: $0.callId, sdp: "v=0 answer", keys: self.keys(), peerDeviceIk: Self.key8,
            formTwo: true) }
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

    @Test func anUpdateFromAnotherDeviceThanTheOneThatSignedTheCallIsNotDelivered() async throws {
        let caller = try await activeAsCaller()
        // It verifies, but its `device_ik` is not the one that signed the answer.
        gateway.verifyUpdateResult = { _, _ in
            CallUpdate(callId: callId, seq: 1, role: .offer, media: "video", sdp: "v=0", deviceIk: Self.key7, exp: at(30_000), now: at(0))
        }
        gateway.send(update())
        await settle()
        #expect(out.isEmpty && caller.refused == 1 && caller.errors == 0)
        gateway.verifyUpdateResult = { _, _ in self.verifiedUpdate() }
        gateway.send(update())
        await settle()
        #expect(out.count == 1, "the call's own device still gets through")
    }

    @Test func theCalleeChecksTheDeviceThatSignedTheOfferToo() async throws {
        let s = await c2Signalling()
        gateway.incomingResult = { _ in try self.incomingCall(parties: try self.formTwoParties(), peerDeviceIk: Self.key8) }
        gateway.send(offerEvent())
        await settle()
        gateway.answerKeys = keys()
        _ = try await s.answer(callId: callId, sdp: "v=0", suites: [s1])
        out.removeAll()
        gateway.verifyUpdateResult = { _, _ in
            CallUpdate(callId: callId, seq: 1, role: .offer, media: "video", sdp: "v=0", deviceIk: Self.key7, exp: at(30_000), now: at(0))
        }
        gateway.send(update())
        await settle()
        #expect(out.isEmpty && s.refused == 1)
    }

    @Test func anOfferMadeWithoutAVerifiedDeviceKeyGivesNoCallAnUpdateCanMatch() async throws {
        let s = await c2Signalling()
        gateway.incomingResult = { _ in try self.incomingCall(parties: try self.formTwoParties()) }
        gateway.send(offerEvent())
        await settle()
        gateway.answerKeys = keys()
        _ = try await s.answer(callId: callId, sdp: "v=0", suites: [s1])
        out.removeAll()
        gateway.verifyUpdateResult = { _, _ in self.verifiedUpdate() }
        gateway.send(update())
        await settle()
        #expect(out.isEmpty && s.refused == 1)
    }

    @Test func aCallThatEndsWhileItsAnswerIsBeingHandledIsNotRememberedAsActive() async throws {
        // The callee: this device ends the call while its `call.answer` is on its way.
        let s = await c2Signalling()
        gateway.incomingResult = { _ in try self.incomingCall(parties: try self.formTwoParties(), peerDeviceIk: Self.key8) }
        gateway.send(offerEvent())
        await settle()
        gateway.answerKeys = keys()
        let gate = Gate()
        gateway.answerGate = gate
        let answering = Task { try await s.answer(callId: callId, sdp: "v=0", suites: [self.s1]) }
        await settle()
        try await s.end(callId: callId, reason: CallReason.hangup)
        gate.open()
        _ = try await answering.value
        out.removeAll()
        gateway.asked.removeAll()
        gateway.verifyUpdateResult = { _, _ in self.verifiedUpdate() }
        gateway.send(update())
        await settle()
        #expect(out.isEmpty && gateway.asked.isEmpty, "an update for an ended call is nobody's")
    }

    @Test func aCallerWhoseCallEndsWhileItsAnswerIsBeingCheckedIsNotRememberedEither() async throws {
        let s = await c2Signalling()
        let parties = try formTwoParties()
        gateway.startResult = { try self.outgoingCall($0, pinned: $1, parties: parties) }
        _ = try await s.start(connectionId: "conn-1", sdp: "v=0", suites: [s1], media: .audio)
        let gate = Gate()
        gateway.acceptGate = gate
        gateway.acceptResult = { AcceptedCall(callId: $0.callId, sdp: "v=0 answer", keys: self.keys(), peerDeviceIk: Self.key8) }
        gateway.send(answerEvent())
        await settle()
        try await s.end(callId: callId, reason: CallReason.hangup)
        gate.open()
        await settle()
        gateway.asked.removeAll()
        gateway.verifyUpdateResult = { _, _ in self.verifiedUpdate() }
        gateway.send(update())
        await settle()
        #expect(gateway.asked.isEmpty)
        #expect(!out.contains { if case .update = $0 { true } else { false } })
    }

    @Test func noUpdateIsSentForAFormOneCall() async throws {
        let s = try await activeAsCaller(formTwo: false)
        await #expect(throws: CallUpdateRefused.formOneCall) {
            _ = try await s.update(callId: callId, seq: 1, role: .offer, media: "video", sdp: "v=0", innerID: nil)
        }
        #expect(gateway.asked.isEmpty, "nothing was sent")
    }

    @Test func aFormOneAnswerToAFormTwoOfferIsAFormOneCall() async throws {
        let s = await c2Signalling()
        let parties = try formTwoParties()
        gateway.startResult = { try self.outgoingCall($0, pinned: $1, parties: parties) }
        _ = try await s.start(connectionId: "conn-1", sdp: "v=0", suites: [s1], media: .audio)
        // Taken under form 1's rules: the accepted call says so, whatever the offer was.
        gateway.acceptResult = { AcceptedCall(callId: $0.callId, sdp: "v=0 answer", keys: self.keys(), peerDeviceIk: Self.key8) }
        gateway.send(answerEvent())
        await settle()
        gateway.asked.removeAll()
        await #expect(throws: CallUpdateRefused.formOneCall) {
            _ = try await s.update(callId: callId, seq: 1, role: .offer, media: "video", sdp: "v=0", innerID: nil)
        }
        #expect(gateway.asked.isEmpty)
    }

    @Test func anUpdateForAFormOneCallIsDroppedOnReceiptAndNotVerified() async throws {
        let s = try await activeAsCaller(formTwo: false)
        gateway.verifyUpdateResult = { _, _ in self.verifiedUpdate() }
        gateway.send(update())
        await settle()
        #expect(out.isEmpty && gateway.asked.isEmpty && s.refused == 0, "dropped before anything was asked")
    }

    @Test func aCallThatEndsWhileTheConnectionsIdentityIsReadGetsNoUpdate() async throws {
        let s = try await activeAsCaller()
        gateway.verifyUpdateResult = { _, _ in self.verifiedUpdate() }
        // The identity is not at hand: reading it goes through a refresh, during which the call ends.
        let known = identities["conn-1"]
        identities["conn-1"] = nil
        onRefresh = { [unowned self] in
            identities["conn-1"] = known
            Task { try? await s.end(callId: callId, reason: CallReason.hangup) }
        }
        gateway.send(update())
        await settle()
        await clock.runCurrent()
        #expect(out.isEmpty && !gateway.asked.contains { $0.hasPrefix("verifyUpdate") }, "\(gateway.asked)")
    }

    @Test func anUpdateAndItsSignalEventAreRedacted() {
        let u = verifiedUpdate()
        for text in [
            "\(u)", String(reflecting: u), "\(SignalEvent.update(u))", String(reflecting: SignalEvent.update(u)),
        ] {
            #expect(!text.contains("v=0") && !text.contains("device") && !text.contains("sig"), "\(text)")
        }
        var dumped = ""
        dump(SignalEvent.update(u), to: &dumped)
        #expect(!dumped.contains("v=0") && !dumped.contains("deviceIk"))
    }

    @Test func theCallsFormIsTheAnswersAsTheSignallingHasIt() async throws {
        let two = try await activeAsCaller()
        #expect(two.callIsFormTwo(callId: callId))
        #expect(!two.callIsFormTwo(callId: "other"))
        gateway.send(.ended(CallEnded(callId: callId, reason: "hangup", supersededBy: nil)))
        await settle()
        #expect(!two.callIsFormTwo(callId: callId))
    }

    @Test func aFormTwoOfferAnsweredInFormOneIsNotFormTwoForTheSignalling() async throws {
        let s = await c2Signalling()
        let parties = try formTwoParties()
        gateway.startResult = { try self.outgoingCall($0, pinned: $1, parties: parties) }
        _ = try await s.start(connectionId: "conn-1", sdp: "v=0", suites: [s1], media: .audio)
        gateway.acceptResult = { AcceptedCall(callId: $0.callId, sdp: "v=0 answer", keys: self.keys(), peerDeviceIk: Self.key8) }
        gateway.send(answerEvent())
        await settle()
        #expect(!s.callIsFormTwo(callId: callId))
    }
}
