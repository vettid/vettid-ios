import Foundation
import Testing
@testable import VettIDCalls

/// The microphone gate holds CallKit's Accept back (the permission is not given yet): the action is fulfilled, because a failed answer
/// ends the call on iOS 27 as "Call failed"; nothing is sent, the call keeps ringing in the app and its screen asks. If CallKit then
/// ends its call anyway, CallKit and the machine, still ringing, must not disagree: the call stops ringing here as missed, with nothing
/// sent.
extension CallKitCoordinatorTests {
    private func refusing(_ m: CallMachine) -> CallKitCoordinator {
        let c = CallKitCoordinator(
            machine: m, provider: kit, control: kit, audio: audio, tones: tones, clock: clock, isForeground: { true },
            mayAnswer: { _ in false }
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
        let c = refusing(m)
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
        let c = refusing(m)
        let uuid = try await ringing(m, c)
        #expect(c.performAnswer(uuid: uuid))
        c.answer()
        await clock.runCurrent()
        await settle()
        #expect(kit.actions.isEmpty)
        #expect(signalling.sent.contains { $0.hasPrefix("answer(") })
        c.stop()
    }

    @Test func iosEndingItsScreenAfterAHeldBackAnswerEndsTheCallAsMissed() async throws {
        let m = machine()
        let c = refusing(m)
        let uuid = try await ringing(m, c)
        #expect(c.performAnswer(uuid: uuid))
        #expect(c.performEnd(uuid: uuid))
        await clock.runCurrent()
        await settle()
        try missed(m)
        #expect(kit.actions.isEmpty)
        c.stop()
    }

    @Test func aResetAfterAHeldBackAnswerEndsTheCallAsMissed() async throws {
        let m = machine()
        let c = refusing(m)
        let uuid = try await ringing(m, c)
        #expect(c.performAnswer(uuid: uuid))
        c.providerDidReset()
        await clock.runCurrent()
        await settle()
        try missed(m)
        c.stop()
    }

    /// Without a refused answer the member's end in CallKit is a decline, as before.
    @Test func anEndWithoutARefusedAnswerStillDeclines() async throws {
        let m = machine()
        let c = refusing(m)
        let uuid = try await ringing(m, c)
        #expect(c.performEnd(uuid: uuid))
        await clock.runCurrent()
        await settle()
        guard case .ended(let e) = m.state else { throw WrongState(state: m.state) }
        #expect(e.reason == .declinedHere)
        c.stop()
    }
}
