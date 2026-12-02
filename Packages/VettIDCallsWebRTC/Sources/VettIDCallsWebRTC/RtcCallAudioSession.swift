#if os(iOS)
import AVFoundation
import Foundation
import VettIDCalls
@preconcurrency import WebRTC

/// The speaker override of the session, behind a protocol so that a test can make it fail.
@MainActor
protocol SpeakerOverride {
    /// Called with the stack's session locked for configuration.
    func override(speaker: Bool) throws
}

/// The routes the phone has connected now (a headset, AirPods, another Bluetooth or a CarPlay route), behind a protocol so that a test
/// says what is connected.
@MainActor
protocol ConnectedRoutes {
    /// The external routes connected now: ``AudioRoute/wired`` and ``AudioRoute/bluetooth`` (CarPlay counts as Bluetooth).
    func external() -> Set<AudioRoute>
}

/// The real ones: what the audio session has as inputs and as the current outputs.
@MainActor
struct SessionRoutes: ConnectedRoutes {
    /// Headphones with no microphone are seen only through the current outputs (they are not among the available inputs).
    func external() -> Set<AudioRoute> {
        Set(RtcCallAudioSession.snapshot(AVAudioSession.sharedInstance()).available).intersection([.wired, .bluetooth])
    }
}

/// The real override: the stack's session's `overrideOutputAudioPort`.
@MainActor
struct RtcSpeakerOverride: SpeakerOverride {
    func override(speaker: Bool) throws {
        try RTCAudioSession.sharedInstance().overrideOutputAudioPort(speaker ? .speaker : .none)
    }
}

/// ``CallAudioSession`` on `AVAudioSession` and the stack's `RTCAudioSession`, the standard WebRTC-with-CallKit arrangement:
/// the stack does not start its audio unit by itself (`useManualAudio`), and `isAudioEnabled` is true only between the
/// activation CallKit gives (`provider(_:didActivate:)`) and the deactivation it takes back. This type never activates the
/// session: `setActive` is not called anywhere.
///
/// Configuration (spec-silent, chosen): category `playAndRecord`, mode `voiceChat` (echo cancellation, the earpiece by default),
/// and the option for Bluetooth hands-free. A Bluetooth headset, then a wired one, then the earpiece is what the system's
/// `voiceChat` routing does by itself; the speaker is used only through ``setSpeaker(_:)``.
@MainActor
public final class RtcCallAudioSession: CallAudioSession {
    public private(set) var state = AudioState()
    public var onStateChange: (@MainActor (AudioState) -> Void)?

    private let rtc = RTCAudioSession.sharedInstance()
    private var activated = false
    private var speakerWanted = false
    /// The call has video (``preferSpeaker()`` was asked, whether or not it went to the speaker) and the member has not chosen a route
    /// since: a headset leaving then moves the call to the speaker.
    private var videoDefault = false
    /// Whether the speaker override is on the session now (false before the activation, whatever was asked).
    private(set) var speakerApplied = false
    private var routeObserver: (any NSObjectProtocol)?
    private let speakerOverride: any SpeakerOverride
    private let routes: any ConnectedRoutes

    /// The stack must not start its audio unit by itself, from the first track of the first engine: so the switches are set here,
    /// before any engine exists. (The audio unit starts only when CallKit has activated the session.)
    public convenience init() { self.init(speakerOverride: RtcSpeakerOverride(), routes: SessionRoutes()) }

    init(speakerOverride: any SpeakerOverride, routes: any ConnectedRoutes = SessionRoutes()) {
        self.speakerOverride = speakerOverride
        self.routes = routes
        rtc.useManualAudio = true
        rtc.isAudioEnabled = false
    }

    /// Bluetooth hands-free (HFP). iOS 26 renamed `allowBluetooth` to `allowBluetoothHFP`, with the same value (4); the raw
    /// value serves the iOS 17 floor and the new name alike without a deprecation warning.
    static let categoryOptions = AVAudioSession.CategoryOptions(rawValue: 0x4)

    public func prepare() {
        rtc.useManualAudio = true
        // The audio unit stays stopped until CallKit activates the session.
        if !activated { rtc.isAudioEnabled = false }
        rtc.lockForConfiguration()
        defer { rtc.unlockForConfiguration() }
        try? rtc.setCategory(.playAndRecord, mode: .voiceChat, options: Self.categoryOptions)
    }

