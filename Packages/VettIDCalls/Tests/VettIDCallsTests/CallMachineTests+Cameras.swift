import Foundation
import Testing
@testable import VettIDCalls

/// (IOS-PLAN §4 "Calls" (C4)) The camera that fails in a call, the phone with no usable camera or with one, and the explanation
/// before the system's prompt closed without an answer.
extension CallMachineTests {
    /// A machine on a phone with the cameras [cameras].
    func machine(cameras: CameraAvailability) -> CallMachine {
        let camera = camera
        return CallMachine(
            signalling: signalling, engines: engines, clock: clock, cameraAllowed: { await camera.ask() }, cameras: { cameras }
        )
    }

    // MARK: the camera fails

    @Test func aCameraThatFailsInTheForegroundGoesOffAndTheCallGoesOnWithOneLine() async throws {
        let m = machine()
        let e = try await activeVideoCaller(m)
        #expect(e.cameraWanted)
        e.failCamera()
        await runCurrent()
        let l = try live(m)
        // Off as the member's own switch turns it off: no update, black frames, the call's media still video.
        #expect(l.phase == .active && l.media == .video && !l.cameraOn && l.cameraOn == e.cameraWanted)
        #expect(signalling.updates.isEmpty && updateCalls(e).isEmpty)
        #expect(l.videoNotice?.kind == .cameraStopped)
        #expect(CallTexts.notice(.cameraStopped, firstName: "Ada") == "Your camera stopped. The call is still going.")
    }

    @Test func theLineIsOncePerFailureAndTheMemberCanTurnTheCameraOnAgain() async throws {
        let m = machine()
        let e = try await activeVideoCaller(m)
        e.failCamera()
        await runCurrent()
        let first = try #require(try live(m).videoNotice)
        m.clearVideoNotice()
        await runCurrent()
        #expect(try live(m).videoNotice == nil)
        // A camera that is off cannot fail again: nothing is said twice for one failure.
        e.failCamera()
        await runCurrent()
        #expect(try live(m).videoNotice == nil)
        // On again by the member, and a second failure is a second line.
        m.setCamera(true)
        await runCurrent()
        #expect(try live(m).cameraOn && e.cameraWanted)
        e.failCamera()
        await runCurrent()
        let second = try #require(try live(m).videoNotice)
        #expect(second.kind == .cameraStopped && second.id != first.id)
    }

    @Test func aFailureThatLandsInTheBackgroundIsSaidWhenTheAppIsBackAndNotBefore() async throws {
        let m = machine()
        let e = try await activeVideoCaller(m)
        m.setAppActive(false)
        await runCurrent()
        e.failCamera()
        await runCurrent()
        // Off as the engine has it, nothing said while nobody looks.
        #expect(try live(m).videoNotice == nil && !live(m).cameraOn && !e.cameraWanted)
        m.setAppActive(true)
        await runCurrent()
        // Nothing fails silently: the line, once, when the app is back.
        #expect(try live(m).videoNotice?.kind == .cameraStopped && !live(m).cameraOn)
        m.clearVideoNotice()
        m.setAppActive(false)
        m.setAppActive(true)
        await runCurrent()
        #expect(try live(m).videoNotice == nil, "once")
        m.setCamera(true)
        await runCurrent()
        #expect(try live(m).cameraOn && e.cameraWanted)
    }

    @Test func aBackgroundFailureOfACallThatEndedMeanwhileSaysNothingToTheNextCall() async throws {
        let m = machine()
        let e = try await activeVideoCaller(m)
        m.setAppActive(false)
        e.failCamera()
        await runCurrent()
        m.hangUp()
        await runCurrent()
        m.setAppActive(true)
        await runCurrent()
        signalling.startResult = { PlacedCall(callId: "call-2", exp: at(45_000), formTwo: true) }
        m.callWithVideo("conn-2")
        await runCurrent()
        #expect(try live(m).videoNotice == nil && live(m).cameraOn)
        m.setAppActive(false)
        m.setAppActive(true)
        await runCurrent()
        #expect(try live(m).videoNotice == nil)
    }

    @Test func theLineBelongsToItsCallAndNeverReachesTheNext() async throws {
        let m = machine()
        let e = try await activeVideoCaller(m)
        e.failCamera()
        await runCurrent()
        #expect(try live(m).videoNotice?.kind == .cameraStopped && !live(m).cameraOn)
        m.hangUp()
        await runCurrent()
        // Another call on the same machine: no line, and the camera switch is on again.
        signalling.startResult = { PlacedCall(callId: "call-2", exp: at(45_000), formTwo: true) }
        m.callWithVideo("conn-2")
        await runCurrent()
        let l = try live(m)
        #expect(l.connectionId == "conn-2" && l.videoNotice == nil && l.cameraOn)
        // A late failure of the first call's engine is not this call's.
        e.failCamera()
        await runCurrent()
        #expect(try live(m).videoNotice == nil && live(m).cameraOn)
    }

    @Test func aFailureInAVoiceCallIsNotAnything() async throws {
        let m = machine()
        let e = try await activeCaller(m)
        e.failCamera()
        await runCurrent()
        #expect(try live(m).videoNotice == nil)
    }

