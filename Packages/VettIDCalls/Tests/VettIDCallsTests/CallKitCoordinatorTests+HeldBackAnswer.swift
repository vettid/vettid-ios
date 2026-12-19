import Foundation
import Testing
@testable import VettIDCalls

/// The microphone gate holds CallKit's Accept back (the permission is not given yet): the action is fulfilled, because a failed answer
/// ends the call on iOS 27 as "Call failed"; nothing is sent, the call keeps ringing in the app and its screen asks. End on CallKit's
/// screen then declines the call; a reset of the provider (which the member did not do) stops the ring as missed, with nothing sent.
extension CallKitCoordinatorTests {
    private final class Foreground { var value = true }
    private final class Gate { var open = false }

    private func heldBack(_ m: CallMachine, foreground: Foreground = Foreground(), gate: Gate = Gate()) -> CallKitCoordinator {
        let c = CallKitCoordinator(
            machine: m, provider: kit, control: kit, audio: audio, tones: tones, clock: clock, isForeground: { foreground.value },
            mayAnswer: { _ in gate.open }
        )
        kit.delegate = c
        return c
    }

    private func ringing(_ m: CallMachine, _ c: CallKitCoordinator) async throws -> UUID {
        c.start()
        signalling.deliver(offer())
        await clock.runCurrent()
        await settle()
        return try #require(kit.uuid)
    }

    private func missed(_ m: CallMachine) throws {
        guard case .ended(let e) = m.state else { throw WrongState(state: m.state) }
        #expect(e.reason == .missed)
        #expect(!signalling.sent.contains { $0.hasPrefix("end(") || $0.hasPrefix("answer(") }, "nothing was sent: no decline, no answer")
    }

    @Test func aHeldBackAnswerIsFulfilledAndTheCallKeepsRinging() async throws {
        let m = machine()
        let c = heldBack(m)
        let uuid = try await ringing(m, c)
        #expect(c.performAnswer(uuid: uuid))
        await clock.runCurrent()
        guard case .live(let l) = m.state else { throw WrongState(state: m.state) }
        #expect(l.phase == .incoming)
        #expect(kit.actions.isEmpty)
        #expect(!signalling.sent.contains { $0.hasPrefix("answer(") }, "nothing was sent")
        c.stop()
    }

    /// The member then allows the microphone and the app's own gate answers: CallKit is not asked to answer a second time.
    @Test func theAnswerAfterTheMicrophoneIsAllowedAsksCallKitForNothingMore() async throws {
        let m = machine()
        let c = heldBack(m)
        let uuid = try await ringing(m, c)
        #expect(c.performAnswer(uuid: uuid))
        c.answer()
        await clock.runCurrent()
        await settle()
        #expect(kit.actions.isEmpty)
        #expect(signalling.sent.contains { $0.hasPrefix("answer(") })
        c.stop()
    }

    /// Owner decision: End on CallKit's screen after a held-back Accept declines the call: a decline is sent, the caller stops ringing.
    @Test func endOnCallKitsScreenAfterAHeldBackAnswerDeclinesTheCall() async throws {
        let m = machine()
        let c = heldBack(m)
        let uuid = try await ringing(m, c)
        #expect(c.performAnswer(uuid: uuid))
        #expect(c.performEnd(uuid: uuid))
        await clock.runCurrent()
        await settle()
        guard case .ended(let e) = m.state else { throw WrongState(state: m.state) }
        #expect(e.reason == .declinedHere)
        #expect(signalling.sent.contains { $0.hasPrefix("end(") }, "a decline is sent")
        #expect(!signalling.sent.contains { $0.hasPrefix("answer(") })
        #expect(kit.actions.isEmpty)
        c.stop()
    }

    @Test func aResetAfterAHeldBackAnswerEndsTheCallAsMissed() async throws {
        let m = machine()
        let c = heldBack(m)
        let uuid = try await ringing(m, c)
        #expect(c.performAnswer(uuid: uuid))
        c.providerDidReset()
        await clock.runCurrent()
        await settle()
        try missed(m)
        c.stop()
    }

    /// Without a held-back answer the member's end in CallKit is a decline, as before.
    @Test func anEndWithoutAHeldBackAnswerStillDeclines() async throws {
        let m = machine()
        let c = heldBack(m)
        let uuid = try await ringing(m, c)
        #expect(c.performEnd(uuid: uuid))
        await clock.runCurrent()
        await settle()
        guard case .ended(let e) = m.state else { throw WrongState(state: m.state) }
        #expect(e.reason == .declinedHere)
        c.stop()
    }