    public func didActivate() {
        activated = true
        rtc.audioSessionDidActivate(AVAudioSession.sharedInstance())
        rtc.isAudioEnabled = true
        // What is connected may have changed during an interruption (AirPods connecting, the last headset leaving): the video default
        // is decided again.
        if videoDefault { speakerWanted = routes.external().isEmpty }
        applySpeaker()
        observeRoutes()
        refresh()
    }

    public func didDeactivate() {
        // Once: the coordinator's own reset (a stop) and CallKit's later `didDeactivate` are both calls of this.
        guard activated else { return }
        activated = false
        // The speaker request stays (an interruption must not lose it): it is applied again at the next activation.
        speakerApplied = false
        rtc.isAudioEnabled = false
        rtc.audioSessionDidDeactivate(AVAudioSession.sharedInstance())
        if let o = routeObserver { NotificationCenter.default.removeObserver(o) }
        routeObserver = nil
        publish(AudioState())
    }

    /// A video call is on the speaker unless a headset or another external route is connected (then it keeps the audio).
    public func preferSpeaker() {
        videoDefault = true
        guard routes.external().isEmpty else { return }
        request(speaker: true)
    }

    public func videoDropped() { videoDefault = false }

    public func callEnded() {
        videoDefault = false
        speakerWanted = false
        speakerApplied = false
    }

    /// The member's choice: it ends the video default's say over the route.
    public func setSpeaker(_ on: Bool) {
        videoDefault = false
        request(speaker: on)
    }

    private func request(speaker on: Bool) {
        speakerWanted = on
        guard activated else { return }
        applySpeaker()
        refresh()
    }

    private func applySpeaker() {
        rtc.lockForConfiguration()
        defer { rtc.unlockForConfiguration() }
        do {
            try speakerOverride.override(speaker: speakerWanted)
            speakerApplied = speakerWanted
        } catch {
            // Not applied: what the session has stays what ``speakerApplied`` says.
        }
    }

    private func observeRoutes() {
        guard routeObserver == nil else { return }
        routeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            MainActor.assumeIsolated { self?.routeChanged(raw.flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))) }
        }
    }

    /// A headset that is plugged in or goes away changes the route (as on Android). The member's own Speaker choice stands.
    /// The last headset, Bluetooth or CarPlay route leaving a video call whose route the member has not chosen moves it to the speaker
    /// (what is connected decides, not the route in use: a Bluetooth headset still connecting counts as connected).
    func routeChanged(_ reason: AVAudioSession.RouteChangeReason?) {
        guard activated else { return }
        if reason == .newDeviceAvailable { speakerWanted = false }
        // The member's own speaker stands whatever leaves; only the video default (not chosen over by the member) moves to it.
        let moveToSpeaker = reason == .oldDeviceUnavailable && videoDefault && routes.external().isEmpty
        if moveToSpeaker { speakerWanted = true }
        // The system may have dropped the override with the route (not our own override's notification): applied again if the
        // member still wants the speaker; a move to the speaker is asked of the session itself, whatever route it reports now.
        let dropped = reason != .override && AVAudioSession.sharedInstance().currentRoute.outputs.first?.portType != .builtInSpeaker
        if speakerWanted, moveToSpeaker || dropped { applySpeaker() } else { speakerApplied = speakerWanted }
        refresh()
    }

    private func refresh() { publish(Self.snapshot(AVAudioSession.sharedInstance())) }

    private func publish(_ s: AudioState) {
        guard s != state else { return }
        state = s
        onStateChange?(s)
    }

    // MARK: ports to routes

    static func route(of port: AVAudioSession.Port) -> AudioRoute? {
        switch port {
        case .builtInReceiver: .earpiece
        case .builtInSpeaker: .speaker
        case .headphones, .headsetMic, .usbAudio: .wired
        case .bluetoothHFP, .bluetoothLE, .bluetoothA2DP, .carAudio: .bluetooth
        default: nil
        }
    }

    /// The route in use (the first output) and the routes there are: the earpiece and the speaker always, a headset when its
    /// input or output is there.
    static func snapshot(_ session: AVAudioSession) -> AudioState {
        let current = session.currentRoute.outputs.first.flatMap { route(of: $0.portType) }
        var found: Set<AudioRoute> = [.earpiece, .speaker]
        for port in (session.availableInputs ?? []).map(\.portType) + session.currentRoute.outputs.map(\.portType) {
            if let r = route(of: port) { found.insert(r) }
        }
        return AudioState(route: current, available: found.sorted { $0.rawValue < $1.rawValue })
    }
}
#endif
