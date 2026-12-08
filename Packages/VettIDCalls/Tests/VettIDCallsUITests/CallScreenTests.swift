#if os(iOS)
import Observation
import SwiftUI
import Testing
import UIKit
import VettIDCalls
@testable import VettIDCallsUI
import VettIDUI

/// The call screen in each of its states, hosted: every state renders, the screen is full height, the clock ticks from the time
/// media first flowed, and the window of the calls goes up and down.
@MainActor
@Suite struct CallScreenTests {
    static let since = Date(timeIntervalSince1970: 1_791_384_000)

    static func live(_ phase: CallPhase, muted: Bool = false, reconnecting: Bool = false) -> CallUiState {
        CallUiState(
            call: .live(CallState.Live(
                connectionId: "c1", direction: phase == .incoming ? .incoming : .outgoing, phase: phase, muted: muted,
                activeSince: phase == .active ? since : nil, reconnecting: reconnecting
            )),
            name: "Ada Lovelace", firstName: "Ada", speaker: false, canSpeaker: true
        )
    }

    static func ended(_ reason: CallEnd) -> CallUiState {
        CallUiState(
            call: .ended(CallState.Ended(connectionId: "c1", direction: .outgoing, reason: reason)), name: "Ada Lovelace", firstName: "Ada"
        )
    }

    func host(_ state: CallUiState) -> UIWindow {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let screen = CallScreen(state, actions: CallActions(), now: { Self.since.addingTimeInterval(252) })
        window.rootViewController = UIHostingController(rootView: screen.vettIDTheme(.light))
        window.isHidden = false
        window.layoutIfNeeded()
        return window
    }

    private func views(in view: UIView) -> [UIView] { [view] + view.subviews.flatMap { views(in: $0) } }

    @Test func everyLiveStateRendersFullScreen() {
        let phases: [CallPhase] = [.starting, .calling, .ringing, .incoming, .connecting, .active]
        for phase in phases {
            let w = host(Self.live(phase))
            #expect(w.rootViewController?.view.bounds.height == 844, "\(phase)")
            w.isHidden = true
        }
        host(Self.live(.active, muted: true, reconnecting: true)).isHidden = true
    }

    @Test func everyEndingRenders() {
        for reason in CallEnd.allCases {
            let w = host(Self.ended(reason))
            #expect(w.rootViewController?.view.bounds.height == 844, "\(reason)")
            w.isHidden = true
        }
    }

    // MARK: video (C4)

    static func video(
        cameraOn: Bool = true, camera: CameraPosition = .front, request: VideoRequest = .none, notice: VideoNotice? = nil,
        failures: Int = 0,
        phase: CallPhase = .active, media: CallMediaKind = .video, direction: CallDirection = .outgoing
    ) -> CallUiState {
        CallUiState(
            call: .live(CallState.Live(
                connectionId: "c1", direction: direction, phase: phase, activeSince: phase == .active ? since : nil, media: media,
                updateFailures: failures, cameraOn: cameraOn, camera: camera, videoRequest: request, videoNotice: notice
            )),
            name: "Ada Lovelace", firstName: "Ada", speaker: false, canSpeaker: true
        )
    }

    @MainActor final class Surfaces {
        var made = 0
        var set: [VideoSide] = []
        var gone: [VideoSide] = []
        var views: [UIView] = []
        var cleared = 0
        var actions: CallActions {
            var a = CallActions()
            a.onSurface = { _, side in self.set.append(side) }
            a.onSurfaceGone = { _, side in self.gone.append(side) }
            a.onClearNotice = { self.cleared += 1 }
            return a
        }

        func make() -> UIView {
            made += 1
            let v = UIView()
            views.append(v)
            return v
        }
    }

    func host(_ state: CallUiState, _ surfaces: Surfaces) -> UIWindow {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let screen = CallScreen(
            state, actions: surfaces.actions, now: { Self.since.addingTimeInterval(252) }, videoView: { surfaces.make() }
        )
        window.rootViewController = UIHostingController(rootView: screen.vettIDTheme(.dark))
        window.isHidden = false
        window.layoutIfNeeded()
        return window
    }

