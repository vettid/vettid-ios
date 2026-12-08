#if os(iOS)
import SwiftUI
import UIKit
import VettIDCalls
import VettIDData
import VettIDUI

/// What a window of the calls shows: the call screen when there is one, and the microphone gate's dialogs over it (or over
/// nothing, when a Call button asked for the microphone before any call).
public struct CallsContent: View {
    let host: CallsHost
    /// Makes the view a video picture is drawn on (the app gives the media stack's renderer); nil: no picture is drawn.
    let videoView: (@MainActor () -> UIView)?
    /// Whether a notice may be spoken now (not while the app lock covers the call).
    let announce: @MainActor () -> Bool
    /// Settings → App → Allow screenshots: the call screen's secure layer (while video is on) follows it as the other private screens do.
    let screenshots: ScreenshotAllowance?

    public init(
        host: CallsHost, videoView: (@MainActor () -> UIView)? = nil, announce: @escaping @MainActor () -> Bool = { true },
        screenshots: ScreenshotAllowance? = nil
    ) {
        self.host = host
        self.videoView = videoView
        self.announce = announce
        self.screenshots = screenshots
    }

    public var body: some View {
        let state = host.uiState
        ZStack {
            if state.showsScreen {
                CallScreen(state, actions: Self.actions(host), videoView: videoView, announce: announce)
                    .modifier(AllowanceEnvironment(allowance: screenshots))
            } else {
                Color.clear
            }
        }
        .modifier(MicrophoneDialogs(host: host))
        .modifier(CameraDialog(host: host))
    }

    /// What the screen asks of the calls.
    static func actions(_ host: CallsHost) -> CallActions {
        var a = CallActions(
            onAnswer: { host.answer() }, onDecline: { host.decline() }, onHangUp: { host.hangUp() },
            onMute: { host.toggleMute() }, onSpeaker: { host.toggleSpeaker() }, onDismiss: { host.dismiss() }
        )
        a.onAnswerWithVideo = { host.answerWithVideo() }
        a.onVideo = { host.requestVideo() }
        a.onVoiceOnly = { host.dropVideo() }
        a.onCamera = { host.setCamera($0) }
        a.onSwitchCamera = { host.switchCamera() }
        a.onAcceptVideo = { host.acceptVideo() }
        a.onDeclineVideo = { host.declineVideo() }
        a.onClearNotice = { host.clearVideoNotice() }
        a.onSurface = { host.setVideoSurface($0, side: $1) }
        a.onSurfaceGone = { host.releaseVideoSurface($0, side: $1) }
        return a
    }
}

/// The microphone gate: our own explanation before the system's prompt, and where to change a refusal (iOS asks only once).
/// Mirrors vettid-android `MicrophonePrompt`; the texts and the state are the controller's (``MicrophoneScreen``).
struct MicrophoneDialogs: ViewModifier {
    let host: CallsHost

    func body(content: Content) -> some View {
        let screen = host.microphoneScreen
        let explain: Bool = { if case .explain? = screen?.prompt { true } else { false } }()
        let blocked: Bool = { if case .blocked? = screen?.prompt { true } else { false } }()
        content
            .confirmDialog(
                isPresented: Binding(get: { explain }, set: { if !$0 { host.closeMicrophonePrompt() } }),
                title: screen?.title ?? "", message: screen?.body ?? "", confirmLabel: screen?.primaryButton ?? "",
                dismissLabel: screen?.secondaryButton, onConfirm: { host.allowMicrophone() }
            )
            .confirmDialog(
                isPresented: Binding(get: { blocked }, set: { if !$0 { host.closeMicrophonePrompt() } }),
                title: screen?.title ?? "", message: screen?.body ?? "", confirmLabel: screen?.primaryButton ?? "",
                dismissLabel: screen?.secondaryButton,
                onConfirm: {
                    host.closeMicrophonePrompt()
                    if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                }
            )
    }
}

