import Foundation
import Testing
@testable import VettIDCalls

/// (C4, ANDROID-PLAN §4 "Video in calls (C4)" "What the member sees") Which buttons each call screen has, their texts and what
/// VoiceOver says of them, and the countdown of the other member's question.
@Suite struct CallControlsTests {
    func live(
        _ phase: CallPhase, _ direction: CallDirection = .outgoing, media: CallMediaKind = .audio, muted: Bool = false,
        cameraOn: Bool = true, request: VideoRequest = .none
    ) -> CallState.Live {
        CallState.Live(
            connectionId: "c1", direction: direction, phase: phase, muted: muted, media: media, cameraOn: cameraOn, videoRequest: request
        )
    }

    @Test func aVoiceCallHasTheExistingButtonsAndVideoOnceMediaFlows() {
        #expect(CallControls.rows(live(.calling), cameras: .both) == [[.mute, .end, .speaker]])
        #expect(CallControls.rows(live(.connecting), cameras: .both) == [[.mute, .end, .speaker]])
        #expect(CallControls.rows(live(.active), cameras: .both) == [[.mute, .speaker, .video], [.end]])
    }

    @Test func aVideoCallHasMuteSpeakerCameraSwitchCameraVoiceOnlyAndEnd() {
        let video = live(.active, media: .video)
        #expect(CallControls.isVideoScreen(video))
        #expect(CallControls.rows(video, cameras: .both).flatMap { $0 } == [.mute, .speaker, .camera, .switchCamera, .voiceOnly, .end])
        // Before media flows a video call placed shows the voice call's screen (chosen; not in the spec): nothing to switch yet.
        #expect(!CallControls.isVideoScreen(live(.calling, media: .video)))
        #expect(CallControls.rows(live(.ringing, media: .video), cameras: .both) == [[.mute, .end, .speaker]])
        #expect(!CallControls.isVideoScreen(live(.active, media: .audio)))
    }

    @Test func aRingingVideoCallOffersAnswerWithVideoVoiceOnlyAndDecline() {
        #expect(CallControls.incoming(live(.incoming, .incoming, media: .video), cameras: .both) == [.decline, .answer, .answerWithVideo])
        let voice = CallControls.incoming(live(.incoming, .incoming), cameras: .both)
        #expect(voice == [.decline, .answer], "a voice call is answered as before")
        #expect(CallControls.label(.answer, media: .video) == "Voice only")
        #expect(CallControls.label(.answer, media: .audio) == "Answer")
        #expect(CallControls.label(.answerWithVideo, media: .video) == "Answer with video")
        #expect(CallControls.label(.decline, media: .video) == "Decline")
    }

    @Test func theTextsOfTheButtons() {
        #expect(CallControls.label(.video) == "Video" && CallControls.label(.camera) == "Camera")
        #expect(CallControls.label(.switchCamera) == "Switch camera" && CallControls.label(.voiceOnly) == "Voice only")
        #expect(CallControls.label(.mute) == "Mute" && CallControls.label(.speaker) == "Speaker" && CallControls.label(.end) == "Hang up")
    }

    @Test func voiceOverSaysTheButtonAndItsState() {
        let on = live(.active, media: .video, cameraOn: true)
        let off = live(.active, media: .video, cameraOn: false)
        #expect(CallControls.spoken(.camera, call: on, speaker: false) == "Camera, on")
        #expect(CallControls.spoken(.camera, call: off, speaker: false) == "Camera, off")
        #expect(CallControls.spoken(.video, call: live(.active), speaker: false) == "Video, off")
        #expect(CallControls.spoken(.switchCamera, call: on, speaker: false) == "Switch camera")
        #expect(CallControls.spoken(.voiceOnly, call: on, speaker: false) == "Voice only")
        #expect(CallControls.spoken(.mute, call: live(.active, muted: true), speaker: false) == "Muted")
        #expect(CallControls.spoken(.speaker, call: on, speaker: true) == "Speaker on")
    }

    @Test func videoCannotBeAskedWhileAnOfferIsOpen() {
        #expect(CallControls.videoEnabled(live(.active)))
        #expect(!CallControls.videoEnabled(live(.active, request: .asking)))
        #expect(!CallControls.videoEnabled(live(.active, request: .peerAsks(until: Date()))))
    }

    @Test func theCountdownRunsFromOneToZeroAtTheTime() {
        let start = Date(timeIntervalSince1970: 1000)
        let until = start.addingTimeInterval(40)
        func at(_ s: TimeInterval) -> Double {
            VideoPromptCountdown.remaining(now: start.addingTimeInterval(s), start: start, until: until)
        }
        #expect(at(0) == 1 && at(20) == 0.5 && at(40) == 0 && at(60) == 0, "never below zero")
        #expect(at(-5) == 1, "never above one")
        #expect(VideoPromptCountdown.remaining(now: start, start: start, until: start) == 0, "no time left at once")
    }

