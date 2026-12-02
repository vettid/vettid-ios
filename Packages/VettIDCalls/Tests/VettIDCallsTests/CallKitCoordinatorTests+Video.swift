import Foundation
import Testing
@testable import VettIDCalls

/// (C4; IOS-PLAN §4 "Calls" (C4), difference 2; CALLS-PLAN §12.5) What CallKit is told about video: `hasVideo` for a video offer,
/// `isVideo` for a video call placed, an update when video is turned on or dropped, the caller name unchanged, and an answer from
/// CallKit's own screen that is voice only.
extension CallKitCoordinatorTests {
    func live(
        _ phase: CallPhase, _ direction: CallDirection, media: CallMediaKind
    ) -> CallState {
        .live(CallState.Live(
            connectionId: "conn-1", direction: direction, phase: phase, callId: phase == .starting ? nil : callId, media: media
        ))
    }

    func videoOffer() -> SignalEvent {
        .offer(CallOffer(
            callId: callId, connectionId: "conn-1", sdp: "v=0\r\ns=offer\r\n", exp: at(45_000), ringFor: .seconds(45), servers: [],
            suite: .aes128Gcm, formTwo: true, media: .video
        ))
    }

    @Test func anIncomingVideoOfferIsReportedWithVideoAndTheSameGenericName() async throws {
        let c = coordinator(machine())
        c.apply(live(.incoming, .incoming, media: .video))
        await settle()
        let uuid = try #require(kit.uuid)
        let expected = CallKitUpdate(handle: c.trackedHandle ?? "", name: "VettID call", hasVideo: true)
        #expect(kit.events == [.incoming(uuid, expected)])
        #expect(expected.name == CallKitName.generic, "never the member's name, video or not")
    }

    @Test func anIncomingVoiceCallIsReportedWithoutVideo() async throws {
        let c = coordinator(machine())
        c.apply(live(.incoming, .incoming, media: .audio))
        await settle()
        guard case .incoming(_, let update)? = kit.events.first else { throw WrongState(state: .idle) }
        #expect(!update.hasVideo)
    }

    @Test func aVideoCallPlacedIsStartedAsAVideoCallAndReportedWithVideo() async throws {
        let c = coordinator(machine())
        c.apply(live(.starting, .outgoing, media: .video))
        await settle()
        let uuid = try #require(kit.uuid)
        #expect(kit.actions.first == .start(uuid, handle: c.trackedHandle ?? "", video: true))
        // performStart told CallKit what the call is.
        #expect(kit.events.contains(.updated(uuid, CallKitUpdate(handle: c.trackedHandle ?? "", name: "VettID call", hasVideo: true))))
    }

    @Test func aVoiceCallPlacedIsNotAVideoCall() async throws {
        let c = coordinator(machine())
        c.apply(live(.starting, .outgoing, media: .audio))
        await settle()
        let uuid = try #require(kit.uuid)
        #expect(kit.actions.first == .start(uuid, handle: c.trackedHandle ?? "", video: false))
    }

    @Test func videoTurnedOnAndDroppedIsReportedOnceEach() async throws {
        let c = coordinator(machine())
        c.apply(live(.incoming, .incoming, media: .audio))
        c.apply(live(.active, .incoming, media: .audio))
        await settle()
        let uuid = try #require(kit.uuid)
        func updates() -> [Bool] { kit.events.compactMap { if case .updated(_, let u) = $0 { u.hasVideo } else { nil } } }
        #expect(updates().isEmpty, "nothing changed")
        c.apply(live(.active, .incoming, media: .video))
        c.apply(live(.active, .incoming, media: .video))
        await settle()
        #expect(updates() == [true])
        c.apply(live(.active, .incoming, media: .audio))
        await settle()
        #expect(updates() == [true, false])
        #expect(kit.events.contains(.updated(uuid, CallKitUpdate(handle: c.trackedHandle ?? "", name: "VettID call"))))
    }

    @Test func aVideoOfferAnsweredVoiceOnlyIsReportedAsAVoiceCall() async throws {
        let c = coordinator(machine())
        c.apply(live(.incoming, .incoming, media: .video))
        await settle()
        c.apply(live(.connecting, .incoming, media: .audio))
        await settle()
        let last = kit.events.compactMap { e -> Bool? in if case .updated(_, let u) = e { u.hasVideo } else { nil } }.last
        #expect(last == false)
    }

    @Test func theMediaChangeDuringTheReportIsToldWhenTheReportIsAnswered() async throws {
        let c = coordinator(machine())
        kit.incomingGate = Gate()
        c.apply(live(.incoming, .incoming, media: .video))
        await settle()
        c.apply(live(.connecting, .incoming, media: .audio))
        await settle()
        #expect(!kit.events.contains { if case .updated = $0 { true } else { false } }, "CallKit does not know the call yet")
        kit.incomingGate?.open()
        await settle()
        let last = kit.events.compactMap { e -> Bool? in if case .updated(_, let u) = e { u.hasVideo } else { nil } }.last
        #expect(last == false)
    }

    // MARK: the answer

    @Test func anAnswerFromCallKitsOwnScreenIsVoiceOnly() async throws {
        let m = machine()
        let c = coordinator(m)
        c.start()
        signalling.deliver(videoOffer())
        await clock.runCurrent()
        await settle()
        let uuid = try #require(kit.uuid)
        #expect(c.performAnswer(uuid: uuid))
        await clock.runCurrent()
        #expect(engines.last.answeredMedia == [.audio], "the camera never starts from CallKit's screen")
        c.stop()
    }