    @Test func everyVideoStateRenders() {
        let asks = VideoRequest.peerAsks(until: Self.since.addingTimeInterval(300))
        let states = [
            Self.video(), Self.video(cameraOn: false), Self.video(camera: .rear), Self.video(phase: .calling),
            Self.video(phase: .incoming, direction: .incoming), Self.video(request: .asking, phase: .active, media: .audio),
            Self.video(request: asks, phase: .active, media: .audio), Self.video(failures: 1),
            Self.video(notice: VideoNotice(kind: .keptVoiceOnly, id: 1)),
            Self.video(cameraOn: false, notice: VideoNotice(kind: .cameraStopped, id: 2)),
        ]
        for state in states {
            let w = host(state)
            #expect(w.rootViewController?.view.bounds.height == 844)
            w.isHidden = true
        }
    }

    @Test func aVoiceCallDrawsNoPicture() {
        let s = Surfaces()
        host(Self.video(media: .audio), s).isHidden = true
        host(Self.video(phase: .calling), s).isHidden = true
        #expect(s.made == 0 && s.set.isEmpty)
    }

    @Test func aNoticeIsClearedInTheMachineOnceTheScreenHasIt() async throws {
        let s = Surfaces()
        let w = host(Self.video(notice: VideoNotice(kind: .switchedToVoice, id: 4)), s)
        try await Task.sleep(for: .milliseconds(200))
        #expect(s.cleared == 1)
        w.isHidden = true
        // Without a notice nothing is cleared, and a failure already there when the screen came up is not news.
        let quiet = Surfaces()
        let w2 = host(Self.video(failures: 2), quiet)
        try await Task.sleep(for: .milliseconds(200))
        #expect(quiet.cleared == 0)
        w2.isHidden = true
    }

    /// The camera stops only in the background; inactive (Control Center, a prompt, the app switcher) keeps it.
    @Test func onlyTheBackgroundStopsTheCamera() {
        #expect(CallsScenePhase.cameraMayRun(.active))
        #expect(CallsScenePhase.cameraMayRun(.inactive))
        #expect(!CallsScenePhase.cameraMayRun(.background))
    }

    /// A phone with no camera, and one with a single camera, have the same screens without the buttons that need them (which buttons:
    /// ``CallControls``, tested without a view).
    @Test func screensWithoutACameraOrWithOneRender() {
        let asks = VideoRequest.peerAsks(until: Self.since.addingTimeInterval(300))
        let one = CameraAvailability(positions: [.front])
        let states = [
            Self.video(phase: .active, media: .audio), Self.video(phase: .incoming, direction: .incoming),
            Self.video(request: asks, phase: .active, media: .audio), Self.video(),
        ]
        for cameras in [CameraAvailability.noCamera, one] {
            for var state in states {
                state.cameras = cameras
                let w = host(state)
                #expect(w.rootViewController?.view.bounds.height == 844)
                w.isHidden = true
            }
        }
    }

    /// What the views are given, from the screen's state: no Video, Answer with video, Turn on video or Switch camera without the cameras.
    @Test func theViewsAreGivenNoVideoWithoutTheCameras() throws {
        func offers(_ state: CallUiState, _ cameras: CameraAvailability) throws -> CallOffers {
            var s = state
            s.cameras = cameras
            guard case .live(let call) = s.call else { throw WrongCall() }
            return CallOffers(call, cameras: s.cameras)
        }
        let one = CameraAvailability(positions: [.front])
        let voice = Self.video(phase: .active, media: .audio)
        #expect(try offers(voice, .noCamera).rows.flatMap { $0 } == [.mute, .speaker, .end])
        #expect(try offers(voice, .both).rows.flatMap { $0 }.contains(.video))
        let ringing = Self.video(phase: .incoming, direction: .incoming)
        #expect(try offers(ringing, .noCamera).incoming == [.decline, .answer])
        #expect(try offers(ringing, .both).incoming.contains(.answerWithVideo))
        #expect(try !offers(voice, .noCamera).canTurnOnVideo && offers(voice, .both).canTurnOnVideo)
        let video = Self.video()
        #expect(try !offers(video, one).rows.flatMap { $0 }.contains(.switchCamera))
        #expect(try offers(video, .both).rows.flatMap { $0 }.contains(.switchCamera))
    }

