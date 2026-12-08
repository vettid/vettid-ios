#if os(iOS)
import AVFoundation
import Foundation
import Testing
import VettIDCalls
@preconcurrency import WebRTC
@testable import VettIDCallsWebRTC

/// The audio glue on the simulator: the stack's manual-audio switches follow CallKit's activation, and the session is never
/// activated by this type. Serialized: the stack's audio session is a singleton.
@Suite(.serialized) @MainActor
struct RtcCallAudioSessionTests {
    let rtc = RTCAudioSession.sharedInstance()

    @Test func prepareSetsTheModeAndLeavesTheAudioUnitOffAndTheSessionInactive() {
        let audio = RtcCallAudioSession()
        audio.prepare()
        #expect(rtc.useManualAudio)
        #expect(!rtc.isAudioEnabled)
        #expect(!rtc.isActive, "never activated by the app")
        let session = AVAudioSession.sharedInstance()
        #expect(session.category == .playAndRecord)
        #expect(session.mode == .voiceChat)
        #expect(session.categoryOptions.contains(RtcCallAudioSession.categoryOptions))
        #expect(!session.categoryOptions.contains(.defaultToSpeaker), "the speaker only when the member asks")
    }

    @Test func theAudioUnitRunsOnlyBetweenCallKitsActivationAndDeactivation() {
        let audio = RtcCallAudioSession()
        audio.prepare()
        audio.didActivate()
        #expect(rtc.isAudioEnabled)
        audio.didDeactivate()
        #expect(!rtc.isAudioEnabled)
        #expect(audio.state == AudioState())
    }

    @Test func aSpeakerRequestBeforeTheActivationWaitsForIt() {
        let audio = RtcCallAudioSession()
        audio.prepare()
        audio.setSpeaker(true)
        #expect(!audio.speakerApplied, "nothing is applied to the session before CallKit activates it")
        audio.didActivate()
        #expect(audio.speakerApplied, "the request is applied at the activation")
        audio.setSpeaker(false)
        #expect(!audio.speakerApplied)
        audio.setSpeaker(true)
        #expect(audio.speakerApplied)
        audio.didDeactivate()
        #expect(!audio.speakerApplied)
        audio.callEnded()
    }

    /// An interruption (a cellular call) deactivates the session; the speaker the member asked for is back when it activates again,
    /// and the end of the call ends the request.
    @Test func theSpeakerRequestSurvivesADeactivationAndEndsWithTheCall() {
        let audio = RtcCallAudioSession()
        audio.prepare()
        audio.didActivate()
        audio.setSpeaker(true)
        audio.didDeactivate()
        #expect(!audio.speakerApplied)
        audio.didActivate()
        #expect(audio.speakerApplied, "applied again at the next activation")
        audio.didDeactivate()
        audio.callEnded()
        audio.didActivate()
        #expect(!audio.speakerApplied, "the next call starts without it")
        audio.didDeactivate()
    }

    /// A speaker override that fails leaves `speakerApplied` false (what the session has), and is tried again at the next
    /// activation.
    @Test func aFailedSpeakerOverrideIsNotAppliedAndIsTriedAgainAtTheNextActivation() {
        let port = FlakySpeakerOverride()
        let audio = RtcCallAudioSession(speakerOverride: port)
        audio.prepare()
        audio.didActivate()
        port.fails = true
        audio.setSpeaker(true)
        #expect(!audio.speakerApplied, "the override failed")
        audio.didDeactivate()
        port.fails = false
        audio.didActivate()
        #expect(audio.speakerApplied, "tried again at the activation")
        #expect(port.asked.last == true)
        audio.didDeactivate()
        audio.callEnded()
    }

    /// CallKit may activate the session before the engine opens (answer, fulfil, then the machine's turn): the engine must not
    /// switch the audio off again.
    @Test func anEngineOpenedAfterTheActivationLeavesTheAudioOn() throws {
        _ = TestStack.ready
        let audio = RtcCallAudioSession()
        audio.prepare()
        audio.didActivate()
        #expect(rtc.isAudioEnabled)
        let engine = try WebRtcMediaEngineFactory(audioSession: audio).create(config: MediaConfig())
        #expect(rtc.useManualAudio && rtc.isAudioEnabled, "left as the session had it")
        engine.close()
        audio.didDeactivate()
    }

    @Test func aSecondDeactivationDoesNothing() {
        let audio = RtcCallAudioSession()
        audio.prepare()
        audio.didActivate()
        audio.didDeactivate()
        rtc.isAudioEnabled = true
        audio.didDeactivate()
        #expect(rtc.isAudioEnabled, "the second call touched nothing")
        rtc.isAudioEnabled = false
    }

