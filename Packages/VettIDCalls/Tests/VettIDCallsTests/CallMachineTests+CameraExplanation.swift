import Foundation
import Testing
@testable import VettIDCalls

/// (ANDROID-PLAN §4 "Video in calls (C4)": the rationale before the system's prompt) The screen before the system's camera prompt
/// goes with what asked for it: the call ends, the time is over, Not now. It never leaves the system's prompt to be opened outside a
/// video use.
extension CallMachineTests {
    struct Explaining {
        let machine: CallMachine
        let explainer: CameraExplainer
        let authorizer: CameraPermissionTests.Authorizer
    }

    func explaining() -> (CallMachine, Explaining) {
        let explainer = CameraExplainer()
        let authorizer = CameraPermissionTests.Authorizer(.undetermined, answer: true)
        let m = CallMachine(
            signalling: signalling, engines: engines, clock: clock,
            cameraAllowed: { await CameraPermission(authorizer, explain: explainer.explain).allowed() },
            cameras: { .both }, cameraAsk: { await CameraPermission(authorizer, explain: explainer.explain).ask() }
        )
        return (m, Explaining(machine: m, explainer: explainer, authorizer: authorizer))
    }

    @Test func theExplanationGoesWhenTheCallEndsAfterAnswerWithVideo() async throws {
        let (m, x) = explaining()
        let (explainer, authorizer) = (x.explainer, x.authorizer)
        signalling.deliver(videoOffer())
        await runCurrent()
        m.answerWithVideo()
        await runCurrent()
        #expect(explainer.asking)
        m.hangUp()
        await runCurrent()
        #expect(!explainer.asking, "the calls' window has nothing left to show")
        explainer.allow()
        await runCurrent()
        #expect(authorizer.asked == 0, "Allow after the call is over opens nothing")
    }

    @Test func theExplanationGoesWhenThePeerHangsUpAfterVideo() async throws {
        let (m, x) = explaining()
        let (explainer, authorizer) = (x.explainer, x.authorizer)
        _ = try await activeCallee(m)
        m.requestVideo()
        await runCurrent()
        #expect(explainer.asking)
        m.hangUp()
        await runCurrent()
        #expect(!explainer.asking && authorizer.asked == 0)
    }

    @Test func theExplanationGoesWhenThePeersRequestTimesOut() async throws {
        let (m, x) = explaining()
        let (explainer, authorizer) = (x.explainer, x.authorizer)
        let e = try await activeCallee(m)
        signalling.deliver(peer(.offer, 1, media: "video", sdp: Self.videoSdp))
        await runCurrent()
        m.acceptVideo()
        await runCurrent()
        #expect(explainer.asking)
        await advance(25_001)
        #expect(!explainer.asking, "the time-out answered audio, and the question went with it")
        #expect(updateCalls(e) == ["prepareUpdateAnswer(audio)", "commitUpdateAnswer"])
        explainer.allow()
        await runCurrent()
        #expect(authorizer.asked == 0 && updateCalls(e).count == 2)
    }

    @Test func theExplanationGoesWithNotNow() async throws {
        let (m, x) = explaining()
        let (explainer, authorizer) = (x.explainer, x.authorizer)
        _ = try await activeCallee(m)
        signalling.deliver(peer(.offer, 1, media: "video", sdp: Self.videoSdp))
        await runCurrent()
        m.acceptVideo()
        await runCurrent()
        #expect(explainer.asking)
        m.declineVideo()
        await runCurrent()
        #expect(!explainer.asking && authorizer.asked == 0)
    }

    @Test func allowOnTheExplanationAsksTheSystemOnceAndVideoGoesOn() async throws {
        let (m, x) = explaining()
        let (explainer, authorizer) = (x.explainer, x.authorizer)
        let e = try await activeCallee(m)
        signalling.deliver(peer(.offer, 1, media: "video", sdp: Self.videoSdp))
        await runCurrent()
        m.acceptVideo()
        await runCurrent()
        explainer.allow()
        await runCurrent()
        #expect(authorizer.asked == 1 && updateCalls(e).first == "prepareUpdateAnswer(video)")
    }
}
