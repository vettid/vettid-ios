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
        e.emit(.cameraFailed)
        await runCurrent()
        let l = try live(m)
        // Off as the member's own switch turns it off: no update, black frames, the call's media still video.
        #expect(l.phase == .active && l.media == .video && !l.cameraOn && !e.cameraWanted)
        #expect(signalling.updates.isEmpty && updateCalls(e).isEmpty)
        #expect(l.videoNotice?.kind == .cameraStopped)
        #expect(CallTexts.notice(.cameraStopped, firstName: "Ada") == "Your camera stopped. The call is still going.")
    }

    @Test func theLineIsOncePerFailureAndTheMemberCanTurnTheCameraOnAgain() async throws {
        let m = machine()
        let e = try await activeVideoCaller(m)
        e.emit(.cameraFailed)
        await runCurrent()
        let first = try #require(try live(m).videoNotice)
        m.clearVideoNotice()
        await runCurrent()
        #expect(try live(m).videoNotice == nil)
        // A camera that is off cannot fail again: nothing is said twice for one failure.
        e.emit(.cameraFailed)
        await runCurrent()
        #expect(try live(m).videoNotice == nil)
        // On again by the member, and a second failure is a second line.
        m.setCamera(true)
        await runCurrent()
        #expect(try live(m).cameraOn && e.cameraWanted)
        e.emit(.cameraFailed)
        await runCurrent()
        let second = try #require(try live(m).videoNotice)
        #expect(second.kind == .cameraStopped && second.id != first.id)
    }

    @Test func aFailureWhileTheAppIsInTheBackgroundSaysNothingAndLeavesTheCameraSwitchAlone() async throws {
        let m = machine()
        let e = try await activeVideoCaller(m)
        m.setAppActive(false)
        await runCurrent()
        // The interruption that comes with the background (the app stops the camera then, by design).
        e.emit(.cameraFailed)
        await runCurrent()
        #expect(try live(m).videoNotice == nil && live(m).cameraOn)
        m.setAppActive(true)
        await runCurrent()
        #expect(try live(m).videoNotice == nil && live(m).cameraOn && e.cameraWanted)
    }

    @Test func theLineBelongsToItsCallAndNeverReachesTheNext() async throws {
        let m = machine()
        let e = try await activeVideoCaller(m)
        e.emit(.cameraFailed)
        await runCurrent()
        #expect(try live(m).videoNotice?.kind == .cameraStopped)
        m.hangUp()
        await runCurrent()
        // Another call, voice and then video: no line, and the camera switch is on again.
        let n = machine(cameras: .both)
        n.callWithVideo("conn-2")
        await runCurrent()
        let l = try live(n)
        #expect(l.videoNotice == nil && l.cameraOn)
        // A late failure of the first engine is not this call's.
        e.emit(.cameraFailed)
        await runCurrent()
        #expect(try live(n).videoNotice == nil)
    }

    @Test func aFailureInAVoiceCallIsNotAnything() async throws {
        let m = machine()
        let e = try await activeCaller(m)
        e.emit(.cameraFailed)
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
        #expect(signalling.updates.isEmpty && updateCalls(e).isEmpty, "no change of the call is started")
        // Nothing is left asking: a later tap on Video asks again as before.
        m.requestVideo()
        await runCurrent()
        #expect(explainer.asking)
    }
}
