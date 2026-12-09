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
    var checkAsked = false
    /// "Finish the move" holds the app, or its sheet is up (``EnvironmentValues/vettIDMoveHold``).
    var moveHold = false
    /// How many times the request on top of the route closed and revealed it (``ApprovalsHost/revealed``).
    var revealed = 0
    /// Another screen is pushed over the route (a stack harness).
    var pushedOver = false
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
            .environment(\.vettIDOwnerCheckAsked, flags.checkAsked)
            .environment(\.vettIDMoveHold, flags.moveHold)
            .environment(\.scenePhase, flags.phase)
            .vettIDTheme(.light)
    }
}

/// The route as the root of a navigation stack, with another screen pushed over it by ``FrontFlags/pushedOver``.
private struct StackHarness: View {
    let flags: FrontFlags
    let route: ApprovalDetailRoute

    var body: some View {
        @Bindable var flags = flags
        NavigationStack {
            FrontHarness(flags: flags, route: route)
                .navigationDestination(isPresented: $flags.pushedOver) { Text("over") }
        }
    }
}

@MainActor
@Suite(.serialized) struct ApprovalRouteFrontTests {
    let fake = FakeApprovals(connections: FakeConnections())
    let wait = ManualWait()
    let flags = FrontFlags()

    /// An incoming connection request; with [question], a renewal request instead, whose "Deny and end access now" opens a
    /// question (``ApprovalDetailViewModel/askEndAccess()``).
    private func model(question: Bool = false) async -> ApprovalDetailViewModel {
        let a: PendingApproval
        if question {
            a = .device(DeviceRequest(
                type: "device.session.pending", id: "s1", deviceName: "Laptop", role: "desktop", requestType: nil, receivedAt: Date(),
                exp: nil, deviceID: "dev1"
            ))
            fake.deviceSessions = ["dev1": Date().addingTimeInterval(3_600)]
        } else {
            a = .connection(Samples.incoming())
        }
        fake.listed = [a]
        let m = ApprovalDetailViewModel(key: a.key, approvals: fake, connections: FakeConnections(), vault: FakeItems())
        await m.settle()
        return m
    }

    private func host(_ settle: DecisionSettle, _ m: ApprovalDetailViewModel) -> UIWindow {
        let route = ApprovalDetailRoute(
            m.state.key, swapped: true, approvals: fake, connections: FakeConnections(), host: ApprovalsHost(), settle: settle, model: m
        )
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = UIHostingController(rootView: FrontHarness(flags: flags, route: route))
        window.isHidden = false
        return window
    }

    private func settle(swapped: Bool = true) -> DecisionSettle {
        let wait = wait
        return DecisionSettle(swapped: swapped) { await wait.sleep($0) }
    }

    /// The route in a navigation stack, so that another screen can be pushed over it and popped (``FrontFlags/pushedOver``).
    private func hostInStack(_ route: ApprovalDetailRoute) -> UIWindow {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = UIHostingController(rootView: StackHarness(flags: flags, route: route))
        window.isHidden = false
        return window
    }

