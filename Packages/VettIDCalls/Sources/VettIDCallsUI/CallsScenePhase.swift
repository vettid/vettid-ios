#if os(iOS)
import SwiftUI

/// What the calls do with the scene's phase (IOS-PLAN §4 "Calls" (C4), difference 3).
enum CallsScenePhase {
    /// Whether a video call's camera may run: only the background stops it (iOS gives a camera to the foreground app alone). Inactive
    /// (Control Center, a prompt, the app switcher) keeps it (chosen; not in the spec).
    static func cameraMayRun(_ phase: ScenePhase) -> Bool { phase != .background }
}
#endif
