import SwiftUI
import Testing
import UIKit
import VettIDCalls
import VettIDCallsUI
import VettIDUI

/// The call screen's video views, in the app host (the screen is on the secure layer while video is on, and that layer's own hosting is
/// laid out only in a window of a scene): the remote picture and the self-view are handed to the engine, the self-view
/// only while the camera is on.
@MainActor
@Suite(.serialized) struct CallScreenSurfacesTests {
    @MainActor final class Surfaces {
        var made = 0
        var set: [VideoSide] = []
        var actions: CallActions {
            var a = CallActions()
            a.onSurface = { _, side in self.set.append(side) }
            return a
        }
    }

    func show(_ call: CallState.Live, _ surfaces: Surfaces) throws -> UIWindow {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.windowLevel = .alert + 10
        let screen = CallScreen(
            CallUiState(call: .live(call), name: "Ada Lovelace", firstName: "Ada"), actions: surfaces.actions,
            videoView: {
                surfaces.made += 1
                return UIView()
            }
        )
        window.rootViewController = UIHostingController(rootView: screen.vettIDTheme(.dark))
        window.isHidden = false
        window.makeKeyAndVisible()
        return window
    }

    /// The screen is laid out on the next turns of the run loop: waits for [done], at most five seconds.
    func settle(_ done: () -> Bool) async {
        for _ in 0..<50 where !done() { try? await Task.sleep(for: .milliseconds(100)) }
    }

    func live(cameraOn: Bool, media: CallMediaKind = .video) -> CallState.Live {
        CallState.Live(connectionId: "c1", direction: .outgoing, phase: .active, activeSince: Date(), media: media, cameraOn: cameraOn)
    }

    @Test func theRemotePictureAndTheSelfViewAreHandedToTheEngineWhileTheCameraIsOn() async throws {
        let on = Surfaces()
        let w = try show(live(cameraOn: true), on)
        await settle { on.made >= 2 }
        // (The first layout of a screen that starts as a video call makes the views twice; turning video on in a call makes them once,
        // which SecureLayerProbeTests checks.)
        #expect(on.made >= 2 && Set(on.set) == [.remote, .local])
        w.isHidden = true
        let off = Surfaces()
        let w2 = try show(live(cameraOn: false), off)
        await settle { !off.set.isEmpty }
        try await Task.sleep(for: .milliseconds(500))
        #expect(Set(off.set) == [.remote], "the self-view is only there while the camera is on")
        w2.isHidden = true
    }
}
