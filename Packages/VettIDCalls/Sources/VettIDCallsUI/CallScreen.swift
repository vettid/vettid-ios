#if os(iOS)
import SwiftUI
import UIKit
import VettIDCalls
import VettIDData
import VettIDUI

/// What the call screen can do (vettid-android `CallActions`).
public struct CallActions {
    public var onAnswer: @MainActor () -> Void
    public var onDecline: @MainActor () -> Void
    public var onHangUp: @MainActor () -> Void
    public var onMute: @MainActor () -> Void
    public var onSpeaker: @MainActor () -> Void
    public var onDismiss: @MainActor () -> Void
    /// (C4) **Answer with video**, **Video** (asks the other member), **Voice only** (drops video), **Camera**, **Switch camera**,
    /// the other member's question (**Turn on video**, **Not now**), and the screen's notice having been shown.
    public var onAnswerWithVideo: @MainActor () -> Void = {}
    public var onVideo: @MainActor () -> Void = {}
    public var onVoiceOnly: @MainActor () -> Void = {}
    public var onCamera: @MainActor (Bool) -> Void = { _ in }
    public var onSwitchCamera: @MainActor () -> Void = {}
    public var onAcceptVideo: @MainActor () -> Void = {}
    public var onDeclineVideo: @MainActor () -> Void = {}
    public var onClearNotice: @MainActor () -> Void = {}
    /// (C4) A picture's view came on the screen (to be handed to the media engine), and left it.
    public var onSurface: @MainActor (AnyObject, VideoSide) -> Void = { _, _ in }
    public var onSurfaceGone: @MainActor (AnyObject, VideoSide) -> Void = { _, _ in }

    public init(
        onAnswer: @escaping @MainActor () -> Void = {}, onDecline: @escaping @MainActor () -> Void = {},
        onHangUp: @escaping @MainActor () -> Void = {}, onMute: @escaping @MainActor () -> Void = {},
        onSpeaker: @escaping @MainActor () -> Void = {}, onDismiss: @escaping @MainActor () -> Void = {}
    ) {
        self.onAnswer = onAnswer
        self.onDecline = onDecline
        self.onHangUp = onHangUp
        self.onMute = onMute
        self.onSpeaker = onSpeaker
        self.onDismiss = onDismiss
    }
}

/// The call, full screen: who, what is happening, and what can be done about it. Mirrors vettid-android `CallScreen`. The other
/// member's name shows only here, in VettID's own screens (CallKit's screen says "VettID call"). In a video call (C4) the other
/// member's picture fills the screen and the phone's own camera is a small self-view while the camera is on.
public struct CallScreen: View {
    @Environment(\.vettIDColors) private var colors
    @Environment(ScreenshotAllowance.self) private var allowance: ScreenshotAllowance?
    let state: CallUiState
    let actions: CallActions
    let now: @MainActor () -> Date
    /// Makes a view the media stack draws a video picture on (the app gives the stack's own renderer); nil: no picture is drawn.
    let videoView: (@MainActor () -> UIView)?
    /// Whether a notice may be spoken now: not while the app lock covers the call and VoiceOver reads only the lock.
    let announce: @MainActor () -> Bool

    public init(
        _ state: CallUiState, actions: CallActions, now: @escaping @MainActor () -> Date = { Date() },
        videoView: (@MainActor () -> UIView)? = nil, announce: @escaping @MainActor () -> Bool = { true }
    ) {
        self.state = state
        self.actions = actions
        self.now = now
        self.videoView = videoView
        self.announce = announce
    }

    /// The width the self-view takes at the top right: the texts of the video screen leave it free, so that it never covers them.
    private var selfViewInset: CGFloat {
        if let call = videoCall, call.cameraOn { SelfView.width + Spacing.l } else { 0 }
    }

    private var videoCall: CallState.Live? {
        if case .live(let call) = state.call, CallControls.isVideoScreen(call) { call } else { nil }
    }