/// The member's "Allow screenshots" for the screens under it, when there is one (the calls' window is a root of its own).
struct AllowanceEnvironment: ViewModifier {
    let allowance: ScreenshotAllowance?

    func body(content: Content) -> some View {
        if let allowance { content.environment(allowance) } else { content }
    }
}

/// (C4) Our own words before the system's camera prompt (the rationale of 0.1.42), with the microphone screen's buttons: **Allow**
/// goes on to the system's prompt, **Not now** leaves a voice call. Shown only when the camera was never asked.
struct CameraDialog: ViewModifier {
    let host: CallsHost

    func body(content: Content) -> some View {
        content.confirmDialog(
            isPresented: Binding(get: { host.cameraPrompt }, set: { if !$0 { host.refuseCamera() } }),
            title: "", message: CallStrings.cameraRationale, confirmLabel: CallStrings.microphoneAllow,
            dismissLabel: CallStrings.microphoneNotNow, onConfirm: { host.allowCamera() }
        )
    }
}

/// Keeps the screen on while a video call is on it (``CallControls/keepsScreenOn(_:)``), through the app's own holder (`ScreenOn`, which
/// the vault, update, transfer, unlock and recovery screens share: the screen sleeps again only when none of them asks). It follows
/// the call's state itself, so every ending (a hang-up, the other member's, a lock, a failure) lets go with the call; the view going
/// away does too.
struct CallsScreenOn: ViewModifier {
    let state: CallState
    @State private var wake = ScreenWakeLock(hold: { ScreenOn.hold() }, release: { ScreenOn.release() })

    func body(content: Content) -> some View {
        content
            .onChange(of: CallControls.keepsScreenOn(state), initial: true) { _, _ in wake.follow(state) }
            .onDisappear { wake.letGo() }
    }
}

/// The calls' own window, above everything the app shows (sheets, full-screen covers and alerts included) and below the app
/// lock's and the privacy shield's: a call keeps only its own screen up over the covered shell (IOS-PLAN §6.6), and a sheet
/// the member had open under it does not hide an incoming call. The app lock is a UI gate only and ends no call (vettid-android):
/// its window covers this one, and the call goes on.
@MainActor
public final class CallsWindow {
    private static var installed: [ObjectIdentifier: CallsWindow] = [:]
    public static let level = UIWindow.Level.alert

    public let window: UIWindow
    private let controller = UIHostingController(rootView: AnyView(EmptyView()))
    private var built = false

    public static func install(on scene: UIWindowScene) -> CallsWindow {
        let id = ObjectIdentifier(scene)
        if let w = installed[id] { return w }
        let w = CallsWindow(scene)
        installed[id] = w
        return w
    }

    private init(_ scene: UIWindowScene) {
        window = UIWindow(windowScene: scene)
        window.windowLevel = Self.level
        window.rootViewController = controller
        controller.view.backgroundColor = .clear
        // Nothing of the app under the call (or the microphone dialog) is read by VoiceOver while it shows.
        controller.view.accessibilityViewIsModal = true
        window.backgroundColor = .clear
        window.isHidden = true
        window.accessibilityIdentifier = "calls_window"
    }

    public var isShown: Bool { !window.isHidden }

    public func show(_ view: AnyView, rebuild: Bool) {
        if !built || rebuild {
            controller.rootView = view
            built = true
        }
        guard window.isHidden else { return }
        // No text field of the app keeps the keyboard: it would sit over the call screen, typing into a field it covers (a PIN or a
        // password under the owner check included). Only the app's own windows are asked.
        Self.resignKeyboard(of: window.windowScene)
        window.isHidden = false
        UIAccessibility.post(notification: .screenChanged, argument: nil)
    }

    /// The first responder of the app's windows lets go (a secure field too: the call screen covers it).
    public static func resignKeyboard(of scene: UIWindowScene?) {
        for w in scene?.windows ?? [] where w.windowLevel < level { firstResponder(in: w)?.resignFirstResponder() }
    }