    /// Locked or in the background nothing can ask for the microphone: the action is fulfilled and CallKit's call ended at once,
    /// the call missed with nothing sent, not left "active" in CallKit while the caller rings on.
    @Test func aHeldBackAnswerWithTheAppNotInFrontEndsTheCallKitCallAtOnce() async throws {
        let m = machine()
        let front = Foreground()
        let c = heldBack(m, foreground: front)
        let uuid = try await ringing(m, c)
        front.value = false
        #expect(c.performAnswer(uuid: uuid))
        await clock.runCurrent()
        await settle()
        try missed(m)
        #expect(kit.events.filter { if case .ended = $0 { true } else { false } }.count == 1, "told once")
        #expect(kit.events.contains(.ended(uuid, .unanswered)), "told as the missed call it is")
        #expect(kit.actions.isEmpty)
        c.stop()
    }

    @Test func theRingTimeoutAfterAHeldBackAnswerEndsTheCallKitCallAsUnanswered() async throws {
        let m = machine()
        let c = heldBack(m)
        let uuid = try await ringing(m, c)
        #expect(c.performAnswer(uuid: uuid))
        await clock.advance(by: 48_001)
        await settle()
        guard case .ended(let e) = m.state else { throw WrongState(state: m.state) }
        #expect(e.reason == .missed)
        #expect(kit.events.filter { $0 == .ended(uuid, .unanswered) }.count == 1)
        #expect(kit.events.filter { if case .ended = $0 { true } else { false } }.count == 1, "nothing else was ended")
        #expect(kit.actions.isEmpty)
        c.stop()
    }

    @Test func theCallersHangUpAfterAHeldBackAnswerEndsTheCallKitCallAsUnanswered() async throws {
        let m = machine()
        let c = heldBack(m)
        let uuid = try await ringing(m, c)
        #expect(c.performAnswer(uuid: uuid))
        signalling.deliver(.end(callId: callId, reason: "hangup"))
        await clock.runCurrent()
        await settle()
        guard case .ended(let e) = m.state else { throw WrongState(state: m.state) }
        #expect(kit.events.filter { if case .ended = $0 { true } else { false } }.count == 1)
        // A caller who hangs up while it still rings leaves a missed call, which CallKit is told as unanswered.
        #expect(e.reason == .missed, "\(e.reason)")
        #expect(kit.events.contains(.ended(uuid, .unanswered)))
        #expect(kit.actions.isEmpty)
        c.stop()
    }

    /// The member allowed the microphone and answered; CallKit's End then hangs the answered call up (no decline).
    @Test func endAfterAllowOnceTheAnswerWasSentHangsUp() async throws {
        let m = machine()
        let c = heldBack(m)
        let uuid = try await ringing(m, c)
        #expect(c.performAnswer(uuid: uuid))
        c.answer()
        await clock.runCurrent()
        await settle()
        #expect(c.performEnd(uuid: uuid))
        await clock.runCurrent()
        await settle()
        #expect(signalling.sent.contains { $0.hasPrefix("end(") && $0.contains("hangup") }, "a hang-up is sent")
        #expect(!signalling.sent.contains { $0.contains("decline") }, "no decline")
        c.stop()
    }

    @Test func aResetAfterTheAnswerWasSentHangsUp() async throws {
        let m = machine()
        let c = heldBack(m)
        let uuid = try await ringing(m, c)
        #expect(c.performAnswer(uuid: uuid))
        c.answer()
        await clock.runCurrent()
        await settle()
        c.providerDidReset()
        await clock.runCurrent()
        await settle()
        #expect(signalling.sent.contains { $0.hasPrefix("end(") && $0.contains("hangup") }, "a hang-up is sent")
        #expect(!signalling.sent.contains { $0.contains("decline") }, "no decline")
        c.stop()
    }

    /// The machine already answers (CallKit's answer was allowed): a later held-back-looking Accept with the app not in front only
    /// fulfills; it does not end the CallKit call.
    @Test func anAcceptWhileTheMachineAlreadyAnswersKeepsTheCallKitCall() async throws {
        let m = machine()
        let front = Foreground()
        let gate = Gate()
        let c = heldBack(m, foreground: front, gate: gate)
        let uuid = try await ringing(m, c)
        gate.open = true
        #expect(c.performAnswer(uuid: uuid))
        await clock.runCurrent()
        await settle()
        gate.open = false
        front.value = false
        #expect(c.performAnswer(uuid: uuid))
        await clock.runCurrent()
        await settle()
        #expect(!kit.events.contains { if case .ended = $0 { true } else { false } }, "CallKit keeps the call")
        if case .ended = m.state { Issue.record("the call must not end") }
        c.stop()
    }
}