    /// While video is on the whole screen (the pictures, the self-view, the names and buttons) is on the secure layer that keeps it out of
    /// screenshots and recordings, as the other private screens are, unless the member allowed screenshots (IOS-PLAN §6.4 protection 3;
    /// owner decision a, Ground Control #21358). The layer is switched on and off with the call's media; its content (the video views)
    /// is not made again.
    public var body: some View {
        // The layer's own hosting has no safe area: the screen is given the insets of this one, and grown over them (read inside the
        // safe area, where the insets are reported).
        GeometryReader { geo in
            let inset = geo.safeAreaInsets
            SecureContainer(
                isSecure: CallControls.isCaptureProtected(state.call, allowed: allowance?.allowed ?? false), keepsContent: true
            ) {
                screen(inset)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(videoCall != nil ? Color.black : colors.background.color)
            }
            .frame(width: geo.size.width + inset.leading + inset.trailing, height: geo.size.height + inset.top + inset.bottom)
            .offset(x: -inset.leading, y: -inset.top)
        }
        .background((videoCall != nil ? Color.black : colors.background.color).ignoresSafeArea())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("call_screen")
    }

    /// [inset]: the safe area, which the texts and buttons keep clear of while the picture fills the screen.
    @ViewBuilder private func screen(_ inset: EdgeInsets) -> some View {
        let video = videoCall
        let onVideo = video != nil
        let ink = onVideo ? Color.white : colors.onSurface.color
        ZStack {
            if let video {
                VideoBackdrop(make: videoView, actions: actions)
                SelfView(call: video, make: videoView, actions: actions).padding(inset)
            }
            VStack(spacing: 0) {
                if !onVideo {
                    Spacer().frame(height: Spacing.xxxl)
                    InitialTile(state.tileName, size: 96)
                    Spacer().frame(height: Spacing.l)
                }
                Text(state.shownName)
                    .vettIDFont(onVideo ? .titleLarge : .headlineMedium)
                    .foregroundStyle(ink)
                    .multilineTextAlignment(.center)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.trailing, selfViewInset)
                    .accessibilityIdentifier("call_name")
                Spacer().frame(height: Spacing.s)
                switch state.call {
                case .live(let call):
                    LiveCall(
                        call: call, state: state, actions: actions, now: now, onVideo: onVideo, inset: selfViewInset, announce: announce
                    )
                case .ended(let call): EndedCall(call: call, state: state, onDismiss: actions.onDismiss)
                case .idle: Spacer()
                }
            }
            .padding(.horizontal, Spacing.xl)
            .padding(.vertical, Spacing.xxl)
            .padding(inset)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// The other member's picture, over the whole screen, with a scrim under the texts and the buttons.
private struct VideoBackdrop: View {
    let make: (@MainActor () -> UIView)?
    let actions: CallActions

    var body: some View {
        ZStack {
            Color.black
            if let make {
                VideoSurface(make: make, side: .remote, onSurface: actions.onSurface, onGone: actions.onSurfaceGone)
            }
            LinearGradient(
                colors: [Color.black.opacity(0.55), .clear, .clear, Color.black.opacity(0.65)], startPoint: .top, endPoint: .bottom
            )
        }
        .ignoresSafeArea()
        .accessibilityHidden(true)
        .accessibilityIdentifier("call_remote_video")
    }
}

/// The phone's own camera, small in a corner, only while the camera is on; the front camera is mirrored, the rear one is not
/// (ANDROID-PLAN §4 "Video in calls (C4)": chosen; not in the spec).
private struct SelfView: View {
    static let width: CGFloat = 108
    let call: CallState.Live
    let make: (@MainActor () -> UIView)?
    let actions: CallActions

    var body: some View {
        if call.cameraOn {
            VStack {
                HStack {
                    Spacer()
                    Group {
                        if let make {
                            VideoSurface(make: make, side: .local, onSurface: actions.onSurface, onGone: actions.onSurfaceGone)
                        } else {
                            Color.black
                        }
                    }
                    .scaleEffect(x: call.camera == .front ? -1 : 1, y: 1)
                    .frame(width: Self.width, height: 144)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.white.opacity(0.6), lineWidth: 1))
                    .accessibilityHidden(true)
                    .accessibilityIdentifier("call_self_view")
                }
                Spacer()
            }
            .padding(.top, Spacing.xxxl)
            .padding(.trailing, Spacing.l)
        }
    }
}

private struct LiveCall: View {
    @Environment(\.vettIDColors) private var colors
    let call: CallState.Live
    let state: CallUiState
    let actions: CallActions
    let now: @MainActor () -> Date
    /// The video screen: text over the picture.
    let onVideo: Bool
    /// What the top lines leave free at the right for the self-view.
    let inset: CGFloat
    let announce: @MainActor () -> Bool
    /// The transient line (a video notice, a failed change) and the number of failures already seen.
    @State private var line: Line?
    @State private var seenFailures: Int?
    @State private var lines = 0

