#if os(iOS)
import MetalKit
import SwiftUI
import Testing
import UIKit
import VettIDCalls
import VettIDCallsUI
import VettIDUI

/// A probe, not a regression test: shows a SwiftUI colour and a Metal view on the secure layer, switches the layer on, off and on
/// again without making the views again, and writes the phase to a file so that a script can take `xcrun simctl io booted
/// screenshot` pictures of each. Runs only with `TEST_RUNNER_VETTID_TEST_SECURE_PROBE=<file>` (the file takes the phase names).
/// A script takes the pictures while the test runs: it polls the file, and runs `xcrun simctl io booted screenshot` a few seconds after
/// each phase name. (On the simulator the capture is the whole framebuffer and still shows the secure layer's content: the layer is only
/// proved on a phone.)
final class ProbeModel: ObservableObject {
    @Published var secure = true
}

struct ProbeContent: View {
    @ObservedObject var model: ProbeModel

    var body: some View {
        SecureContainer(isSecure: model.secure, keepsContent: true) {
            ZStack {
                Color.red
                ProbeMetalSquare().frame(width: 200, height: 200)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// A Metal view cleared to green each frame, as the stack's renderer draws its pictures.
struct ProbeMetalSquare: UIViewRepresentable {
    final class Coordinator: NSObject, MTKViewDelegate {
        let queue = MTLCreateSystemDefaultDevice()?.makeCommandQueue()

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

        func draw(in view: MTKView) {
            guard let pass = view.currentRenderPassDescriptor, let drawable = view.currentDrawable,
                  let buffer = queue?.makeCommandBuffer(),
                  let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) else { return }
            encoder.endEncoding()
            buffer.present(drawable)
            buffer.commit()
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> MTKView {
        let v = MTKView(frame: .zero, device: MTLCreateSystemDefaultDevice())
        v.clearColor = MTLClearColor(red: 0, green: 1, blue: 0, alpha: 1)
        v.delegate = context.coordinator
        return v
    }

    func updateUIView(_ view: MTKView, context: Context) {}
}

@MainActor
@Suite struct SecureLayerProbeTests {
    @Test func thePhasesForTheScreenshots() async throws {
        guard let path = ProcessInfo.processInfo.environment["VETTID_TEST_SECURE_PROBE"], !path.isEmpty else { return }
        func phase(_ name: String) { try? name.write(toFile: path, atomically: true, encoding: .utf8) }
        let model = ProbeModel()
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.windowLevel = .alert + 10
        window.rootViewController = UIHostingController(rootView: ProbeContent(model: model))
        window.isHidden = false
        window.makeKeyAndVisible()
        phase("secure-1")
        try await Task.sleep(for: .seconds(6))
        model.secure = false
        phase("open")
        try await Task.sleep(for: .seconds(6))
        model.secure = true
        phase("secure-2")
        try await Task.sleep(for: .seconds(6))
        phase("done")
        window.isHidden = true
        #expect(SecureLayer.isAvailable)
    }

    /// The call screen itself: a voice call, then video turned on (the secure layer comes on, the video views are made once), then voice
    /// again.
    @Test func theCallScreenAsVideoIsTurnedOnAndOff() async throws {
        guard let path = ProcessInfo.processInfo.environment["VETTID_TEST_SECURE_PROBE"], !path.isEmpty else { return }
        func phase(_ name: String) { try? name.write(toFile: path, atomically: true, encoding: .utf8) }
        let model = ProbeCallModel()
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.windowLevel = .alert + 10
        window.rootViewController = UIHostingController(rootView: ProbeCallContent(model: model))
        window.isHidden = false
        window.makeKeyAndVisible()
        phase("call-voice")
        try await Task.sleep(for: .seconds(6))
        model.media = .video
        phase("call-video")
        try await Task.sleep(for: .seconds(6))
        model.media = .audio
        phase("call-voice-again")
        try await Task.sleep(for: .seconds(6))
        phase("call-done")
        window.isHidden = true
        #expect(model.made == 2, "one remote view and one self-view, made once while video was on")
    }
}

final class ProbeCallModel: ObservableObject {
    @Published var media = CallMediaKind.audio
    var made = 0
}

struct ProbeCallContent: View {
    @ObservedObject var model: ProbeCallModel

    var body: some View {
        let call = CallState.Live(
            connectionId: "c1", direction: .outgoing, phase: .active, activeSince: Date().addingTimeInterval(-252),
            media: model.media
        )
        CallScreen(
            CallUiState(call: .live(call), name: "Ada Lovelace", firstName: "Ada", speaker: false, canSpeaker: true),
            actions: CallActions(),
            videoView: {
                model.made += 1
                let v = UIView()
                v.backgroundColor = model.made == 1 ? .systemTeal : .systemOrange
                return v
            }
        )
        .vettIDTheme(.dark)
    }
}
#endif