    @Test func theAppsAnswerWithVideoGoesThroughCallKitAndAnswersWithVideo() async throws {
        let m = CallMachine(signalling: signalling, engines: engines, clock: clock, cameraAllowed: { true }, cameras: { .both })
        let c = CallKitCoordinator(
            machine: m, provider: kit, control: kit, audio: audio, tones: tones, clock: clock, isForeground: { true },
            mayAnswer: { _ in true }
        )
        kit.delegate = c
        c.start()
        signalling.deliver(videoOffer())
        await clock.runCurrent()
        await settle()
        let uuid = try #require(kit.uuid)
        c.answer(video: true)
        await settle()
        await clock.runCurrent()
        #expect(kit.actions.contains(.answer(uuid)), "CallKit is told the call was answered")
        #expect(engines.last.answeredMedia == [.video])
        c.stop()
    }
}

extension CallKitCoordinatorTests {
    /// A second answer (Voice only after Answer with video, or a double tap) before CallKit has performed the first is not sent.
    @Test func theSecondAnswerOfACallIsNotSentToCallKit() async throws {
        let m = CallMachine(signalling: signalling, engines: engines, clock: clock, cameraAllowed: { true }, cameras: { .both })
        let c = coordinator(m)
        c.start()
        signalling.deliver(videoOffer())
        await clock.runCurrent()
        await settle()
        let uuid = try #require(kit.uuid)
        kit.holdActions = true
        c.answer(video: true)
        c.answer(video: false)
        c.answer(video: true)
        await settle()
        #expect(kit.actions == [.answer(uuid)], "one answer action, whatever was tapped after")
        kit.holdActions = false
        #expect(c.performAnswer(uuid: uuid))
        await clock.runCurrent()
        #expect(engines.last.answeredMedia == [.video], "the first answer's choice stands")
        c.stop()
    }
}

/// (C4, owner decision) A video call starts on the speaker unless a headset or another external route has the audio (the audio
/// session decides that, tested with the WebRTC glue); the coordinator asks for it once each time the call has video.
extension CallKitCoordinatorTests {
    private func preferred() -> Int { audio.log.filter { $0 == "preferSpeaker" }.count }

    /// An outgoing call up to its connecting, with the audio session active.
    private func placed(_ c: CallKitCoordinator, media: CallMediaKind) async {
        c.apply(live(.starting, .outgoing, media: media))
        await settle()
        c.audioDidActivate()
        c.apply(live(.connecting, .outgoing, media: media))
    }

    @Test func aVideoCallAsksForTheSpeakerOnceWhenItsMediaFlows() async throws {
        let c = coordinator(machine())
        await placed(c, media: .video)
        #expect(preferred() == 0, "not before media flows")
        c.apply(live(.active, .outgoing, media: .video))
        c.apply(live(.active, .outgoing, media: .video))
        #expect(preferred() == 1, "once, not at every state of the call")
        c.apply(ended(.hungUp))
    }

    @Test func aVoiceCallNeverAsksForTheSpeaker() async throws {
        let c = coordinator(machine())
        await placed(c, media: .audio)
        c.apply(live(.active, .outgoing, media: .audio))
        #expect(preferred() == 0)
        c.apply(ended(.hungUp))
    }

    @Test func videoAddedToAVoiceCallMovesItToTheSpeakerAndDroppingItLeavesTheRoute() async throws {
        let c = coordinator(machine())
        await placed(c, media: .audio)
        c.apply(live(.active, .outgoing, media: .audio))
        #expect(preferred() == 0)
        c.apply(live(.active, .outgoing, media: .video))
        #expect(preferred() == 1, "video added: the speaker")
        c.apply(live(.active, .outgoing, media: .audio))
        #expect(preferred() == 1 && !audio.log.contains("speaker(false)"), "video dropped: the route is left as it is")
        #expect(audio.log.contains("videoDropped"), "the session is told, so that a headset leaving no longer moves the call")
        c.apply(live(.active, .outgoing, media: .video))
        #expect(preferred() == 2, "video added again: the speaker again")
        c.apply(ended(.hungUp))
    }

    @Test func theMembersSpeakerControlStillWorksAfterTheDefault() async throws {
        let c = coordinator(machine())
        await placed(c, media: .video)
        c.apply(live(.active, .outgoing, media: .video))
        #expect(preferred() == 1)
        c.setSpeaker(false)
        c.apply(live(.active, .outgoing, media: .video))
        c.setSpeaker(true)
        #expect(audio.log.filter { $0.hasPrefix("speaker(") } == ["speaker(false)", "speaker(true)"])
        #expect(preferred() == 1, "the member's choice is not undone by the next state of the call")
        c.apply(ended(.hungUp))
    }

    @Test func anIncomingVideoCallAnsweredWithVoiceOnlyStaysOffTheSpeaker() async throws {
        let c = coordinator(machine())
        c.apply(live(.incoming, .incoming, media: .video))
        await settle()
        c.apply(live(.connecting, .incoming, media: .audio))
        c.apply(live(.active, .incoming, media: .audio))
        #expect(preferred() == 0)
    }
}