    // MARK: no usable camera

    @Test func aPhoneWithNoCameraAsksNothingAndMakesNoVideo() async throws {
        let m = machine(cameras: .noCamera)
        // Video call: a voice call, the permission never asked.
        m.callWithVideo("conn-1")
        await runCurrent()
        #expect(camera.asked == 0 && signalling.startedMedia == [.audio] && engines.last.offeredMedia == [.audio])
        m.hangUp()
        await runCurrent()
        // Answer with video: voice only.
        signalling.deliver(videoOffer("call-2"))
        await runCurrent()
        m.answerWithVideo()
        await runCurrent()
        #expect(camera.asked == 0 && engines.last.answeredMedia == [.audio])
        m.hangUp()
        await runCurrent()
    }

    @Test func aPhoneWithNoCameraNeverAsksForVideoInACallOrTurnsTheOthersOn() async throws {
        let m = machine(cameras: .noCamera)
        let e = try await activeCallee(m)
        m.requestVideo()
        await runCurrent()
        #expect(camera.asked == 0 && signalling.updates.isEmpty)
        // The other member's question: Turn on video asks nothing of the system and answers voice only.
        signalling.deliver(peer(.offer, 1, media: "video", sdp: Self.videoSdp))
        await runCurrent()
        m.acceptVideo()
        await runCurrent()
        #expect(camera.asked == 0 && !e.cameraWanted)
        #expect(updateCalls(e).first == "prepareUpdateAnswer(audio)")
    }

    @Test func theCameraAvailabilityOfThePhone() {
        let nothing = CameraAvailability.noCamera
        #expect(CameraAvailability(positions: []) == nothing && !nothing.hasCamera && !nothing.canSwitch)
        let front = CameraAvailability(positions: [.front])
        #expect(front.hasCamera && !front.canSwitch)
        let rear = CameraAvailability(positions: [.rear])
        #expect(rear.hasCamera && !rear.canSwitch)
        #expect(CameraAvailability(positions: [.front, .rear]) == .both && CameraAvailability.both.canSwitch)
    }

    // MARK: switching cameras

    @Test func switchCameraNeedsTwoCameras() async throws {
        let one = machine(cameras: CameraAvailability(positions: [.front]))
        let e = try await activeVideoCaller(one)
        one.switchCamera()
        await runCurrent()
        #expect(try live(one).camera == .front && e.cameraPosition == .front)
        #expect(!e.videoCalls.contains { $0.hasPrefix("setCameraPosition") })
    }

    @Test func switchCameraWithTwoCamerasSwitches() async throws {
        let two = machine()
        let f = try await activeVideoCaller(two)
        two.switchCamera()
        await runCurrent()
        #expect(try live(two).camera == .rear && f.cameraPosition == .rear)
    }

    // MARK: the explanation is dismissed

    @Test func dismissingTheExplanationOnlyClosesItAndChangesNothing() async throws {
        let (m, x) = explaining()
        let (explainer, authorizer) = (x.explainer, x.authorizer)
        let e = try await activeCallee(m)
        m.requestVideo()
        await runCurrent()
        #expect(explainer.asking)
        // A swipe down and Not now are the same close.
        explainer.notNow()
        await runCurrent()
        #expect(!explainer.asking && authorizer.asked == 0, "the system's prompt is not shown")
        let l = try live(m)
        #expect(l.media == .audio && !e.cameraWanted && l.videoRequest == .none)
        #expect(l.videoNotice == nil, "no line: nothing was refused")
        #expect(signalling.updates.isEmpty && updateCalls(e).isEmpty, "no change of the call is started")
        // Nothing is left asking: a later tap on Video asks again as before.
        m.requestVideo()
        await runCurrent()
        #expect(explainer.asking)
    }

    @Test func aRealDenialOfTheCameraKeepsItsLine() async throws {
        let explainer = CameraExplainer()
        let authorizer = CameraPermissionTests.Authorizer(.denied, answer: false)
        let m = CallMachine(
            signalling: signalling, engines: engines, clock: clock,
            cameraAllowed: { await CameraPermission(authorizer, explain: explainer.explain).allowed() },
            cameras: { .both }, cameraAsk: { await CameraPermission(authorizer, explain: explainer.explain).ask() }
        )
        _ = try await activeCallee(m)
        m.requestVideo()
        await runCurrent()
        #expect(try live(m).videoNotice?.kind == .cameraNotAllowed && authorizer.asked == 0 && !explainer.asking)
    }

    @Test func dismissingTheExplanationOfThePeersQuestionLeavesTheQuestionStanding() async throws {
        let (m, x) = explaining()
        let (explainer, authorizer) = (x.explainer, x.authorizer)
        let e = try await activeCallee(m)
        signalling.deliver(peer(.offer, 1, media: "video", sdp: Self.videoSdp))
        await runCurrent()
        m.acceptVideo()
        await runCurrent()
        #expect(explainer.asking)
        explainer.notNow()
        await runCurrent()
        let l = try live(m)
        #expect(!explainer.asking && authorizer.asked == 0)
        #expect(l.videoNotice == nil && l.media == .audio && !e.cameraWanted)
        #expect(updateCalls(e).isEmpty, "no answer was made")
        guard case .peerAsks = l.videoRequest else { Issue.record("the question stands: \(l.videoRequest)"); return }
        // The member can try again, and the time-out still answers audio.
        m.acceptVideo()
        await runCurrent()
        #expect(explainer.asking)
        await advance(25_001)
        #expect(updateCalls(e) == ["prepareUpdateAnswer(audio)", "commitUpdateAnswer"])
    }