    private func route(_ s: DecisionSettle, _ m: ApprovalDetailViewModel) -> ApprovalDetailRoute {
        ApprovalDetailRoute(
            m.state.key, swapped: s.swapped, approvals: fake, connections: FakeConnections(), host: ApprovalsHost(), settle: s,
            model: m
        )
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
        // Only a second begun by the screen appearing adds the slide; one armed again by a cover, a call or an overlay is plain.
        #expect(wait.durations.first == DecisionSettle.delay + DecisionSettle.pushAllowance)
        #expect(wait.durations.dropFirst().allSatisfy { $0 == DecisionSettle.delay })
        // The background takes it off the front too.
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

    /// A question left open (End access) closes when the swapped-in screen leaves the front, so nothing destructive is drawn live
    /// over decisions that wait again; a screen that was not swapped in keeps its question while it is shown (see below).
    @Test func aQuestionOpenWhenTheScreenLeavesTheFrontIsClosed() async {
        let s = settle()
        let m = await model(question: true)
        let window = host(s, m)
        defer { window.isHidden = true }
        #expect(await eventually(within: .seconds(10)) { wait.started == 1 })
        wait.advance()
        #expect(await eventually(within: .seconds(10)) { !s.settling })
        m.askEndAccess()
        m.askMute(true)
        #expect(m.state.confirmEnd)
        flags.call = true
        #expect(await eventually(within: .seconds(10)) { !m.state.confirmMute && !m.state.confirmEnd })
    }

    @Test func closingTheQuestionsClosesEveryOne() async {
        let m = await model(question: true)
        m.askEndAccess()
        m.askMute(true)
        m.closeQuestions()
        #expect(!m.state.confirmMute && !m.state.confirmEnd)
    }

    /// CallKit's system screen makes the scene inactive: the decisions go at once and a new second counts when it is active.
    @Test func anInactiveSceneTakesTheDecisionsAwayAndArmsTheSecondAgain() async {
        let s = settle()
        let m = await model()
        let window = host(s, m)
        defer { window.isHidden = true }
        #expect(await eventually(within: .seconds(10)) { wait.started == 1 })
        wait.advance()
        #expect(await eventually(within: .seconds(10)) { !s.settling })
        flags.phase = .inactive
        #expect(await eventually(within: .seconds(10)) { s.settling }, "the inactive scene takes the decisions away at once")
        flags.phase = .active
        #expect(await eventually(within: .seconds(10)) { wait.started == 2 }, "active again: a new second")
        #expect(wait.durations.last == DecisionSettle.delay, "a plain second")
        wait.advance()
        #expect(await eventually(within: .seconds(10)) { !s.settling })
    }

    /// The route builds its actions with its own settle: Approve within the second reaches nothing, and does after it.
    @Test func theRoutesApproveWaitsForItsSecond() async {
        let s = settle()
        let m = await model()
        let r = route(s, m)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = UIHostingController(rootView: FrontHarness(flags: flags, route: r))
        window.isHidden = false
        defer { window.isHidden = true }
        #expect(await eventually(within: .seconds(10)) { wait.started == 1 })
        #expect(s.settling)
        r.actions.onApprove()
        await m.settle()
        #expect(fake.connections.calls.isEmpty, "no repository call while settling")
        wait.advance()
        #expect(await eventually(within: .seconds(10)) { !s.settling })
        r.actions.onApprove()
        await m.settle()
        #expect(fake.connections.calls == ["approveConnection"], "the decision after the second")
    }

    /// Another screen pushed over a swapped-in one and popped back: the second is armed again, and a screen that appears adds
    /// the slide each time (a second armed by a cover is a plain one).
    @Test func aScreenPushedOverAndPoppedBackCountsANewSecondWithTheSlide() async {
        let s = settle()
        let m = await model()
        let window = hostInStack(route(s, m))
        defer { window.isHidden = true }
        #expect(await eventually(within: .seconds(10)) { wait.started == 1 })
        wait.advance()
        #expect(await eventually(within: .seconds(10)) { !s.settling })
        flags.pushedOver = true
        #expect(await eventually(within: .seconds(10)) { s.settling }, "another screen over it: no decisions")
        flags.pushedOver = false
        #expect(await eventually(within: .seconds(10)) { wait.started == 2 }, "back in front: a new second")
        #expect(s.settling)
        let first = DecisionSettle.delay + DecisionSettle.pushAllowance
        #expect(wait.durations == [first, first])
        wait.advance()
        #expect(await eventually(within: .seconds(10)) { !s.settling })
    }

    /// A screen not swapped in keeps an open question through a plain background (no cover shown).
    @Test func aScreenNotSwappedInKeepsItsQuestionThroughThePlainBackground() async {
        let s = settle(swapped: false)
        let m = await model(question: true)
        let window = hostInStack(route(s, m))
        defer { window.isHidden = true }
        #expect(await eventually(within: .seconds(10)) { s.inFront }, "shown and in front")
        m.askEndAccess()
        flags.phase = .background
        #expect(await eventually(within: .seconds(10)) { !s.inFront })
        for _ in 0..<50 { await Task.yield() }
        #expect(m.state.confirmEnd, "the background leaves the question")
        flags.phase = .active
        #expect(await eventually(within: .seconds(10)) { s.inFront })
        #expect(m.state.confirmEnd)
    }

    /// A cover that arms the screen closes the question: its confirm would do nothing while the screen settles.
    @Test(arguments: ["the app lock", "the daily check past the deadline", "the member-asked daily check"])
    func aCoverComingUpClosesTheQuestionOfAScreenNotSwappedIn(cover: String) async {
        let s = settle(swapped: false)
        let m = await model(question: true)
        let window = hostInStack(route(s, m))
        defer { window.isHidden = true }
        #expect(await eventually(within: .seconds(10)) { s.inFront })
        m.askEndAccess()
        m.askMute(true)
        #expect(m.state.confirmEnd, "open before the cover (Mute is offered only on a withdrawn request of a service)")
        switch cover {
        case "the app lock": flags.locked = true
        case "the daily check past the deadline": flags.covered = true
        default:
            flags.checkAsked = true
            flags.overlaid = true
        }
        #expect(await eventually(within: .seconds(10)) { !m.state.confirmEnd && !m.state.confirmMute }, "\(cover) closes it")
    }

    /// And closes it once the screen is no longer shown (another screen pushed over it).
    @Test func aScreenNotSwappedInClosesItsQuestionWhenNoLongerShown() async {
        let s = settle(swapped: false)
        let m = await model(question: true)
        let window = hostInStack(route(s, m))
        defer { window.isHidden = true }
        #expect(await eventually(within: .seconds(10)) { s.inFront }, "shown and in front")
        m.askEndAccess()
        flags.pushedOver = true
        #expect(await eventually(within: .seconds(10)) { !m.state.confirmEnd }, "no longer shown: closed")
    }

    /// The same for a swapped-in screen: a question open on it does not stay over the request pushed over it.
    @Test func aSwappedScreenPushedOverClosesItsQuestions() async {
        let s = settle()
        let m = await model(question: true)
        let window = hostInStack(route(s, m))
        defer { window.isHidden = true }
        #expect(await eventually(within: .seconds(10)) { wait.started == 1 })
        wait.advance()
        #expect(await eventually(within: .seconds(10)) { !s.settling })
        m.askEndAccess()
        m.askMute(true)
        flags.pushedOver = true
        #expect(await eventually(within: .seconds(10)) { !m.state.confirmMute && !m.state.confirmEnd })
    }

    // MARK: A cover going away over an open screen

    /// A screen that is not swapped in and is open when the app lock or the daily check (past the deadline, or asked) goes away
    /// settles as the cover comes up, so that its first frame after it lifts is not live, and counts a second once it is in front.
    @Test(arguments: ["the app lock", "the daily check past the deadline", "the member-asked daily check"])
    func aScreenNotSwappedInSettlesAfterEachCoverLifts(cover: String) async {
        let s = settle(swapped: false)
        let m = await model()
        let window = hostInStack(route(s, m))
        defer { window.isHidden = true }
        #expect(await eventually(within: .seconds(10)) { s.inFront })
        #expect(!s.settling && wait.started == 0, "live at once")
        func set(_ on: Bool) {
            switch cover {
            case "the app lock": flags.locked = on
            case "the daily check past the deadline": flags.covered = on
            default:
                // The shell sets both while a check is asked: it is over the screen, and it is a cover.
                flags.checkAsked = on
                flags.overlaid = on
            }
        }
        set(true)
        #expect(await eventually(within: .seconds(10)) { !s.inFront })
        #expect(s.settling, "armed as the cover comes up")
        set(false)
        #expect(s.settling, "the first render after the cover lifts is already settling, not live")
        #expect(await eventually(within: .seconds(10)) { wait.started == 1 }, "\(cover) gone: a second counts")
        #expect(s.settling && wait.durations == [DecisionSettle.delay])
        wait.advance()
        #expect(await eventually(within: .seconds(10)) { !s.settling }, "live after it")
    }

    /// The plain background is no cover: a screen not swapped in stays live through it, and through another screen pushed over it.
    @Test func aScreenNotSwappedInStaysLiveThroughTheBackground() async {
        let s = settle(swapped: false)
        let m = await model()
        let window = hostInStack(route(s, m))
        defer { window.isHidden = true }
        #expect(await eventually(within: .seconds(10)) { s.inFront })
        flags.phase = .background
        #expect(await eventually(within: .seconds(10)) { !s.inFront })
        flags.phase = .active
        #expect(await eventually(within: .seconds(10)) { s.inFront })
        flags.pushedOver = true
        #expect(await eventually(within: .seconds(10)) { !s.inFront })
        flags.pushedOver = false
        #expect(await eventually(within: .seconds(10)) { s.inFront })
        for _ in 0..<50 { await Task.yield() }
        #expect(!s.settling && wait.started == 0)
    }

    /// The in-app call window is a cover: it coming up over a screen not swapped in settles it and closes its questions, so
    /// that the first frame after the window closes is settling, and live after the second.
    @Test func aCallWindowOverAScreenNotSwappedInSettlesItAfterItCloses() async {
        let s = settle(swapped: false)
        let m = await model(question: true)
        let window = hostInStack(route(s, m))
        defer { window.isHidden = true }
        #expect(await eventually(within: .seconds(10)) { s.inFront })
        #expect(!s.settling && wait.started == 0, "live at once")
        m.askEndAccess()
        flags.call = true
        #expect(await eventually(within: .seconds(10)) { !s.inFront })
        #expect(s.settling, "armed as the window comes up")
        #expect(await eventually(within: .seconds(10)) { !m.state.confirmEnd }, "its question closed when the window came up")
        flags.call = false
        // The first frame after the window closes: a decision asked then is refused.
        ApprovalDetailRoute.actions(m, host: ApprovalsHost(), settle: s).onAskEndAccess()
        #expect(!m.state.confirmEnd, "settling in the first frame after the window closes")
        #expect(await eventually(within: .seconds(10)) { wait.started == 1 })
        #expect(s.settling && wait.durations == [DecisionSettle.delay])
        wait.advance()
        #expect(await eventually(within: .seconds(10)) { !s.settling }, "live after the second")
        ApprovalDetailRoute.actions(m, host: ApprovalsHost(), settle: s).onAskEndAccess()
        #expect(m.state.confirmEnd, "and a decision asked then goes through")
    }

    /// The request on top answered and closed, revealing this screen, which the shell counts (``ApprovalsHost/revealed``): the screen not swapped
    /// in settles, whether the count grows after it left the front (under the screen that closed; an overlay stands for that here:
    /// the real stack's pop is `ShellSwappedApprovalTests`) or while it is in front.
    @Test(arguments: ["an overlay", "in front"])
    func aScreenRevealedByTheRequestOnTopClosingSettlesForASecond(how: String) async {
        let s = settle(swapped: false)
        let m = await model(question: true)
        var host = ApprovalsHost()
        let flags = flags
        host.revealed = { flags.revealed }
        let window = hostInStack(ApprovalDetailRoute(
            m.state.key, swapped: false, approvals: fake, connections: FakeConnections(), host: host, settle: s, model: m
        ))
        defer { window.isHidden = true }
        #expect(await eventually(within: .seconds(10)) { s.inFront })
        #expect(!s.settling && wait.started == 0, "live at once")
        m.askEndAccess()
        switch how {
        case "an overlay":
            // Off the front with nothing that arms it, as the screen is under the one that closed.
            flags.overlaid = true
            #expect(await eventually(within: .seconds(10)) { !s.inFront })
            flags.revealed += 1
            #expect(await eventually(within: .seconds(10)) { s.settling }, "marked under the screen over it")
            #expect(wait.started == 0, "no second counts while it is not in front")
            flags.overlaid = false
        default:
            flags.revealed += 1
        }
        #expect(await eventually(within: .seconds(10)) { s.settling }, "marked: settling")
        #expect(await eventually(within: .seconds(10)) { !m.state.confirmEnd }, "its question closed")
        #expect(await eventually(within: .seconds(10)) { s.inFront }, "in front again")
        #expect(await eventually(within: .seconds(10)) { wait.started == 1 }, "a second counts in front")
        wait.advance()
        #expect(await eventually(within: .seconds(10)) { !s.settling }, "live after it")
    }

    /// A screen first built after the count grew (the stack did not keep it) settles against the count when it was pushed; one
    /// opened afresh, with the same count as its base, starts live.
    @Test(arguments: [true, false])
    func aScreenBuiltAtTheRevealSettlesAndOneOpenedAfreshDoesNot(missed: Bool) async {
        let s = settle(swapped: false)
        let m = await model()
        var host = ApprovalsHost()
        host.revealed = { 2 }
        host.revealedBase = { missed ? 1 : 2 }
        let window = hostInStack(ApprovalDetailRoute(
            m.state.key, swapped: false, approvals: fake, connections: FakeConnections(), host: host, settle: s, model: m
        ))
        defer { window.isHidden = true }
        #expect(await eventually(within: .seconds(10)) { s.inFront })
        if missed {
            #expect(s.settling && s.armed, "armed on appearing")
            #expect(await eventually(within: .seconds(10)) { wait.started == 1 })
        } else {
            for _ in 0..<50 { await Task.yield() }
            #expect(!s.settling && wait.started == 0, "live")
        }
    }

    /// The move's hold and an outer lock are covers that count no second under them: a screen not swapped in settles as they come
    /// up, closes its questions, and counts a second only once they are gone.
    @Test(arguments: ["the move's hold", "an outer lock"])
    func aCoverThatCountsNoSecondSettlesAScreenNotSwappedIn(cover: String) async {
        let s = settle(swapped: false)
        let m = await model(question: true)
        let window = hostInStack(route(s, m))
        defer { window.isHidden = true }
        #expect(await eventually(within: .seconds(10)) { s.inFront })
        #expect(!s.settling && wait.started == 0, "live at once")
        m.askEndAccess()
        if cover == "an outer lock" { flags.locked = true } else { flags.moveHold = true }
        #expect(await eventually(within: .seconds(10)) { !s.inFront && s.settling })
        #expect(await eventually(within: .seconds(10)) { !m.state.confirmEnd }, "its question closed")
        for _ in 0..<50 { await Task.yield() }
        #expect(wait.started == 0, "no second counts under it")
        if cover == "an outer lock" { flags.locked = false } else { flags.moveHold = false }
        ApprovalDetailRoute.actions(m, host: ApprovalsHost(), settle: s).onAskEndAccess()
        #expect(!m.state.confirmEnd, "the first frame after it is settling")
        #expect(await eventually(within: .seconds(10)) { wait.started == 1 })
        wait.advance()
        #expect(await eventually(within: .seconds(10)) { !s.settling }, "live after the second")
    }

    /// The move's sheet may still be sliding away when its hold falls: the second after it adds the slide. (An outer lock's second
    /// is not asserted plain: a hosting stack that hides and shows the screen meanwhile adds the slide to it, so only the hold half
    /// can prove the allowance, and it does, since the screen has been in front before.)
    @Test func theSecondAfterTheMoveHoldAddsTheSlide() async {
        let s = settle(swapped: false)
        let m = await model()
        let window = hostInStack(route(s, m))
        defer { window.isHidden = true }
        #expect(await eventually(within: .seconds(10)) { s.inFront })
        flags.moveHold = true
        #expect(await eventually(within: .seconds(10)) { !s.inFront && s.settling })
        flags.moveHold = false
        #expect(await eventually(within: .seconds(10)) { wait.started == 1 })
        #expect(wait.durations == [DecisionSettle.delay + DecisionSettle.pushAllowance], "counted from the end of the sheet's slide")
        wait.advance()
        #expect(await eventually(within: .seconds(10)) { !s.settling })
        flags.locked = true
        #expect(await eventually(within: .seconds(10)) { !s.inFront && s.settling })
        flags.locked = false
        #expect(await eventually(within: .seconds(10)) { wait.started == 2 })
        #expect(
            [DecisionSettle.delay, DecisionSettle.delay + DecisionSettle.pushAllowance].contains(wait.durations.last),
            "a second counts again after a lock"
        )
    }

    /// A reveal dealt with is not dealt with again: a later system Back to the screen reveals it live.
    @Test func aRevealAlreadyDealtWithDoesNotSettleAgainOnALaterBack() async {
        let s = settle(swapped: false)
        let m = await model()
        var host = ApprovalsHost()
        let flags = flags
        host.revealed = { flags.revealed }
        let window = hostInStack(ApprovalDetailRoute(
            m.state.key, swapped: false, approvals: fake, connections: FakeConnections(), host: host, settle: s, model: m
        ))
        defer { window.isHidden = true }
        #expect(await eventually(within: .seconds(10)) { s.inFront })
        flags.revealed += 1
        #expect(await eventually(within: .seconds(10)) { wait.started == 1 })
        wait.advance()
        #expect(await eventually(within: .seconds(10)) { !s.settling })
        flags.pushedOver = true
        #expect(await eventually(within: .seconds(10)) { !s.inFront })
        flags.pushedOver = false
        #expect(await eventually(within: .seconds(10)) { s.inFront })
        for _ in 0..<50 { await Task.yield() }
        #expect(!s.settling && wait.started == 1, "live again, no new second")
    }
}
#endif