    /// Whatever made the engine, and whatever the session object did or did not do, the stack's audio unit is kept from starting.
    @Test func anEngineKeepsTheStackFromStartingItsAudioUnitWhateverThePathToIt() throws {
        _ = TestStack.ready
        rtc.useManualAudio = false
        rtc.isAudioEnabled = true
        let engine = try WebRtcMediaEngineFactory(audioSession: TestAudioSession()).create(config: MediaConfig())
        #expect(rtc.useManualAudio && !rtc.isAudioEnabled)
        engine.close()
    }

    @Test func theStackIsKeptFromStartingItsAudioUnitAsSoonAsTheSessionObjectExists() {
        rtc.useManualAudio = false
        rtc.isAudioEnabled = true
        _ = RtcCallAudioSession()
        #expect(rtc.useManualAudio && !rtc.isAudioEnabled, "set at init, before any engine, not at prepare")
    }

    @Test func theFactoryPreparesTheSessionBeforeItMakesAnEngine() throws {
        @MainActor final class Recorder: CallAudioSession {
            var state = AudioState()
            var onStateChange: (@MainActor (AudioState) -> Void)?
            var log: [String] = []
            func prepare() { log.append("prepare") }
            func didActivate() { log.append("activate") }
            func didDeactivate() { log.append("deactivate") }
            func setSpeaker(_ on: Bool) { log.append("speaker") }
            func preferSpeaker() { log.append("preferSpeaker") }
            func videoDropped() { log.append("videoDropped") }
            func callEnded() { log.append("callEnded") }
        }
        _ = TestStack.ready
        let recorder = Recorder()
        let factory = WebRtcMediaEngineFactory(audioSession: recorder)
        let engine = try factory.create(config: MediaConfig())
        #expect(recorder.log == ["prepare"], "prepared, never activated")
        engine.close()
        // A configuration the build refuses makes no engine, and prepares nothing.
        var odd = MediaConfig()
        odd.dtlsPqcTrial = true
        #expect(throws: (any Error).self) { try factory.create(config: odd) }
        #expect(recorder.log == ["prepare"])
    }

    /// A video call's default is the speaker, unless a headset, AirPods or another Bluetooth or CarPlay route is connected.
    @Test func aVideoCallPrefersTheSpeakerUnlessAnExternalRouteIsConnected() {
        let port = FlakySpeakerOverride()
        let routes = FakeRoutes()
        let audio = RtcCallAudioSession(speakerOverride: port, routes: routes)
        audio.prepare()
        audio.didActivate()
        audio.preferSpeaker()
        #expect(audio.speakerApplied && port.asked.last == true, "no headset: the speaker")
        audio.callEnded()
        for external in [AudioRoute.wired, .bluetooth] {
            routes.connected = [external]
            audio.didDeactivate()
            audio.didActivate()
            let before = port.asked.count
            audio.preferSpeaker()
            #expect(!audio.speakerApplied && port.asked.count == before, "\(external) keeps the audio")
        }
        audio.didDeactivate()
        audio.callEnded()
    }

    /// Whatever the default did, the member's Speaker control still works, both ways, and the end of the call ends the request.
    @Test func theMembersSpeakerControlStillWorksAfterTheDefault() {
        let port = FlakySpeakerOverride()
        let audio = RtcCallAudioSession(speakerOverride: port, routes: FakeRoutes())
        audio.prepare()
        audio.didActivate()
        audio.preferSpeaker()
        #expect(audio.speakerApplied)
        audio.setSpeaker(false)
        #expect(!audio.speakerApplied && port.asked.last == false)
        audio.setSpeaker(true)
        #expect(audio.speakerApplied && port.asked.last == true)
        audio.didDeactivate()
        audio.callEnded()
        audio.didActivate()
        #expect(!audio.speakerApplied, "the next call starts without it")
        audio.didDeactivate()
    }

    /// (Parity with Android) The last headset leaving a video call moves it to the speaker, unless the member chose a route since; what is
    /// connected decides, not the route in use.
    @Test func theLastHeadsetLeavingAVideoCallMovesItToTheSpeaker() {
        let port = FlakySpeakerOverride()
        let routes = FakeRoutes()
        routes.connected = [.bluetooth]
        let audio = RtcCallAudioSession(speakerOverride: port, routes: routes)
        audio.prepare()
        audio.didActivate()
        audio.preferSpeaker()
        #expect(!audio.speakerApplied, "a headset has the audio")
        // Another route is still connected: nothing moves.
        routes.connected = [.wired]
        audio.routeChanged(.oldDeviceUnavailable)
        #expect(!audio.speakerApplied)
        // The last one leaves: the speaker.
        routes.connected = []
        audio.routeChanged(.oldDeviceUnavailable)
        #expect(audio.speakerApplied && port.asked.last == true)
        audio.didDeactivate()
        audio.callEnded()
    }