    /// (owner decision a, Ground Control #21358) The screen is on the secure layer once video is on, and only then: it follows the call's
    /// media, and "Allow screenshots" turns it off.
    @Test func theSecureLayerFollowsTheMediaOfTheCall() {
        func protected(_ call: CallState, allowed: Bool = false) -> Bool { CallControls.isCaptureProtected(call, allowed: allowed) }
        #expect(protected(.live(live(.active, media: .video))))
        #expect(!protected(.live(live(.active, media: .audio))), "a voice call is not")
        #expect(!protected(.live(live(.calling, media: .video))), "nothing of video is on before media flows")
        #expect(!protected(.live(live(.incoming, .incoming, media: .video))))
        #expect(!protected(.live(live(.active, media: .video)), allowed: true), "the member allowed screenshots")
        #expect(!protected(.idle))
        #expect(!protected(.ended(CallState.Ended(connectionId: "c1", direction: .outgoing, reason: .hungUp))))
        // Video turned on and dropped again: on, then off.
        #expect([CallMediaKind.audio, .video, .audio].map { protected(.live(live(.active, media: $0))) } == [false, true, false])
    }
}

extension CallControlsTests {
    @Test func aFailureAlreadyCountedWhenTheScreenAppearsIsNotShownAgain() {
        #expect(!CallScreenRules.showsUpdateFailed(seen: nil, now: 2), "the screen came up with two counted: taken as seen")
        #expect(!CallScreenRules.showsUpdateFailed(seen: 2, now: 2))
        #expect(CallScreenRules.showsUpdateFailed(seen: 2, now: 3), "a new one is shown")
        #expect(!CallScreenRules.showsUpdateFailed(seen: 3, now: 0), "a count that went down says nothing")
    }
}

/// (IOS-PLAN §4 "Calls" (C4)) What the phone's cameras take away from the screens, and when the screen stays on.
extension CallControlsTests {
    @Test func aPhoneWithNoCameraHasNoVideoButtonAndNoAnswerWithVideo() {
        let none = CameraAvailability.noCamera
        #expect(CallControls.rows(live(.active), cameras: none) == [[.mute, .speaker], [.end]])
        #expect(CallControls.rows(live(.active), cameras: .both) == [[.mute, .speaker, .video], [.end]])
        let ringing = live(.incoming, .incoming, media: .video)
        #expect(CallControls.incoming(ringing, cameras: none) == [.decline, .answer], "Voice only, and Decline")
        #expect(CallControls.incoming(ringing, cameras: .both) == [.decline, .answer, .answerWithVideo])
    }

    @Test func switchCameraIsOnlyOfferedWithTwoCameras() {
        let video = live(.active, media: .video)
        let one = CameraAvailability(positions: [.front])
        #expect(CallControls.rows(video, cameras: one).flatMap { $0 } == [.mute, .speaker, .camera, .voiceOnly, .end])
        #expect(CallControls.rows(video, cameras: .both).flatMap { $0 }.contains(.switchCamera))
    }

    @Test func theScreenStaysOnOnlyWhileAVideoCallIsOnIt() {
        func keeps(_ state: CallState) -> Bool { CallControls.keepsScreenOn(state) }
        #expect(keeps(.live(live(.active, media: .video))))
        #expect(keeps(.live(live(.active, media: .video, cameraOn: false))), "the other member's picture is watched all the same")
        #expect(!keeps(.live(live(.active, media: .audio))), "a voice call is unchanged")
        #expect(!keeps(.live(live(.calling, media: .video))))
        #expect(!keeps(.live(live(.incoming, .incoming, media: .video))))
        #expect(!keeps(.idle))
        #expect(!keeps(.ended(CallState.Ended(connectionId: "c1", direction: .outgoing, reason: .hungUp))))
    }

    @MainActor @Test func theIdleTimerIsHeldInAVideoCallAndLetGoOnEveryEnding() {
        let ended: [CallEnd] = [.hungUp, .peerHungUp, .connectionLost, .locked, .failed, .notEncrypted]
        for reason in ended {
            var states: [Bool] = []
            let lock = ScreenWakeLock(hold: { states.append(true) }, release: { states.append(false) })
            lock.follow(.live(live(.calling, media: .video)))
            #expect(states.isEmpty, "a call not yet on video leaves the timer alone")
            lock.follow(.live(live(.active, media: .video)))
            lock.follow(.live(live(.active, media: .video, cameraOn: false)))
            #expect(states == [true] && lock.held, "told once")
            lock.follow(.ended(CallState.Ended(connectionId: "c1", direction: .outgoing, reason: reason)))
            #expect(states == [true, false] && !lock.held, "\(reason)")
        }
        // Dropping video, the call going idle and the window going away let it go too.
        var states: [Bool] = []
        let lock = ScreenWakeLock(hold: { states.append(true) }, release: { states.append(false) })
        lock.follow(.live(live(.active, media: .video)))
        lock.follow(.live(live(.active, media: .audio)))
        lock.follow(.live(live(.active, media: .video)))
        lock.follow(.idle)
        lock.follow(.live(live(.active, media: .video)))
        lock.letGo()
        lock.letGo()
        #expect(states == [true, false, true, false, true, false] && !lock.held)
    }
}
