#if os(iOS)
import SwiftUI
import VettIDCalls
import VettIDUI

/// A round button with its text under it.
struct RoundAction: View {
    @Environment(\.vettIDColors) private var colors
    let symbol: VettIDSymbol
    let label: String
    let id: String
    let destructive: Bool
    /// The text under the button is white: it sits on the video.
    var onVideo = false
    var size: CGFloat = 64
    var disabled = false
    let action: @MainActor () -> Void

    init(
        _ symbol: VettIDSymbol, label: String, id: String, destructive: Bool, onVideo: Bool = false, size: CGFloat = 64,
        disabled: Bool = false, action: @escaping @MainActor () -> Void
    ) {
        self.disabled = disabled
        self.symbol = symbol
        self.label = label
        self.id = id
        self.destructive = destructive
        self.onVideo = onVideo
        self.size = size
        self.action = action
    }

    var body: some View {
        VStack(spacing: Spacing.xs) {
            Button(action: action) {
                symbol.image.scaledIcon(size: 26, weight: .regular)
                    .foregroundStyle(destructive ? colors.onError.color : colors.onPrimary.color)
                    .frame(width: size, height: size)
                    .background(Circle().fill(destructive ? colors.error.color : colors.primary.color))
            }
            .buttonStyle(.plain)
            .disabled(disabled)
            .opacity(disabled ? 0.38 : 1)
            .accessibilityLabel(label)
            .accessibilityIdentifier(id)
            Text(label).vettIDFont(.labelMedium).foregroundStyle(onVideo ? Color.white : colors.onSurface.color)
                .multilineTextAlignment(.center).accessibilityHidden(true)
        }
    }
}

/// A round toggle with its text under it. [spoken] is what VoiceOver says (the on label, or the state: "Camera, off").
struct ToggleAction: View {
    @Environment(\.vettIDColors) private var colors
    let symbol: VettIDSymbol
    let label: String
    let spoken: String
    let on: Bool
    let id: String
    let enabled: Bool
    var onVideo = false
    var size: CGFloat = 64
    let action: @MainActor () -> Void

    init(
        _ symbol: VettIDSymbol, label: String, spoken: String, on: Bool, id: String, enabled: Bool, onVideo: Bool = false,
        size: CGFloat = 64, action: @escaping @MainActor () -> Void
    ) {
        self.symbol = symbol
        self.label = label
        self.spoken = spoken
        self.on = on
        self.id = id
        self.enabled = enabled
        self.onVideo = onVideo
        self.size = size
        self.action = action
    }

    var body: some View {
        VStack(spacing: Spacing.xs) {
            Button(action: action) {
                symbol.image.scaledIcon(size: 26, weight: .regular)
                    .foregroundStyle(on ? colors.onPrimary.color : colors.onSurface.color)
                    .frame(width: size, height: size)
                    .background(Circle().fill(on ? colors.primary.color : colors.surfaceContainerHigh.color))
            }
            .buttonStyle(.plain)
            .disabled(!enabled)
            .opacity(enabled ? 1 : 0.38)
            // Spoken with its state in the label (vettid-android: contentDescription = if (on) onLabel else label; C4: "Camera, on"): no
            // "selected" trait on top, which would say it twice.
            .accessibilityLabel(spoken)
            .accessibilityIdentifier(id)
            Text(label).vettIDFont(.labelMedium).foregroundStyle(onVideo ? Color.white : colors.onSurface.color)
                .multilineTextAlignment(.center).accessibilityHidden(true)
        }
    }
}

/// A short line over the call (a video notice, a failed change): announced when it shows.
struct CallNoticeLine: View {
    @Environment(\.vettIDColors) private var colors
    let text: String

    var body: some View {
        Text(text)
            .vettIDFont(.bodyMedium)
            .foregroundStyle(colors.onSurface.color)
            .multilineTextAlignment(.center)
            .padding(.horizontal, Spacing.l)
            .padding(.vertical, Spacing.s)
            .background(RoundedRectangle(cornerRadius: 12).fill(colors.surfaceContainerHigh.color))
            .accessibilityAddTraits(.updatesFrequently)
            .accessibilityIdentifier("call_notice")
    }
}

/// The other member's question about video: the line, **Turn on video** and **Not now**, and the time left drawn as a bar that runs
/// down to [until] (no number: no new text).
struct VideoPrompt: View {
    @Environment(\.vettIDColors) private var colors
    let name: String
    let until: Date
    let now: @MainActor () -> Date
    /// Nil: this phone has no camera, so there is no **Turn on video**, only **Not now**.
    let onAccept: (@MainActor () -> Void)?
    let onDecline: @MainActor () -> Void
    @State private var start: Date?

    var body: some View {
        VStack(spacing: Spacing.m) {
            Text(CallStrings.videoPeerAsks(name))
                .vettIDFont(.titleMedium)
                .foregroundStyle(colors.onSurface.color)
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("call_video_prompt")
            // The bar: the share of the time left, drawn each half second.
            TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                ProgressView(value: VideoPromptCountdown.remaining(now: now(), start: start ?? now(), until: until))
                    .tint(colors.primary.color)
                    .accessibilityHidden(true)
                    .accessibilityIdentifier("call_video_countdown")
            }
            HStack(spacing: Spacing.m) {
                SecondaryButton(CallStrings.videoNotNow, action: onDecline).accessibilityIdentifier("call_video_decline")
                if let onAccept {
                    PrimaryButton(CallStrings.videoTurnOn, action: onAccept).accessibilityIdentifier("call_video_accept")
                }
            }
        }
        .padding(Spacing.l)
        .background(RoundedRectangle(cornerRadius: 16).fill(colors.surfaceContainerHigh.color))
        .onAppear { if start == nil { start = now() } }
    }
}

/// A video picture: the view the app makes (the media stack's renderer), handed to the engine through [onSurface] and let go of when
/// it leaves the screen.
struct VideoSurface: UIViewRepresentable {
    let make: @MainActor () -> UIView
    let side: VideoSide
    let onSurface: @MainActor (AnyObject, VideoSide) -> Void
    let onGone: @MainActor (AnyObject, VideoSide) -> Void

    @MainActor
    final class Coordinator {
        var onGone: (@MainActor (AnyObject, VideoSide) -> Void)?
        var side = VideoSide.remote
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIView {
        let view = make()
        view.isUserInteractionEnabled = false
        context.coordinator.onGone = onGone
        context.coordinator.side = side
        onSurface(view, side)
        return view
    }

    func updateUIView(_ view: UIView, context: Context) { context.coordinator.onGone = onGone }

    static func dismantleUIView(_ view: UIView, coordinator: Coordinator) {
        MainActor.assumeIsolated { coordinator.onGone?(view, coordinator.side) }
    }
}
#endif