    private static func firstResponder(in view: UIView) -> UIView? {
        if view.isFirstResponder { return view }
        for sub in view.subviews { if let found = firstResponder(in: sub) { return found } }
        return nil
    }

    /// While the app lock covers the app VoiceOver does not read the call screen either (as the shell under the lock is not read).
    public func hideFromAccessibility(_ hidden: Bool) { controller.view.accessibilityElementsHidden = hidden }

    /// Whether VoiceOver may be told something from the call screen: not while the app lock covers it.
    public var mayAnnounce: Bool { !controller.view.accessibilityElementsHidden }

    public func hide() {
        guard !window.isHidden else { return }
        window.isHidden = true
        UIAccessibility.post(notification: .screenChanged, argument: nil)
    }
}

extension View {
    /// Presents the calls' window (the call screen, the microphone dialogs) over the app while [host] has anything to show.
    /// [hiddenFromAccessibility]: the app lock covers the app (its window is over this one): VoiceOver reads only the lock.
    /// [videoView]: makes the view a video picture is drawn on (C4).
    public func callsWindow(
        _ host: CallsHost, themeMode: ThemeMode, hiddenFromAccessibility: Bool = false, videoView: (@MainActor () -> UIView)? = nil,
        screenshots: ScreenshotAllowance? = nil
    ) -> some View {
        modifier(
            CallsWindowModifier(
                host: host, themeMode: themeMode, hidden: hiddenFromAccessibility, videoView: videoView, screenshots: screenshots
            )
        )
    }
}

private struct CallsWindowModifier: ViewModifier {
    let host: CallsHost
    let themeMode: ThemeMode
    let hidden: Bool
    let videoView: (@MainActor () -> UIView)?
    let screenshots: ScreenshotAllowance?
    @State private var scene: UIWindowScene?
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        // Read in the body: the window follows the calls' state.
        let shown = host.screenShown
        content
            .modifier(CallsScreenOn(state: host.uiState.call))
            .background(SceneProbe { scene = $0 }.frame(width: 0, height: 0))
            .onChange(of: shown, initial: true) { _, _ in update() }
            .onChange(of: scene) { _, _ in update() }
            .onChange(of: themeMode) { _, _ in update(rebuild: true) }
            .onChange(of: hidden, initial: true) { _, _ in update() }
            // (C4) iOS gives a camera to the foreground app alone: in the background a video call's camera stops and sends black frames,
            // and starts again on return if it was on (IOS-PLAN §4 "Calls" (C4), difference 3). Inactive (Control Center, a prompt, the
            // app switcher) is not the background: the camera goes on (chosen; not in the spec).
            .onChange(of: scenePhase, initial: true) { _, phase in
                host.setAppActive(CallsScenePhase.cameraMayRun(phase))
            }
    }

    private func update(rebuild: Bool = false) {
        guard let scene else { return }
        let w = CallsWindow.install(on: scene)
        w.hideFromAccessibility(hidden)
        if host.screenShown {
            w.show(
                AnyView(
                    CallsContent(
                        host: host, videoView: videoView, announce: { [weak w] in w?.mayAnnounce ?? false }, screenshots: screenshots
                    )
                        .vettIDTheme(themeMode)
                ),
                rebuild: rebuild
            )
        } else {
            w.hide()
        }
    }
}

/// Finds the window scene of the view it sits in.
private struct SceneProbe: UIViewRepresentable {
    let found: @MainActor (UIWindowScene) -> Void

    final class Probe: UIView {
        var found: (@MainActor (UIWindowScene) -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if let scene = window?.windowScene { found?(scene) }
        }
    }

    func makeUIView(context: Context) -> Probe {
        let v = Probe()
        v.found = found
        return v
    }

    func updateUIView(_ view: Probe, context: Context) { view.found = found }
}
#endif
