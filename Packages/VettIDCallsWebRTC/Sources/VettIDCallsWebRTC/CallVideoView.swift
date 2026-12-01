#if os(iOS)
import UIKit
@preconcurrency import WebRTC

/// The view a call's video picture is drawn on: the stack's own Metal renderer (`RTCMTLVideoView`), which the call screens (in
/// `VettIDCallsUI`, which does not link the media stack) take as a plain `UIView` and hand to the engine through
/// `MediaEngine.setVideoSurface(_:side:)` (ANDROID-PLAN §4 "Video in calls (C4)" "What the member sees").
public enum CallVideoView {
    /// A new view, filling its frame with the picture (the picture is cropped, not stretched).
    @MainActor
    public static func make() -> UIView {
        let view = RTCMTLVideoView(frame: .zero)
        view.videoContentMode = .scaleAspectFill
        view.backgroundColor = .black
        return view
    }
}
#endif