    @Test func dismissingTheExplanationWhilePlacingAVideoCallPlacesNothing() async throws {
        let (m, x) = explaining()
        m.callWithVideo("conn-1")
        await runCurrent()
        #expect(x.explainer.asking)
        x.explainer.notNow()
        await runCurrent()
        // Nothing placed, no call op started: the member is where they tapped Video call.
        #expect(x.authorizer.asked == 0 && !x.explainer.asking)
        #expect(m.state == .idle && signalling.sent.isEmpty && engines.created.isEmpty)
        // They can tap Video call again (asked again), or Call.
        m.callWithVideo("conn-1")
        await runCurrent()
        #expect(x.explainer.asking)
        x.explainer.notNow()
        await runCurrent()
        m.call("conn-1")
        await runCurrent()
        #expect(try live(m).media == .audio && live(m).videoNotice == nil && signalling.startedMedia == [.audio])
    }

    @Test func aVideoCallTappedAgainAfterADismissalIsPlacedWithVideoWhenAllowed() async throws {
        let (m, x) = explaining()
        m.callWithVideo("conn-1")
        await runCurrent()
        x.explainer.notNow()
        await runCurrent()
        m.callWithVideo("conn-1")
        await runCurrent()
        x.explainer.allow()
        await runCurrent()
        #expect(x.authorizer.asked == 1 && signalling.startedMedia == [.video])
        #expect(try live(m).media == .video)
    }

    @Test func aRealDenialWhilePlacingAVideoCallPlacesAVoiceCallWithItsLine() async throws {
        let authorizer = CameraPermissionTests.Authorizer(.denied, answer: false)
        let explainer = CameraExplainer()
        let m = CallMachine(
            signalling: signalling, engines: engines, clock: clock,
            cameraAllowed: { false }, cameras: { .both },
            cameraAsk: { await CameraPermission(authorizer, explain: explainer.explain).ask() }
        )
        m.callWithVideo("conn-1")
        await runCurrent()
        #expect(signalling.startedMedia == [.audio])
        #expect(try live(m).media == .audio && live(m).videoNotice?.kind == .cameraNotAllowed)
    }

    @Test func dismissingTheExplanationWhileAnsweringWithVideoLeavesTheCallRingingAndUnanswered() async throws {
        let (m, x) = explaining()
        signalling.deliver(videoOffer())
        await runCurrent()
        m.answerWithVideo()
        await runCurrent()
        #expect(x.explainer.asking)
        x.explainer.notNow()
        await runCurrent()
        let l = try live(m)
        #expect(l.phase == .incoming && l.media == .video && l.videoNotice == nil)
        #expect(x.authorizer.asked == 0 && !signalling.sent.contains { $0.hasPrefix("answer") } && engines.created.isEmpty)
        // Still ringing: Answer with video works, asked again...
        m.answerWithVideo()
        await runCurrent()
        #expect(x.explainer.asking)
        x.explainer.allow()
        await runCurrent()
        #expect(signalling.sent.contains { $0.hasPrefix("answer") } && engines.last.answeredMedia == [.video])
    }

    @Test func afterADismissalWhileAnsweringVoiceOnlyAndDeclineStillWork() async throws {
        do {
            let (m, x) = explaining()
            signalling.deliver(videoOffer())
            await runCurrent()
            m.answerWithVideo()
            await runCurrent()
            x.explainer.notNow()
            await runCurrent()
            m.answer()
            await runCurrent()
            #expect(engines.last.answeredMedia == [.audio] && signalling.sent.contains { $0.hasPrefix("answer") })
            #expect(x.authorizer.asked == 0)
            m.hangUp()
            await runCurrent()
        }
        let other = FakeSignalling()
        let engines2 = FakeEngines()
        let explainer = CameraExplainer()
        let authorizer = CameraPermissionTests.Authorizer(.undetermined, answer: true)
        let n = CallMachine(
            signalling: other, engines: engines2, clock: clock,
            cameraAllowed: { await CameraPermission(authorizer, explain: explainer.explain).allowed() }, cameras: { .both },
            cameraAsk: { await CameraPermission(authorizer, explain: explainer.explain).ask() }
        )
        other.deliver(offer("call-3", media: .video))
        await runCurrent()
        n.answerWithVideo()
        await runCurrent()
        explainer.notNow()
        await runCurrent()
        n.decline()
        await runCurrent()
        #expect(other.sent.contains { $0.hasPrefix("end(call-3") } && other.sent.allSatisfy { !$0.hasPrefix("answer") })
        #expect(try ended(n).reason == .declinedHere)
    }
}