    struct Line: Equatable {
        let text: String
        let token: Int
    }

    private var ink: Color { onVideo ? .white : colors.onSurfaceVariant.color }

    var body: some View {
        let name = state.shownFirstName
        let phaseLine = CallTexts.phase(call.phase, reconnecting: call.reconnecting, name: state.shownName, media: call.media)
        VStack(spacing: 0) {
            Group {
                if let phaseLine {
                    // What is happening is read out when it changes (calling, ringing, connecting, reconnecting).
                    Text(phaseLine)
                        .accessibilityAddTraits(.updatesFrequently)
                        .accessibilityIdentifier("call_status")
                } else {
                    // The ticking time is not announced (it would speak every second): read as "Call time ..." when reached.
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        let clock = CallElapsed.text(since: call.activeSince, now: now())
                        Text(clock)
                            .monospacedDigit()
                            .accessibilityLabel(CallStrings.durationSpoken(clock))
                            .accessibilityIdentifier("call_status")
                    }
                }
            }
            .vettIDFont(.titleMedium)
            .foregroundStyle(ink)
            .multilineTextAlignment(.center)
            if call.phase == .active {
                Spacer().frame(height: Spacing.l)
                HStack(spacing: Spacing.s) {
                    VettIDSymbol.lock.image.scaledIcon(size: 18, weight: .regular)
                        .foregroundStyle(onVideo ? Color.white : colors.primary.color).accessibilityHidden(true)
                    Text(CallStrings.encryption(state.shownName)).vettIDFont(.bodyMedium).foregroundStyle(ink)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("call_encryption")
            }
            if call.videoRequest == .asking {
                Spacer().frame(height: Spacing.m)
                Text(CallStrings.videoAsking(name))
                    .vettIDFont(.bodyMedium).foregroundStyle(ink).multilineTextAlignment(.center)
                    .accessibilityAddTraits(.updatesFrequently)
                    .accessibilityIdentifier("call_video_asking")
            }
            if let line {
                Spacer().frame(height: Spacing.m)
                CallNoticeLine(text: line.text)
            }
        }
        .padding(.trailing, inset)
        Spacer()
        if case .peerAsks(let until) = call.videoRequest {
            let canTurnOn = CallOffers(call, cameras: state.cameras).canTurnOnVideo
            VideoPrompt(
                name: name, until: until, now: now, onAccept: canTurnOn ? actions.onAcceptVideo : nil, onDecline: actions.onDeclineVideo
            )
            Spacer().frame(height: Spacing.l)
        }
        if call.phase == .incoming {
            IncomingButtons(call: call, cameras: state.cameras, actions: actions)
        } else {
            ActiveButtons(call: call, state: state, actions: actions, onVideo: onVideo)
        }
        Color.clear.frame(height: 0)
            .onChange(of: call.videoNotice, initial: true) { _, notice in
                guard let notice else { return }
                show(CallTexts.notice(notice.kind, firstName: name))
                // Shown here, so the machine's copy is not shown twice.
                actions.onClearNotice()
            }
            .onChange(of: call.updateFailures, initial: true) { _, failures in
                // A failure that was already there when the screen came up is not news.
                if CallScreenRules.showsUpdateFailed(seen: seenFailures, now: failures) { show(CallStrings.updateFailed) }
                seenFailures = failures
            }
            .task(id: line?.token) {
                guard line != nil else { return }
                try? await Task.sleep(for: CallControls.noticeLasts)
                if !Task.isCancelled { line = nil }
            }
    }

    private func show(_ text: String) {
        lines += 1
        line = Line(text: text, token: lines)
        if announce() { UIAccessibility.post(notification: .announcement, argument: text) }
    }
}

private struct IncomingButtons: View {
    let call: CallState.Live
    let cameras: CameraAvailability
    let actions: CallActions
    /// An answer was just tapped: the answers wait a moment (one answer per call), so that a second tap is not a second answer. The
    /// microphone's own screen may have stopped the first, so they come back.
    @State private var answered = false

    private func answer(_ action: @MainActor @escaping () -> Void) -> @MainActor () -> Void {
        {
            guard !answered else { return }
            answered = true
            action()
            Task {
                try? await Task.sleep(for: .seconds(1.5))
                answered = false
            }
        }
    }