    @Test func aHeadsetLeavingAfterTheMemberChoseARouteChangesNothing() {
        let port = FlakySpeakerOverride()
        let routes = FakeRoutes()
        routes.connected = [.bluetooth]
        let audio = RtcCallAudioSession(speakerOverride: port, routes: routes)
        audio.prepare()
        audio.didActivate()
        audio.preferSpeaker()
        audio.setSpeaker(false)
        routes.connected = []
        audio.routeChanged(.oldDeviceUnavailable)
        #expect(!audio.speakerApplied && port.asked.last == false, "the member's route stands")
        audio.didDeactivate()
        audio.callEnded()
    }

    @Test func aHeadsetLeavingAVoiceCallOrAfterVideoWasDroppedDoesNotMoveItToTheSpeaker() {
        let routes = FakeRoutes()
        routes.connected = [.bluetooth]
        let audio = RtcCallAudioSession(speakerOverride: FlakySpeakerOverride(), routes: routes)
        audio.prepare()
        audio.didActivate()
        routes.connected = []
        audio.routeChanged(.oldDeviceUnavailable)
        #expect(!audio.speakerApplied, "a voice call")
        routes.connected = [.bluetooth]
        audio.preferSpeaker()
        audio.videoDropped()
        routes.connected = []
        audio.routeChanged(.oldDeviceUnavailable)
        #expect(!audio.speakerApplied, "video dropped: the route is left as it is")
        audio.didDeactivate()
        audio.callEnded()
    }

    /// A Bluetooth device that is connected but is not the route in use yet (it is still connecting) counts as connected.
    @Test func aBluetoothDeviceNotYetTheCurrentRouteStillKeepsTheCallOffTheSpeaker() {
        let port = FlakySpeakerOverride()
        let routes = FakeRoutes()
        routes.connected = [.bluetooth]
        let audio = RtcCallAudioSession(speakerOverride: port, routes: routes)
        audio.prepare()
        audio.didActivate()
        audio.preferSpeaker()
        #expect(!audio.speakerApplied && !port.asked.contains(true))
        audio.didDeactivate()
        audio.callEnded()
    }

    /// The member's own Speaker stands when a headset leaves.
    @Test func theMembersSpeakerStandsWhenAHeadsetLeaves() {
        let port = FlakySpeakerOverride()
        let routes = FakeRoutes()
        let audio = RtcCallAudioSession(speakerOverride: port, routes: routes)
        audio.prepare()
        audio.didActivate()
        routes.connected = [.bluetooth]
        audio.setSpeaker(true)
        routes.connected = []
        audio.routeChanged(.oldDeviceUnavailable)
        #expect(audio.speakerApplied && port.asked.last == true)
        audio.didDeactivate()
        audio.callEnded()
    }

    /// What is connected is looked at again when the session activates again (AirPods connecting, the last headset leaving, during an
    /// interruption).
    @Test func theVideoDefaultIsDecidedAgainAtEachActivation() {
        let port = FlakySpeakerOverride()
        let routes = FakeRoutes()
        let audio = RtcCallAudioSession(speakerOverride: port, routes: routes)
        audio.prepare()
        audio.didActivate()
        audio.preferSpeaker()
        #expect(audio.speakerApplied)
        // AirPods connect during an interruption: they keep the audio when it comes back.
        audio.didDeactivate()
        routes.connected = [.bluetooth]
        audio.didActivate()
        #expect(!audio.speakerApplied && port.asked.last == false)
        // The last headset leaves during another one: the speaker.
        audio.didDeactivate()
        routes.connected = []
        audio.didActivate()
        #expect(audio.speakerApplied && port.asked.last == true)
        // A route the member chose is not decided again.
        audio.setSpeaker(false)
        audio.didDeactivate()
        routes.connected = []
        audio.didActivate()
        #expect(!audio.speakerApplied)
        audio.didDeactivate()
        audio.callEnded()
    }

    @Test func portsMapToRoutes() {
        let expected: [(AVAudioSession.Port, AudioRoute?)] = [
            (.builtInReceiver, .earpiece), (.builtInSpeaker, .speaker), (.headphones, .wired), (.headsetMic, .wired),
            (.usbAudio, .wired), (.bluetoothHFP, .bluetooth), (.bluetoothLE, .bluetooth), (.bluetoothA2DP, .bluetooth),
            (.carAudio, .bluetooth), (.airPlay, nil), (.builtInMic, nil),
        ]
        for (port, route) in expected { #expect(RtcCallAudioSession.route(of: port) == route, "\(port.rawValue)") }
    }
}
/// TEST ONLY. The external routes connected, as the test says.
@MainActor
final class FakeRoutes: ConnectedRoutes {
    var connected: Set<AudioRoute> = []
    func external() -> Set<AudioRoute> { connected }
}

/// TEST ONLY. A speaker override that fails while ``fails`` is set; what it was asked, in order.
@MainActor
final class FlakySpeakerOverride: SpeakerOverride {
    var fails = false
    var asked: [Bool] = []

    func override(speaker: Bool) throws {
        asked.append(speaker)
        if fails { throw CocoaError(.featureUnsupported) }
    }
}
#endif
