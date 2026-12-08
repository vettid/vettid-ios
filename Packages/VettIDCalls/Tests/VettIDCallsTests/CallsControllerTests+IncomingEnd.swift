import Foundation
import Testing
import VettIDCrypto
@testable import VettIDCalls
@testable import VettIDVault

/// A ringing incoming call that nobody answers ends as missed, in the machine and in CallKit, both when the caller's `call.end`
/// arrives and when this device's own ring limit passes. The limit is VAULT-MESSAGING §10.10 "Ringing" (an offer rings for `exp`
/// minus its `ts`) plus a 3 s grace, as Android's. A missed end only reports, so the app's call screen closes at once
/// (``CallsHost``). The calls go through the controller, the signaling and CallKit's coordinator, as in the app.
extension CallsControllerTests {
    /// A controller wired to a coordinator, the vault locked until [unlocked] is called.
    func wired() -> RingingCall {
        vault.gatewayFake.incomingResult = { _ in try self.incoming() }
        let holder = Holder()
        let c = controller(FakeMicrophone(.granted), answering: { holder.coordinator?.answer(video: $0) })
        let kit = FakeKit()
        let coordinator = CallKitCoordinator(
            machine: c.machine, provider: kit, control: kit, audio: FakeAudio(), tones: FakeTones(), clock: clock,
            isForeground: { true }, mayAnswer: { c.answerFromCallKit(seq: $0) }
        )
        kit.delegate = coordinator
        coordinator.start()
        holder.coordinator = coordinator
        return RingingCall(controller: c, coordinator: coordinator, kit: kit)
    }

    func end(_ reason: String, _ id: String = callId) -> CallEvent { .ended(CallEnded(callId: id, reason: reason)) }

    /// Missed, nothing sent, and CallKit told `unanswered`, once.
    func missedEverywhere(_ r: RingingCall) throws {
        guard case .ended(let e) = r.controller.state else { throw WrongState(state: r.controller.state) }
        #expect(e.reason == .missed)
        #expect(vault.gatewayFake.ended.isEmpty && !vault.gatewayFake.asked.contains { $0.hasPrefix("end(") })
        let uuid = r.kit.uuid
        #expect(uuid != nil && r.kit.events.contains(.ended(uuid ?? UUID(), .unanswered)), "\(r.kit.events)")
        #expect(r.kit.events.filter { if case .ended = $0 { true } else { false } }.count == 1, "one CallKit end")
    }

    @Test func theCallersTimeoutEndsTheRingingCallAsMissed() async throws {
        let r = try await ringing(FakeMicrophone(.granted))
        await clock.advance(by: 43_000) // the caller's 45 s ring, ended a little early; before this phone's own limit (48 s)
        guard case .live(let l) = r.controller.state, l.phase == .incoming else { throw WrongState(state: r.controller.state) }
        vault.gatewayFake.send(end("timeout"))
        await settle()
        try missedEverywhere(r)
    }

    @Test func theOwnRingLimitEndsAnUnansweredCallAsMissedWithNoEndFromTheCaller() async throws {
        let r = try await ringing(FakeMicrophone(.granted))
        await clock.advance(by: 47_900)
        guard case .live(let l) = r.controller.state, l.phase == .incoming else { throw WrongState(state: r.controller.state) }
        await clock.advance(by: 200) // 48 s: the offer's 45 s and the 3 s grace
        await settle()
        try missedEverywhere(r)
    }

    /// The caller's end for another call changes nothing here.
    @Test func anEndForAnotherCallLeavesTheRingingCallRinging() async throws {
        let r = try await ringing(FakeMicrophone(.granted))
        vault.gatewayFake.send(end("timeout", "01JB2Z6V9K3M4N5P6Q7R8S9T99"))
        await settle()
        guard case .live(let l) = r.controller.state, l.phase == .incoming else { throw WrongState(state: r.controller.state) }
        #expect(!r.kit.events.contains { if case .ended = $0 { true } else { false } })
    }

    /// The end comes while the offer still waits for the unlock (the events are handled in order): the call rings for no time,
    /// and is missed.
    @Test func anEndThatArrivesWhileTheOfferIsStillBeingProcessedEndsTheCall() async throws {
        let r = wired()
        vault.gatewayFake.send(offerEvent())
        vault.gatewayFake.send(end("timeout"))
        await clock.advance(by: 500)
        await unlock()
        await clock.advance(by: 500)
        try missedEverywhere(r)
    }

    /// The end overtakes its offer (VAULT-MESSAGING §8.4 gives no order): the call does not ring afterwards.
    @Test func anEndThatComesBeforeItsOfferMeansTheOfferIsNotRung() async throws {
        let r = wired()
        await unlock()
        vault.gatewayFake.send(end("timeout"))
        await settle()
        vault.gatewayFake.send(offerEvent())
        await clock.advance(by: 500)
        #expect(r.controller.state == .idle)
        #expect(r.kit.uuid == nil, "CallKit never rang")
        // The same way rings another call's offer: the first was dropped for its end, not for another reason.
        let other = "01JB2Z6V9K3M4N5P6Q7R8S9T77"
        vault.gatewayFake.incomingResult = { _ in try self.incoming(callId: other) }
        vault.gatewayFake.send(offerEvent(other))
        await clock.advance(by: 500)
        guard case .live(let l) = r.controller.state, l.phase == .incoming else { throw WrongState(state: r.controller.state) }
        #expect(r.kit.uuid != nil)
    }

    /// CallKit has not yet taken the report when the caller gives up: it is told again once it has, or the phone rings on.
    @Test func anEndWhileCallKitIsStillTakingTheReportIsToldToItAfterwards() async throws {
        let gate = Gate()
        let r = wired()
        r.kit.incomingGate = gate
        await unlock()
        vault.gatewayFake.send(offerEvent())
        await settle()
        #expect(!r.kit.events.contains { if case .ended = $0 { true } else { false } }, "the report still pending")
        vault.gatewayFake.send(end("timeout"))
        await settle()
        #expect(!r.kit.events.contains { if case .ended = $0 { true } else { false } }, "nothing told before the report is taken")
        gate.open()
        await settle()
        try missedEverywhere(r)
    }

    /// The call's end after the ring limit has passed changes nothing (the call has ended already: one end only).
    @Test func theCallersEndAfterTheOwnLimitIsHarmless() async throws {
        let r = try await ringing(FakeMicrophone(.granted))
        await clock.advance(by: 49_000)
        vault.gatewayFake.send(end("timeout"))
        await settle()
        try missedEverywhere(r)
    }
}