    var body: some View {
        HStack {
            ForEach(Array(CallOffers(call, cameras: cameras).incoming.enumerated()), id: \.offset) { _, control in
                Spacer()
                button(control)
            }
            Spacer()
        }
    }

    @ViewBuilder private func button(_ control: IncomingControl) -> some View {
        let label = CallControls.label(control, media: call.media)
        switch control {
        case .decline:
            RoundAction(.callEnd, label: label, id: "call_decline", destructive: true, action: actions.onDecline)
        case .answer:
            RoundAction(
                .call, label: label, id: call.media == .video ? "call_answer_voice" : "call_answer", destructive: false,
                disabled: answered, action: answer(actions.onAnswer)
            )
        case .answerWithVideo:
            RoundAction(
                .video, label: label, id: "call_answer_video", destructive: false, disabled: answered,
                action: answer(actions.onAnswerWithVideo)
            )
        }
    }
}

private struct ActiveButtons: View {
    let call: CallState.Live
    let state: CallUiState
    let actions: CallActions
    let onVideo: Bool

    var body: some View {
        let size: CGFloat = onVideo ? 56 : 64
        VStack(spacing: Spacing.l) {
            ForEach(Array(CallOffers(call, cameras: state.cameras).rows.enumerated()), id: \.offset) { _, row in
                HStack {
                    ForEach(Array(row.enumerated()), id: \.offset) { _, control in
                        Spacer()
                        button(control, size: size)
                    }
                    Spacer()
                }
            }
        }
    }

    @ViewBuilder private func button(_ control: CallControl, size: CGFloat) -> some View {
        let label = CallControls.label(control)
        let spoken = CallControls.spoken(control, call: call, speaker: state.speaker)
        switch control {
        case .mute:
            ToggleAction(
                .micOff, label: label, spoken: spoken, on: call.muted, id: "call_mute", enabled: true, onVideo: onVideo, size: size,
                action: actions.onMute
            )
        case .speaker:
            ToggleAction(
                .volumeUp, label: label, spoken: spoken, on: state.speaker, id: "call_speaker", enabled: state.canSpeaker, onVideo: onVideo,
                size: size, action: actions.onSpeaker
            )
        case .video:
            ToggleAction(
                .video, label: label, spoken: spoken, on: false, id: "call_video", enabled: CallControls.videoEnabled(call),
                onVideo: onVideo, size: size, action: actions.onVideo
            )
        case .camera:
            ToggleAction(
                call.cameraOn ? .video : .videoOff, label: label, spoken: spoken, on: call.cameraOn, id: "call_camera", enabled: true,
                onVideo: onVideo, size: size, action: { actions.onCamera(!call.cameraOn) }
            )
        case .switchCamera:
            ToggleAction(
                .cameraSwitch, label: label, spoken: spoken, on: false, id: "call_switch_camera", enabled: true, onVideo: onVideo,
                size: size, action: actions.onSwitchCamera
            )
        case .voiceOnly:
            ToggleAction(
                .call, label: label, spoken: spoken, on: false, id: "call_voice_only", enabled: true, onVideo: onVideo, size: size,
                action: actions.onVoiceOnly
            )
        case .end:
            RoundAction(
                .callEnd, label: label, id: "call_hang_up", destructive: true, onVideo: onVideo, size: size, action: actions.onHangUp
            )
        }
    }
}

private struct EndedCall: View {
    @Environment(\.vettIDColors) private var colors
    let call: CallState.Ended
    let state: CallUiState
    let onDismiss: @MainActor () -> Void

    var body: some View {
        Text(CallTexts.ended(call.reason, name: state.shownName, firstName: state.firstName))
            .vettIDFont(.titleMedium)
            .foregroundStyle(CallTexts.isError(call.reason) ? colors.error.color : colors.onSurfaceVariant.color)
            .multilineTextAlignment(.center)
            .accessibilityAddTraits(.updatesFrequently)
            .accessibilityIdentifier("call_ended")
        Spacer()
        PrimaryButton(CallStrings.close, action: onDismiss).accessibilityIdentifier("call_close")
    }
}

/// The time since media first flowed.
enum CallElapsed {
    static func text(since: Date?, now: Date) -> String {
        CallTexts.clock(since.map { Int64(now.timeIntervalSince($0)) } ?? 0)
    }
}
#endif