    struct WrongCall: Error {}

    @Test func theTimeIsCountedFromTheFirstMedia() {
        #expect(CallElapsed.text(since: Self.since, now: Self.since.addingTimeInterval(252)) == "4:12")
        #expect(CallElapsed.text(since: Self.since, now: Self.since.addingTimeInterval(3852)) == "1:04:12")
        #expect(CallElapsed.text(since: nil, now: Self.since) == "0:00")
        // A clock set back never shows a negative time.
        #expect(CallElapsed.text(since: Self.since, now: Self.since.addingTimeInterval(-5)) == "0:00")
    }
}

/// (C4) The screen stays on while a video call is on it, through the app's own holder that other screens share.
@MainActor
@Observable final class CallModel {
    var state: CallState = .idle
}

@MainActor
@Suite(.serialized) struct CallsScreenOnTests {
    struct Probe: View {
        let model: CallModel
        var body: some View { Color.clear.modifier(CallsScreenOn(state: model.state)) }
    }

    func settle() async {
        for _ in 0..<5 { try? await Task.sleep(for: .milliseconds(20)) }
    }

    func video(_ phase: CallPhase = .active, media: CallMediaKind = .video) -> CallState {
        .live(CallState.Live(connectionId: "c1", direction: .outgoing, phase: phase, media: media))
    }

    func hosted(_ model: CallModel) -> UIWindow {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        window.rootViewController = UIHostingController(rootView: Probe(model: model))
        window.isHidden = false
        window.layoutIfNeeded()
        return window
    }

    @Test func theCallStateHoldsAndReleasesTheSharedHolderOnEveryEnding() async {
        let before = ScreenOn.asking
        let model = CallModel()
        let w = hosted(model)
        defer { w.isHidden = true }
        await settle()
        #expect(ScreenOn.asking == before)
        let endings: [CallState] = [
            .ended(CallState.Ended(connectionId: "c1", direction: .outgoing, reason: .hungUp)), video(media: .audio), .idle,
        ]
        for ending in endings {
            model.state = video()
            await settle()
            #expect(ScreenOn.asking == before + 1)
            model.state = ending
            await settle()
            #expect(ScreenOn.asking == before)
        }
        // A voice call and a call not yet on video do not hold it.
        model.state = video(.calling)
        await settle()
        #expect(ScreenOn.asking == before)
    }

    @Test func theCallAndAnotherScreenShareTheScreenInEitherOrder() async {
        let before = ScreenOn.asking
        let model = CallModel()
        let w = hosted(model)
        defer { w.isHidden = true }
        model.state = video()
        await settle()
        // Another screen asks too (a vault screen, say): the flag stays on until both are done, whichever goes first.
        ScreenOn.hold()
        #expect(ScreenOn.asking == before + 2)
        model.state = .idle
        await settle()
        #expect(ScreenOn.asking == before + 1, "the other screen still asks")
        model.state = video()
        await settle()
        ScreenOn.release()
        #expect(ScreenOn.asking == before + 1, "the call still asks")
        model.state = .idle
        await settle()
        #expect(ScreenOn.asking == before)
    }

    @Test func theViewGoingAwayReleasesTheHolder() async {
        let before = ScreenOn.asking
        let model = CallModel()
        model.state = video()
        let w = hosted(model)
        await settle()
        #expect(ScreenOn.asking == before + 1)
        w.rootViewController = nil
        w.isHidden = true
        await settle()
        #expect(ScreenOn.asking == before)
    }
}
#endif
