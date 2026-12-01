import Foundation

// swiftlint:disable line_length

// The texts of video in calls (C4), as the NEW texts table of ANDROID-PLAN §4 "Video in calls (C4)" gives them, identically, in
// `Localizable.xcstrings`; the owner approves them there. A changed text is the owner's to approve (``CallStringsTests``).
// [name] is the other member's name as the screen shows it (isolated): the full name in "is video calling", the first name in
// every other line that names the member.
extension CallStrings {
    /// The incoming video call's line ([name]: the full name).
    public static func incomingVideo(_ name: String) -> String {
        String(localized: "calls_incoming_video", defaultValue: "\(name) is video calling", bundle: .module)
    }

    public static var answerWithVideo: String { String(localized: "calls_answer_video", defaultValue: "Answer with video", bundle: .module) }
    /// An incoming video call answered without video, and the button of a video call that drops its video.
    public static var voiceOnly: String { String(localized: "calls_voice_only", defaultValue: "Voice only", bundle: .module) }
    /// The button of a voice call that asks for video.
    public static var video: String { String(localized: "calls_video", defaultValue: "Video", bundle: .module) }
    public static var camera: String { String(localized: "calls_camera", defaultValue: "Camera", bundle: .module) }
    public static var switchCamera: String { String(localized: "calls_switch_camera", defaultValue: "Switch camera", bundle: .module) }

    /// After this member asked for video ([name]: the first name).
    public static func videoAsking(_ name: String) -> String {
        String(localized: "calls_video_asking", defaultValue: "Asking \(name) to turn on video…", bundle: .module)
    }

    /// The question to this member ([name]: the first name).
    public static func videoPeerAsks(_ name: String) -> String {
        String(localized: "calls_video_peer_asks", defaultValue: "\(name) wants to turn on video.", bundle: .module)
    }

    public static var videoTurnOn: String { String(localized: "calls_video_turn_on", defaultValue: "Turn on video", bundle: .module) }
    public static var videoNotNow: String { String(localized: "calls_video_not_now", defaultValue: "Not now", bundle: .module) }

    /// The answer was no ([name]: the first name).
    public static func videoKeptVoice(_ name: String) -> String {
        String(localized: "calls_video_kept_voice", defaultValue: "\(name) kept the call voice only.", bundle: .module)
    }

    /// The other member dropped video ([name]: the first name).
    public static func videoSwitchedToVoice(_ name: String) -> String {
        String(localized: "calls_video_switched_to_voice", defaultValue: "\(name) switched to a voice call.", bundle: .module)
    }

    /// An update failed: the call is as it was.
    public static var updateFailed: String {
        String(localized: "calls_update_failed", defaultValue: "Couldn't change the call. It's still going.", bundle: .module)
    }

    public static var cameraNotAllowed: String {
        String(localized: "calls_camera_not_allowed", defaultValue: "The camera isn't allowed. This is a voice call.", bundle: .module)
    }

    /// The phone's camera failed in the call (owner-approved, word for word).
    public static var cameraStopped: String {
        String(localized: "calls_camera_stopped", defaultValue: "Your camera stopped. The call is still going.", bundle: .module)
    }

    /// Our own words before the system's camera prompt (the draft of ANDROID-PLAN 0.1.42, not a new text: "Not new" in §4 "Video in
    /// calls (C4)"), with Allow and Not now of the microphone screen.
    public static var cameraRationale: String {
        String(
            localized: "calls_camera_rationale",
            defaultValue: "To show your face in a call, VettID needs the camera. It's used only while you're in a video call.",
            bundle: .module
        )
    }

    /// Spoken for the buttons, with their state.
    public static var cameraOnSpoken: String { String(localized: "calls_cd_camera_on", defaultValue: "Camera, on", bundle: .module) }
    public static var cameraOffSpoken: String { String(localized: "calls_cd_camera_off", defaultValue: "Camera, off", bundle: .module) }
    public static var videoOffSpoken: String { String(localized: "calls_cd_video_off", defaultValue: "Video, off", bundle: .module) }
}
// swiftlint:enable line_length
