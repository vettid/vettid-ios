#if os(iOS)
import Foundation
import Observation
import SwiftUI
import Testing
import UIKit
@testable import VettIDApprovals
@testable import VettIDApprovalsUI
@testable import VettIDData
import VettIDDataTesting
@testable import VettIDUI

/// What the route reads to know its screen is in front (the scene, the view shown, the covers, the call screen): hosted, with
/// the second's wait injected. A swapped-in screen goes live after its second, and again only after a new second once anything
/// that takes it off the front is cleared.
@MainActor
@Observable
final class FrontFlags {
    var covered = false
    var locked = false
    var call = false
    var overlaid = false
    /// A window of a test has no scene: the phase is the test's.
    var phase = ScenePhase.active
}

private struct FrontHarness: View {
    let flags: FrontFlags
    let route: ApprovalDetailRoute

    var body: some View {
        route
            .environment(\.vettIDCovered, flags.covered)
            .environment(\.vettIDLocked, flags.locked)
            .environment(\.vettIDCallScreenShown, flags.call)
            .environment(\.vettIDOverlaid, flags.overlaid)
            .environment(\.scenePhase, flags.phase)
            .vettIDTheme(.light)
    }
}

@MainActor
@Suite(.serialized) struct ApprovalRouteFrontTests {
    let fake = FakeApprovals(connections: FakeConnections())
    let wait = ManualWait()
    let flags = FrontFlags()

    private func model() async -> ApprovalDetailViewModel {
        fake.listed = [.connection(Samples.incoming())]
        let m = ApprovalDetailViewModel(key: "connection:p1", approvals: fake, connections: FakeConnections(), vault: FakeItems())
        await m.settle()
        return m
    }

    private func host(_ settle: DecisionSettle, _ m: ApprovalDetailViewModel) -> UIWindow {
        let route = ApprovalDetailRoute(
            "connection:p1", swapped: true, approvals: fake, connections: FakeConnections(), host: ApprovalsHost(), settle: settle, model: m
        )
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = UIHostingController(rootView: FrontHarness(flags: flags, route: route))
        window.isHidden = false
        return window
    }

    private func settle() -> DecisionSettle {
        let wait = wait
        return DecisionSettle(swapped: true) { await wait.sleep($0) }
    }

    @Test func theSecondCountsFromTheFrontAndAgainAfterEachThingThatTakesTheScreenOffIt() async {
        let s = settle()
        let m = await model()
        let window = host(s, m)
        defer { window.isHidden = true }
        #expect(await eventually(within: .seconds(10)) { wait.started == 1 }, "in front once it is shown")
        #expect(s.settling)
        wait.advance()
        #expect(await eventually(within: .seconds(10)) { !s.settling })
        let things: [(String, ReferenceWritableKeyPath<FrontFlags, Bool>)] = [
            ("the daily check's cover", \.covered), ("the app lock's cover", \.locked), ("the call screen", \.call),
            ("an overlay over the shell", \.overlaid),
        ]
        for (name, flag) in things {
            flags[keyPath: flag] = true
            #expect(await eventually(within: .seconds(10)) { s.settling }, "\(name) takes the decisions away at once")
            let before = wait.started
            flags[keyPath: flag] = false
            #expect(await eventually(within: .seconds(10)) { wait.started == before + 1 }, "\(name) gone: a new second")
            #expect(s.settling)
            wait.advance()
            #expect(await eventually(within: .seconds(10)) { !s.settling }, "\(name) gone: live after it")
        }
        // Only the first second, from the push, adds the slide-in; one armed again by a cover or a call is a plain second.
        #expect(wait.durations.first == DecisionSettle.delay + DecisionSettle.pushAllowance)
        #expect(wait.durations.dropFirst().allSatisfy { $0 == DecisionSettle.delay })
        // The background (and the inactive scene of a call's system screen) takes it off the front too.
        flags.phase = .background
        #expect(await eventually(within: .seconds(10)) { s.settling }, "the background takes the decisions away at once")
        let before = wait.started
        flags.phase = .active
        #expect(await eventually(within: .seconds(10)) { wait.started == before + 1 }, "back in the foreground: a new second")
        wait.advance()
        #expect(await eventually(within: .seconds(10)) { !s.settling })
    }

    @Test func aScreenOpenedUnderACoverCountsNoSecondUntilItIsGone() async {
        flags.covered = true
        let s = settle()
        let m = await model()
        let window = host(s, m)
        defer { window.isHidden = true }
        for _ in 0..<50 { await Task.yield() }
        #expect(wait.started == 0 && s.settling)
        flags.covered = false
        #expect(await eventually(within: .seconds(10)) { wait.started == 1 })
    }

    /// A question left open (Block) closes when the swapped-in screen leaves the front, so nothing destructive is drawn live
    /// over decisions that wait again; a screen that was not swapped in keeps its question.
    @Test func aQuestionOpenWhenTheScreenLeavesTheFrontIsClosed() async {
        let s = settle()
        let m = await model()
        let window = host(s, m)
        defer { window.isHidden = true }
        #expect(await eventually(within: .seconds(10)) { wait.started == 1 })
        wait.advance()
        #expect(await eventually(within: .seconds(10)) { !s.settling })
        m.askBlock(true)
        m.askMute(true)
        #expect(m.state.confirmBlock)
        flags.call = true
        #expect(await eventually(within: .seconds(10)) { !m.state.confirmBlock && !m.state.confirmMute && !m.state.confirmEnd })
    }

    @Test func closingTheQuestionsClosesEveryOne() async {
        let m = await model()
        m.askBlock(true)
        m.askMute(true)
        m.closeQuestions()
        #expect(!m.state.confirmBlock && !m.state.confirmMute && !m.state.confirmEnd)
    }
}
#endif
