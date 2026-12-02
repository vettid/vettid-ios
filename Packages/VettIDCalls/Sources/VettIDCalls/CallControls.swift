import Foundation

// What the in-call and incoming screens offer, decided without a view so that `swift test` runs it (ANDROID-PLAN §4 "Video in calls
// (C4)" "What the member sees"; the buttons and the NEW texts).

/// A button of the in-call screen.
public enum CallControl: Equatable, Sendable {
    case mute, speaker
    /// In a voice call: asks the other member for video.
    case video
    /// In a video call: the phone's own camera on and off (no update; black frames while off).
    case camera
    case switchCamera
    /// In a video call: drops video (no consent needed).
    case voiceOnly
    case end
}

/// A button of the screen of a ringing call.
public enum IncomingControl: Equatable, Sendable {
    case decline
    /// A voice call: **Answer**. A video call: **Voice only** (the answer without the video section).
    case answer
    case answerWithVideo
}

public enum CallControls {
    /// Whether the in-call screen is the video screen: media flows and the call's media is video.
    public static func isVideoScreen(_ call: CallState.Live) -> Bool { call.phase == .active && call.media == .video }

    /// Whether the call screen is kept out of screenshots and recordings (the secure layer of IOS-PLAN §6.4 protection 3): while video
    /// is on in a call, unless the member allowed screenshots ([allowed], Settings → App). A voice call is not (owner decision a,
    /// Ground Control #21358: video only).
    public static func isCaptureProtected(_ state: CallState, allowed: Bool) -> Bool {
        if case .live(let call) = state { isVideoScreen(call) && !allowed } else { false }
    }

    /// The buttons of the in-call screen, in rows. Before media flows they are the voice call's three (Mute, End, Speaker); in an
    /// active voice call Mute, Speaker and **Video**, then End; in a video call Mute, Speaker, **Camera**, **Switch camera**,
    /// **Voice only** and End.
    /// [cameras]: without a camera there is no **Video**; **Switch camera** needs the front and the rear one.
    public static func rows(_ call: CallState.Live, cameras: CameraAvailability) -> [[CallControl]] {
        if isVideoScreen(call) {
            return [[.mute, .speaker, .camera], cameras.canSwitch ? [.switchCamera, .voiceOnly, .end] : [.voiceOnly, .end]]
        }
        if call.phase == .active { return [cameras.hasCamera ? [.mute, .speaker, .video] : [.mute, .speaker], [.end]] }
        return [[.mute, .end, .speaker]]
    }

    /// The buttons of the screen of a ringing call: a video call offers **Answer with video** and **Voice only**, with Decline.
    /// Without a camera there is no **Answer with video**.
    public static func incoming(_ call: CallState.Live, cameras: CameraAvailability) -> [IncomingControl] {
        call.media == .video && cameras.hasCamera ? [.decline, .answer, .answerWithVideo] : [.decline, .answer]
    }

    /// Whether the screen stays on: while a video call is on the screen with video active (the picture is watched, and the member
    /// touches nothing for a long while). A voice call, a ringing call, an ending and no call let the phone sleep as it does.
    public static func keepsScreenOn(_ state: CallState) -> Bool {
        if case .live(let call) = state { isVideoScreen(call) } else { false }
    }

    /// Whether **Video** can be tapped: not while an offer of either side is unanswered (the machine ignores it then).
    public static func videoEnabled(_ call: CallState.Live) -> Bool { call.videoRequest == .none }

    /// The visible text of an incoming button.
    public static func label(_ control: IncomingControl, media: CallMediaKind) -> String {
        switch control {
        case .decline: CallStrings.decline
        case .answer: media == .video ? CallStrings.voiceOnly : CallStrings.answer
        case .answerWithVideo: CallStrings.answerWithVideo
        }
    }

    /// The visible text of a button.
    public static func label(_ control: CallControl) -> String {
        switch control {
        case .mute: CallStrings.mute
        case .speaker: CallStrings.speaker
        case .video: CallStrings.video
        case .camera: CallStrings.camera
        case .switchCamera: CallStrings.switchCamera
        case .voiceOnly: CallStrings.voiceOnly
        case .end: CallStrings.hangUp
        }
    }

    /// What VoiceOver says of a button, with its state (``CallStrings/cameraOnSpoken`` "Camera, on", "Camera, off", "Video, off").
    public static func spoken(_ control: CallControl, call: CallState.Live, speaker: Bool) -> String {
        switch control {
        case .mute: call.muted ? CallStrings.mutedOn : CallStrings.mute
        case .speaker: speaker ? CallStrings.speakerOn : CallStrings.speaker
        case .video: CallStrings.videoOffSpoken
        case .camera: call.cameraOn ? CallStrings.cameraOnSpoken : CallStrings.cameraOffSpoken
        case .switchCamera: CallStrings.switchCamera
        case .voiceOnly: CallStrings.voiceOnly
        case .end: CallStrings.hangUp
        }
    }

    /// How long a transient line (a video notice, "Couldn't change the call") stays on the screen. 5 s (chosen; not in the spec).
    public static let noticeLasts: Duration = .seconds(5)
}

/// What the call screen offers of a live call on this phone, from the screen's own state: what its views are given.
public struct CallOffers: Equatable, Sendable {
    public var rows: [[CallControl]]
    public var incoming: [IncomingControl]
    /// Whether the other member's question has **Turn on video** (without a camera there is only **Not now**).
    public var canTurnOnVideo: Bool

    public init(_ call: CallState.Live, cameras: CameraAvailability) {
        rows = CallControls.rows(call, cameras: cameras)
        incoming = CallControls.incoming(call, cameras: cameras)
        canTurnOnVideo = cameras.hasCamera
    }
}

/// What the call screens do with a failure already counted, as a rule without a view.
public enum CallScreenRules {
    /// Whether "Couldn't change the call. It's still going." is shown now: when the count of failures has grown since the screen last
    /// saw it. A screen that comes up with failures already counted ([seen] nil) takes them as seen.
    public static func showsUpdateFailed(seen: Int?, now: Int) -> Bool { seen.map { now > $0 } ?? false }
}

/// The countdown of the other member's video question, drawn without a number (no new text): the share of the time still left.
public enum VideoPromptCountdown {
    /// 1 when the question arrived, 0 at [until] (the offer's `exp` minus 5 s on the vault's clock, expressed on this device's
    /// clock by the machine). [start]: when the screen first showed the question.
    public static func remaining(now: Date, start: Date, until: Date) -> Double {
        let total = until.timeIntervalSince(start)
        guard total > 0 else { return 0 }
        return min(1, max(0, until.timeIntervalSince(now) / total))
    }
}

/// Asks for the screen to stay on while a video call is on it and lets go of it the moment it is not (the app's reference-counted
/// holder, `ScreenOn` of VettIDUI, which other screens use too: given as [hold] and [release]). It asks once and lets go once for
/// each time the call state changes the answer, and ``release()`` lets go from every ending that does not go through the state (the
/// window going away).
@MainActor
public final class ScreenWakeLock {
    private let hold: @MainActor () -> Void
    private let release: @MainActor () -> Void
    public private(set) var held = false

    public init(hold: @escaping @MainActor () -> Void, release: @escaping @MainActor () -> Void) {
        self.hold = hold
        self.release = release
    }

    /// Follows [state]: held while ``CallControls/keepsScreenOn(_:)``.
    public func follow(_ state: CallState) { update(CallControls.keepsScreenOn(state)) }

    public func letGo() { update(false) }

    private func update(_ on: Bool) {
        guard on != held else { return }
        held = on
        if on { hold() } else { release() }
    }
}
