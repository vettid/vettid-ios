import Foundation
import os
import Testing
import VettIDCrypto
import VettIDRelay
import VettIDTesting
@testable import VettIDVault

// Fixtures (JSON bodies of the fake vault) stay on one line each.
// swiftlint:disable line_length

/// (VAULT-MESSAGING 0.97.0 §10.10 "Placing a call", "Servers and credentials") `call.start` is deposited again, with the same
/// inner `id`, while no answer has come, and given up with its hang-up at the end of the wait; the first answer is the one used;
/// a cached copy marked `withheld: true` is kept as the call. The times are short here: 10 s and 20 s of 30 s in the app.
/// A resend that must go is set 3 s or more after the first deposit, and the second of two 3 s after the first: a resend time
/// already past when the first deposit returns is skipped, and on a loaded runner that deposit can take a second or more.
extension VaultDeviceTests {
    @Test func callStartIsDepositedAgainWithTheSameIdThenRungOff() async throws {
        let (d, v) = try await pairedDevice()
        let api = VaultApi(device: d)
        await #expect(throws: VaultStateError.self) {
            _ = try await api.callStart("conn-1", pinnedFingerprint: Self.callFp, sdp: Self.callSdp, timeout: 9, resendAfter: [3, 6])
        }
        let first = try v.open(try await relay.nextDeposit().payload)
        let second = try v.open(try await relay.nextDeposit().payload)
        let third = try v.open(try await relay.nextDeposit().payload)
        #expect([first, second, third].allSatisfy { $0.type == "call.start" })
        #expect(second.id == first.id && third.id == first.id, "the same request: the vault answers it again, it places nothing again")
        #expect(second.body == first.body && third.body == first.body)
        let end = try v.open(try await relay.nextDeposit().payload)
        #expect(end.type == "call.end")
        #expect(String(bytes: end.body, encoding: .utf8) == #"{"call_id":"\#(try StrictJson.parseObject(first.body).string("call_id"))","reason":"hangup"}"#)
        #expect(await relay.noDeposit(within: 0.3), "nothing more")
        #expect(CallLimits.startResends == [10, 20] && CallLimits.startTimeout == 30, "the app's times (0.97.0)")
    }

    /// Answered after the first resend: the call is placed, and nothing is deposited again.
    @Test func theFirstAnswerEndsTheResends() async throws {
        let (d, v) = try await pairedDevice()
        let api = VaultApi(device: d)
        let starting = Task { try await api.callStart("conn-1", pinnedFingerprint: Self.callFp, sdp: Self.callSdp, timeout: 9, resendAfter: [3, 6]) }
        let first = try v.open(try await relay.nextDeposit().payload)
        let again = try v.open(try await relay.nextDeposit().payload)
        #expect(again.id == first.id)
        let callId = try StrictJson.parseObject(first.body).string("call_id")
        let exp = try millis(Date().addingTimeInterval(45))
        let answer = try iceBody(JsonBuilder().string("call_id", callId).string("exp", ts(exp)), v, callId).build()
        try await d.handle(try v.seal("call.start", answer, re: first.id, status: Inner.statusOK))
        let call = try await starting.value
        #expect(call.callId == callId)
        // The same answer again (the vault's to the resend) matches nothing now.
        try await d.handle(try v.seal("call.start", answer, re: first.id, status: Inner.statusOK))
        // The window reaches past the 6 s resend (the answer comes at about 3 s) with 3 s to spare for a slow runner.
        #expect(await relay.noDeposit(within: 4), "no resend after the answer, and no hang-up")
    }

    /// A cached copy marked `withheld: true` (the vault no longer held the call's TURN entry): the call is kept, with the
    /// servers the copy has, and not placed again.
    @Test func aWithheldCopyIsKeptAsTheCall() async throws {
        let (d, v) = try await pairedDevice()
        let api = VaultApi(device: d)
        let starting = Task { try await api.callStart("conn-1", pinnedFingerprint: Self.callFp, sdp: Self.callSdp, timeout: 6, resendAfter: [3]) }
        let first = try v.open(try await relay.nextDeposit().payload)
        _ = try v.open(try await relay.nextDeposit().payload)
        let callId = try StrictJson.parseObject(first.body).string("call_id")
        let exp = try millis(Date().addingTimeInterval(45))
        let copy = try iceBody(JsonBuilder().string("call_id", callId).string("exp", ts(exp)), v, callId).bool("withheld", true).build()
        try await d.handle(try v.seal("call.start", copy, re: first.id, status: Inner.statusOK))
        let call = try await starting.value
        #expect(call.callId == callId && call.ice.servers.isEmpty)
        #expect(await relay.noDeposit(within: 0.5), "kept: no hang-up, no new call.start")
    }

    /// The times count from the first deposit: a resend the relay is slow to take does not delay the end of the wait.
    @Test func aSlowResendDoesNotDelayTheEndOfTheWait() async throws {
        let (d, v) = try await pairedDevice()
        // Every deposit after the first is held until the end of the test: the resend never returns.
        let gate = FakeHTTPServer.Gate()
        relay.holdDepositsAfter = 1
        relay.holdDeposits = gate
        defer {
            gate.open()
            relay.holdDeposits = nil
            relay.holdDepositsAfter = 0
        }
        let began = ContinuousClock.now
        let waiting = Task { try await d.requestOnce("call.start", timeout: 5, resendAfter: [3]) }
        #expect(try v.open(try await relay.nextDeposit().payload).type == "call.start")
        _ = try await relay.nextDeposit()
        await #expect(throws: VaultStateError.self) { _ = try await waiting.value }
        // Its 5 s wait, with room for a loaded runner; a resend awaited in the wait would wait out the relay client's tries
        // (20 s each) for the held deposit.
        #expect(began.duration(to: .now) < .seconds(10), "ended at its time, not after the stalled resend")
    }

    /// The times count from the first deposit's start: a first deposit the relay is slow to take does not lengthen the wait.
    @Test func aSlowFirstDepositDoesNotLengthenTheWait() async throws {
        let (d, v) = try await pairedDevice()
        let gate = FakeHTTPServer.Gate()
        relay.holdDeposits = gate
        let waiting = Task { try await d.requestOnce("call.start", timeout: 4) }
        #expect(try v.open(try await relay.nextDeposit().payload).type == "call.start")
        // Held for the whole wait: counted from the deposit's start the wait ends as the deposit returns; counted from its
        // end it would last 4 s more. Timed from the release, so a slow runner's late wake from the sleep counts on neither
        // side: the bound leaves 3 s for the held deposit's reply and stays 1 s under the wrong wait.
        try await Task.sleep(for: .seconds(4))
        let released = ContinuousClock.now
        relay.holdDeposits = nil
        gate.open()
        await #expect(throws: VaultStateError.self) { _ = try await waiting.value }
        #expect(released.duration(to: .now) < .seconds(3), "4 s from the first deposit's start, not from its end")
    }

    /// The answer came while the first deposit was still with the relay, which kept it past the whole wait: the answer is
    /// used, though no time is left to wait for it.
    @Test func anAnswerThatCameDuringASlowFirstDepositIsUsed() async throws {
        let (d, v) = try await pairedDevice()
        let gate = FakeHTTPServer.Gate()
        relay.holdDeposits = gate
        defer { relay.holdDeposits = nil }
        let waiting = Task { try await d.requestOnce("call.start", timeout: 0.5) }
        let first = try v.open(try await relay.nextDeposit().payload)
        try await d.handle(try v.seal("call.start", #"{"ok":1}"#, re: first.id, status: Inner.statusOK))
        try await Task.sleep(for: .seconds(1))
        gate.open()
        let answer = try await waiting.value
        #expect(answer.inner.re == first.id, "answered, not given up")
    }

    /// A first deposit the relay took only after a resend time had passed: that resend is skipped (the request has only just
    /// reached the relay), and the later one goes at its time.
    @Test func aResendTimePastWhenTheFirstDepositReturnsIsSkipped() async throws {
        let (d, v) = try await pairedDevice()
        let gate = FakeHTTPServer.Gate()
        relay.holdDeposits = gate
        let waiting = Task { try await d.requestOnce("call.start", timeout: 8, resendAfter: [0.3, 6]) }
        let first = try v.open(try await relay.nextDeposit().payload)
        try await Task.sleep(for: .seconds(1))
        relay.holdDeposits = nil
        gate.open()
        #expect(await relay.noDeposit(within: 1.5), "the 0.3 s resend, past when the deposit returned, is skipped")
        let again = try v.open(try await relay.nextDeposit(timeout: 8).payload)
        #expect(again.id == first.id, "the 6 s one goes")
        await #expect(throws: VaultStateError.self) { _ = try await waiting.value }
    }

    /// A first deposit that outlasted the whole wait: the answer that comes just after it returns is still used, within the
    /// grace (``CallLimits/startAnswerGrace`` for `call.start`), not given up the moment the request landed.
    @Test func anAnswerJustAfterAVerySlowFirstDepositIsUsed() async throws {
        let (d, v) = try await pairedDevice()
        let gate = FakeHTTPServer.Gate()
        relay.holdDeposits = gate
        // The grace counts from the deposit's return (2 s in), not from the end of the 0.5 s wait: the answer comes 0.7 s
        // after the return, past 0.5 + 1.2 s but within 2 + 1.2 s.
        let waiting = Task { try await d.requestOnce("call.start", timeout: 0.5, answerGrace: 1.2) }
        let first = try v.open(try await relay.nextDeposit().payload)
        try await Task.sleep(for: .seconds(2))
        relay.holdDeposits = nil
        gate.open()
        try await Task.sleep(for: .milliseconds(700))
        try await d.handle(try v.seal("call.start", #"{"ok":1}"#, re: first.id, status: Inner.statusOK))
        #expect(try await waiting.value.inner.re == first.id)
    }

    /// `call.start` waits with its grace: an answer 1 s after a first deposit that outlasted the whole wait places the call.
    @Test func callStartWaitsWithItsGrace() async throws {
        let (d, v) = try await pairedDevice()
        let api = VaultApi(device: d)
        let gate = FakeHTTPServer.Gate()
        relay.holdDeposits = gate
        let starting = Task { try await api.callStart("conn-1", pinnedFingerprint: Self.callFp, sdp: Self.callSdp, timeout: 0.5, resendAfter: []) }
        let first = try v.open(try await relay.nextDeposit().payload)
        try await Task.sleep(for: .seconds(1))
        relay.holdDeposits = nil
        gate.open()
        try await Task.sleep(for: .seconds(1))
        let callId = try StrictJson.parseObject(first.body).string("call_id")
        let exp = try millis(Date().addingTimeInterval(45))
        let answer = try iceBody(JsonBuilder().string("call_id", callId).string("exp", ts(exp)), v, callId).build()
        try await d.handle(try v.seal("call.start", answer, re: first.id, status: Inner.statusOK))
        #expect(try await starting.value.callId == callId)
        #expect(CallLimits.startAnswerGrace == 5)
    }

    /// The lock gate held one resend and then opened again (the vault has taken the lock): no later resend goes.
    @Test func noResendAfterTheLockGateHeldOne() async throws {
        let (d, v) = try await pairedDevice()
        let api = VaultApi(device: d)
        // Shut from the first deposit on (the relay's hook runs before the device is answered, so before any resend is
        // asked about), and open again once it has held one: no wall-clock order between the test and the start.
        let shut = Box(false), heldOne = Box(false)
        relay.onDeposit = { shut.value = true }
        defer { relay.onDeposit = nil }
        d.setFlushGate {
            guard shut.value, !heldOne.value else { return true }
            heldOne.value = true
            return false
        }
        let starting = Task { try await api.callStart("conn-1", pinnedFingerprint: Self.callFp, sdp: Self.callSdp, timeout: 4, resendAfter: [2, 3]) }
        #expect(try v.open(try await relay.nextDeposit().payload).type == "call.start")
        await #expect(throws: (any Error).self) { _ = try await starting.value }
        #expect(heldOne.value, "the gate held the first resend")
        let next = try v.open(try await relay.nextDeposit(timeout: 2).payload)
        #expect(next.type == "call.end", "the hang-up, and no call.start after the gate opened again")
        #expect(await relay.noDeposit(within: 0.5))
    }

    /// The caller no longer wants the call (a hang-up, the vault locking): nothing is deposited again.
    @Test func noResendOnceTheCallIsNoLongerWanted() async throws {
        let (d, v) = try await pairedDevice()
        let api = VaultApi(device: d)
        // No longer wanted from the first deposit on (the relay's hook runs before the device is answered).
        let wanted = Box(true)
        relay.onDeposit = { wanted.value = false }
        defer { relay.onDeposit = nil }
        let starting = Task {
            try await api.callStart(
                "conn-1", pinnedFingerprint: Self.callFp, sdp: Self.callSdp, timeout: 4, resendAfter: [2, 3],
                mayResend: { wanted.value }
            )
        }
        #expect(try v.open(try await relay.nextDeposit().payload).type == "call.start")
        await #expect(throws: (any Error).self) { _ = try await starting.value }
        #expect(try v.open(try await relay.nextDeposit(timeout: 2).payload).type == "call.end", "no second call.start")
        #expect(await relay.noDeposit(within: 0.5))
    }

    /// A resend still out when the answer comes (the relay client trying it again) is cancelled: it does not land later.
    @Test func aResendStillOutWhenTheAnswerComesIsCancelled() async throws {
        let (d, v) = try await pairedDevice()
        // The first deposit is taken; every one after it fails, so the resend's relay client tries it again and again.
        relay.failDepositsAfter = 1
        let waiting = Task { try await d.requestOnce("call.start", timeout: 20, resendAfter: [2]) }
        let first = try v.open(try await relay.nextDeposit().payload)
        #expect(await eventually { self.relay.failedDeposits > 0 }, "the resend is out, being tried again")
        try await d.handle(try v.seal("call.start", "{}", re: first.id, status: Inner.statusOK))
        _ = try await waiting.value
        relay.failDepositsAfter = nil
        #expect(await relay.noDeposit(within: 4), "the resend's later tries were cancelled with it")
    }

    /// A withheld copy has no TURN credential: an entry that carries one anyway is not used.
    @Test func aWithheldCopysCredentialIsNotUsed() async throws {
        let (d, v) = try await pairedDevice()
        let api = VaultApi(device: d)
        let starting = Task { try await api.callStart("conn-1", pinnedFingerprint: Self.callFp, sdp: Self.callSdp, timeout: 3, resendAfter: []) }
        let first = try v.open(try await relay.nextDeposit().payload)
        let callId = try StrictJson.parseObject(first.body).string("call_id")
        let exp = try millis(Date().addingTimeInterval(45))
        let servers = [
            CallWire.IceServer(urls: ["stun:stun.example.org:3478"]),
            CallWire.IceServer(urls: ["turns:turn.example.org:5349"], username: "u", credential: "c")
        ]
        let cfg = try CallWire.marshalIce(CallWire.IceConfig(callId: callId, exp: Date(timeIntervalSince1970: Date().addingTimeInterval(21_600).timeIntervalSince1970.rounded(.down)), servers: servers))
        let copy = JsonBuilder().string("call_id", callId).string("exp", ts(exp)).base64("ice_config", cfg).base64("ice_sig", try v.ik.sign(label: CallWire.labelIce, cfg)).bool("withheld", true).build()
        try await d.handle(try v.seal("call.start", copy, re: first.id, status: Inner.statusOK))
        let call = try await starting.value
        #expect(call.ice.servers.map(\.urls) == [["stun:stun.example.org:3478"]], "the entry with a credential dropped")
    }

    /// The lock gate shut after the first deposit: nothing is deposited again, and the wait goes on to its end.
    @Test func aResendIsHeldByTheLockGate() async throws {
        let (d, v) = try await pairedDevice()
        let api = VaultApi(device: d)
        // Shut from the first deposit on (the relay's hook runs before the device is answered).
        let shut = Box(false)
        relay.onDeposit = { shut.value = true }
        defer { relay.onDeposit = nil }
        d.setFlushGate { !shut.value }
        let starting = Task { try await api.callStart("conn-1", pinnedFingerprint: Self.callFp, sdp: Self.callSdp, timeout: 3, resendAfter: [2]) }
        #expect(try v.open(try await relay.nextDeposit().payload).type == "call.start")
        await #expect(throws: (any Error).self) { _ = try await starting.value }
        d.setFlushGate { true }
        // Only the hang-up may follow (the lock gate lets it through, VaultRequestGateTests): no second call.start.
        let next = try v.open(try await relay.nextDeposit(timeout: 2).payload)
        #expect(next.type == "call.end", "the hang-up, and no second call.start before it")
        #expect(await relay.noDeposit(within: 0.5))
    }
}

// swiftlint:enable line_length

extension VaultDeviceTests {
    /// Waits (at most 10 s) until [condition] holds.
    func eventually(_ condition: @escaping @Sendable () -> Bool) async -> Bool {
        for _ in 0..<1000 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }
}
