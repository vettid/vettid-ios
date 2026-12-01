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
        #expect(CallControls.rows(live(.calling)) == [[.mute, .end, .speaker]])
        #expect(CallControls.rows(live(.connecting)) == [[.mute, .end, .speaker]])
        #expect(CallControls.rows(live(.active)) == [[.mute, .speaker, .video], [.end]])
    }

    @Test func aVideoCallHasMuteSpeakerCameraSwitchCameraVoiceOnlyAndEnd() {
        let video = live(.active, media: .video)
        #expect(CallControls.isVideoScreen(video))
        #expect(CallControls.rows(video).flatMap { $0 } == [.mute, .speaker, .camera, .switchCamera, .voiceOnly, .end])
        // Before media flows a video call placed shows the voice call's screen (chosen; not in the spec): nothing to switch yet.
        #expect(!CallControls.isVideoScreen(live(.calling, media: .video)))
        #expect(CallControls.rows(live(.ringing, media: .video)) == [[.mute, .end, .speaker]])
        #expect(!CallControls.isVideoScreen(live(.active, media: .audio)))
    }

    @Test func aRingingVideoCallOffersAnswerWithVideoVoiceOnlyAndDecline() {
        #expect(CallControls.incoming(live(.incoming, .incoming, media: .video)) == [.decline, .answer, .answerWithVideo])
        #expect(CallControls.incoming(live(.incoming, .incoming)) == [.decline, .answer], "a voice call is answered as before")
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
    @Test func onlyTheBackgroundStopsTheCamera() {
        #expect(CallScreenRules.cameraMayRun(inBackground: false), "active, and inactive (Control Center, the app switcher) too")
        #expect(!CallScreenRules.cameraMayRun(inBackground: true))
    }

    @Test func aFailureAlreadyCountedWhenTheScreenAppearsIsNotShownAgain() {
        #expect(!CallScreenRules.showsUpdateFailed(seen: nil, now: 2), "the screen came up with two counted: taken as seen")
        #expect(!CallScreenRules.showsUpdateFailed(seen: 2, now: 2))
        #expect(CallScreenRules.showsUpdateFailed(seen: 2, now: 3), "a new one is shown")
        #expect(!CallScreenRules.showsUpdateFailed(seen: 3, now: 0), "a count that went down says nothing")
    }
}
