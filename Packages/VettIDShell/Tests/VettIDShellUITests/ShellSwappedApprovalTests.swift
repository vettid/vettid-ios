#if os(iOS)
import Foundation
import SwiftUI
import Testing
import Observation
import UIKit
import VettIDApprovals
import VettIDData
import VettIDDataTesting
import VettIDOnboarding
@testable import VettIDShell
@testable import VettIDShellUI
import VettIDUI
import VettIDVault

/// The shell hands a route's `swapped` mark to the request's screen: a swapped-in screen draws its buttons disabled in its
/// first second in front, any other opening draws them live.
@MainActor
@Suite(.serialized) struct ShellSwappedApprovalTests {
    let repo = FakeVaultRepository(.unlocked)
    let connections = FakeConnections()
    let approvals: FakeApprovals

    init() {
        approvals = FakeApprovals(connections: connections)
        let request = ConnectionRequest(pendingID: "p1", sas: "123456", remote: false, name: "Ada Lovelace", receivedAt: Date(), exp: nil)
        connections.requests = [.incoming(request)]
    }

    private func shell(_ route: ShellRoute, model: ShellModel? = nil, calls: ShellCalls? = nil, path: [ShellRoute]? = nil) -> AppShell {
        let model = model ?? ShellModel(account: repo, vault: repo, ownerChecks: repo)
        model.navigate(.approvals)
        model.path = path ?? [route]
        let gate = OwnerCheckGate(gated: false, warning: false, holdOff: false, notices: [], presenceUnrecorded: false)
        return AppShell(
            account: repo, vault: repo, ownerChecks: repo, credential: repo, profiles: repo, appLock: StillAppLock(),
            model: model, gate: gate, now: Date(), version: AppVersion(name: "2.0.0", build: 1), installedFrom: .apple,
            promptReason: "Unlock VettID", connections: connections, connectionRequests: connections, approvals: approvals, calls: calls
        ) {}
    }

    /// The Approvals list opens a request live, even over another request's screen.
    @Test func theListOpensARequestLive() {
        let s = shell(.approval("connection:p0"))
        s.approvalsHost.onOpen("connection:p1")
        #expect(s.model.path == [.approval("connection:p0"), .approval("connection:p1", swapped: false)])
    }

    /// [wait]: the screens' second is its virtual time, not the clock's, given through the environment.
    private func hosted(
        _ route: ShellRoute, model: ShellModel? = nil, calls: ShellCalls? = nil, hold: MoveHold? = nil,
        scope: FakeVaultRepository? = nil, path: [ShellRoute]? = nil, wait: ManualWait
    ) -> UIWindow {
        // The move's sheet needs a window of the app's scene to be presented; the other tests' windows have none.
        let scene = scope == nil ? nil : UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let window = scene.map { UIWindow(windowScene: $0) } ?? UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        // A window of a test has no scene: its phase is the test's.
        let root = shell(route, model: model, calls: calls, path: path).vettIDTheme(.light).environment(\.scenePhase, .active)
            .environment(\.vettIDDecisionSettleSleep) { await wait.sleep($0) }
        let held = HoldHarness(hold: hold ?? MoveHold(), content: root)
        if let scope {
            // The notices above it, with the move's sheet open: the cover is the scope's.
            let covered = MoveHoldScope(vault: scope, phase: .unlocked, sheetOpen: true) { root }
            window.rootViewController = UIHostingController(rootView: covered)
        } else {
            window.rootViewController = UIHostingController(rootView: held)
        }
        window.isHidden = false
        return window
    }

    /// The bottom of the window as drawn: where the request's buttons are.
    private func bottom(_ window: UIWindow) -> [UInt8] {
        window.layoutIfNeeded()
        let w = 390, h = 844
        var data = [UInt8](repeating: 0, count: w * h * 4)
        data.withUnsafeMutableBytes { raw in
            guard let ctx = CGContext(
                data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return }
            ctx.translateBy(x: 0, y: CGFloat(h))
            ctx.scaleBy(x: 1, y: -1)
            window.layer.render(in: ctx)
        }
        return Array(data[(660 * w * 4)...])
    }

    /// The request's screen reads its request on appearing: until its buttons are drawn.
    private func drawn(_ window: UIWindow) async -> [UInt8] {
        var shot = bottom(window)
        _ = await eventually {
            shot = bottom(window)
            return Set(shot).count > 2
        }
        return shot
    }

    @Test func aSwappedInRouteDrawsItsButtonsDisabledUntilItsSecondPassesAndTheOthersLive() async {
        let wait = ManualWait()
        do {
            let live = hosted(.approval("connection:p1"), wait: wait)
            let explicit = hosted(.approval("connection:p1", swapped: false), wait: wait)
            defer { live.isHidden = true; explicit.isHidden = true }
            let liveShot = await drawn(live)
            #expect(await drawn(explicit) == liveShot && wait.started == 0, "not swapped in: live, and no second counted")
            let swapped = hosted(.approval("connection:p1", swapped: true), wait: wait)
            defer { swapped.isHidden = true }
            #expect(await eventually(within: .seconds(10)) { wait.started == 1 }, "the second starts once the screen is in front")
            #expect(wait.durations == [DecisionSettle.delay + DecisionSettle.pushAllowance], "counted from the end of the slide")
            #expect(await drawn(swapped) != liveShot, "the swapped-in screen is settling")
            wait.advance()
            #expect(await eventually(within: .seconds(10)) { bottom(swapped) == liveShot }, "and live after its second")
        }
    }

    /// A screen the shell puts over the request (the member-asked check, the account sheet) keeps the second from counting.
    @Test(arguments: [true, false])
    func anOverlayOverTheShellKeepsTheSecondFromRunning(asked: Bool) async {
        let wait = ManualWait()
        do {
            let model = ShellModel(account: repo, vault: repo, ownerChecks: repo)
            if asked { model.ownerCheck(holdOff: false) } else { model.showAccount = true }
            let window = hosted(.approval("connection:p1", swapped: true), model: model, wait: wait)
            defer { window.isHidden = true }
            // Another request's screen on a second window shows when the first has had its turns: the same turns pass here.
            let control = hosted(.approval("connection:p1", swapped: true), wait: wait)
            defer { control.isHidden = true }
            #expect(await eventually(within: .seconds(10)) { wait.started == 1 }, "the control's second starts")
            for _ in 0..<50 { await Task.yield() }
            #expect(wait.started == 1, "the overlaid screen's has not")
            if asked { model.ownerCheckDone() } else { model.showAccount = false }
            #expect(await eventually(within: .seconds(10)) { wait.started == 2 }, "it starts once the overlay is gone")
        }
    }

    /// A request opened as the app lock or the daily check lifted settles too, whatever the route's other mark.
    @Test func aRouteOpenedAfterACoverCountsItsSecond() async {
        let wait = ManualWait()
        let window = hosted(.approval("connection:p1", afterCover: true), wait: wait)
        defer { window.isHidden = true }
        #expect(await eventually(within: .seconds(10)) { wait.started == 1 }, "the second starts once the screen is in front")
        #expect(wait.durations == [DecisionSettle.delay + DecisionSettle.pushAllowance])
    }

    /// The release gate drops the shell and keeps its path: a plain request screen in it comes back settling.
    @Test func aRequestScreenOpenBeforeTheGateComesBackSettling() async {
        let wait = ManualWait()
        let model = ShellModel(account: repo, vault: repo, ownerChecks: repo)
        model.path = [.approval("connection:p1")]
        let before = hosted(model.path[0], model: model, wait: wait)
        let liveShot = await drawn(before)
        #expect(wait.started == 0, "live while the shell is up")
        before.isHidden = true
        // The window is gone, not only hidden: the path's change below reaches no screen of it.
        before.rootViewController = nil
        // The gate replaces the shell, and marks the screens its path keeps.
        model.markApprovalsCovered()
        #expect(model.path == [.approval("connection:p1", afterCover: true)])
        let after = hosted(model.path[0], model: model, wait: wait)
        defer { after.isHidden = true }
        #expect(await eventually(within: .seconds(10)) { wait.started == 1 }, "its second counts")
        #expect(await drawn(after) != liveShot, "the first render is settling")
        wait.advance()
        #expect(await eventually(within: .seconds(10)) { bottom(after) == liveShot }, "live after it")
    }

    /// Whether "Finish the move" holds the app, as the root feeds it to the shell.
    @MainActor @Observable final class MoveHold { var finishing = false }

    private struct HoldHarness<Content: View>: View {
        let hold: MoveHold
        let content: Content
        var body: some View { content.modifier(MoveHoldCover(holding: hold.finishing)) }
    }

    /// Whether the app's call window is shown, as the app's calls feed it (`ShellCalls.screenShown`).
    @MainActor @Observable final class CallWindow { var shown = false }

    /// The app's call window over a swapped-in screen takes its decisions away at once and counts a new, plain second once it
    /// is gone.
    @Test func aCallWindowShownOverASwappedScreenArmsItsSecondAgain() async {
        let wait = ManualWait()
        let call = CallWindow()
        let calls = ShellCalls(canCall: { true }, call: { _ in }, screenShown: { call.shown })
        let control = hosted(.approval("connection:p1"), wait: wait)
        let window = hosted(.approval("connection:p1", swapped: true), calls: calls, wait: wait)
        defer { control.isHidden = true; window.isHidden = true }
        let live = await drawn(control)
        #expect(await eventually(within: .seconds(10)) { wait.started == 1 })
        wait.advance()
        #expect(await eventually(within: .seconds(10)) { bottom(window) == live }, "live after its first second")
        call.shown = true
        #expect(await eventually(within: .seconds(10)) { bottom(window) != live }, "the call window takes the decisions away")
        #expect(wait.started == 1, "and no second counts under it")
        call.shown = false
        #expect(await eventually(within: .seconds(10)) { wait.started == 2 }, "gone: a new second")
        #expect(wait.durations.last == DecisionSettle.delay, "a plain second")
        wait.advance()
        #expect(await eventually(within: .seconds(10)) { bottom(window) == live }, "live again after it")
    }

    /// "Finish the move" holds the app under a request screen that is open: it settles as the hold begins, counts no second under
    /// it, and is drawn settling in its first frame after it, then live after its second.
    @Test func aRequestOpenUnderTheMoveHoldSettlesFromItsFirstFrameAfterIt() async {
        let wait = ManualWait()
        let hold = MoveHold()
        let window = hosted(.approval("connection:p1"), hold: hold, wait: wait)
        defer { window.isHidden = true }
        let live = await drawn(window)
        #expect(wait.started == 0, "live while it is open")
        hold.finishing = true
        #expect(await eventually(within: .seconds(10)) { bottom(window) != live }, "settling under the hold")
        for _ in 0..<50 { await Task.yield() }
        #expect(wait.started == 0, "no second counts under the hold")
        hold.finishing = false
        #expect(bottom(window) != live, "the first frame after the hold is settling")
        #expect(await eventually(within: .seconds(10)) { wait.started == 1 }, "its second counts once the hold is gone")
        wait.advance()
        #expect(await eventually(within: .seconds(10)) { bottom(window) == live }, "and it is live after it")
    }

    /// The move's sheet stays up after the hold ends (a failure is said in it): the cover lasts while it is up, so the second
    /// counts only once the request is really in front.
    @Test func aRequestOpenUnderTheMoveSheetCountsNoSecondUntilItIsGone() async {
        let wait = ManualWait()
        repo.finishMovePending = true
        defer { repo.finishMovePending = false }
        let window = hosted(.approval("connection:p1"), scope: repo, wait: wait)
        defer { window.isHidden = true }
        #expect(await eventually(within: .seconds(10)) { window.rootViewController?.presentedViewController != nil }, "the sheet is up")
        for _ in 0..<100 { await Task.yield() }
        #expect(wait.started == 0, "no second counts under the sheet")
        repo.finishMovePending = false
        #expect(await eventually(within: .seconds(10)) { wait.started == 1 }, "its second counts once the sheet is gone")
    }

    /// What a view under the move's cover reads of the environment.
    @MainActor final class CoverReading { var locked: Bool?; var moveHold: Bool? }

    private struct CoverProbe: View {
        let reading: CoverReading
        @Environment(\.vettIDLocked) private var locked
        @Environment(\.vettIDMoveHold) private var moveHold

        var body: some View {
            Color.clear.onAppear {
                reading.locked = locked
                reading.moveHold = moveHold
            }
        }
    }

    private func reading(_ holding: Bool) async -> CoverReading {
        let reading = CoverReading()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = UIHostingController(rootView: CoverProbe(reading: reading).modifier(MoveHoldCover(holding: holding)))
        window.isHidden = false
        defer { window.isHidden = true }
        _ = await eventually(within: .seconds(10)) { reading.moveHold != nil }
        return reading
    }

    /// The hold is its own value: it never reads as the app lock, whose cover mutes and hides the screens.
    @Test func theMoveHoldStaysOutOfTheAppLocksValue() async {
        let held = await reading(true)
        #expect(held.moveHold == true && held.locked == false)
        let free = await reading(false)
        #expect(free.moveHold == false && free.locked == false)
    }

    /// The scope holds while the vault is finishing the move, with no sheet up.
    @Test(arguments: [true, false])
    func theScopeHoldsWhileTheVaultIsFinishingTheMoveWithNoSheetUp(finishing: Bool) async {
        let reading = CoverReading()
        let vault = FakeVaultRepository(.unlocked)
        vault.finishingMove = finishing
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = UIHostingController(
            rootView: MoveHoldScope(vault: vault, phase: .unlocked) { CoverProbe(reading: reading) }
        )
        window.isHidden = false
        defer { window.isHidden = true }
        #expect(await eventually(within: .seconds(10)) { reading.moveHold != nil })
        #expect(window.rootViewController?.presentedViewController == nil, "no sheet is up")
        #expect(reading.moveHold == finishing && reading.locked == false)
    }

    /// A request answered on top of another one's screen: the real stack keeps the revealed screen, which the count arms, so a
    /// second starts for it (the one on top is gone) and it is drawn settling, then live. (Slow: the stack's pop takes a while in a
    /// window of a test.)
    @Test func aRequestAnsweredOnTopRevealsTheOneUnderItSettling() async {
        let wait = ManualWait()
        let model = ShellModel(account: repo, vault: repo, ownerChecks: repo)
        let window = hosted(.approval("connection:p1"), model: model, wait: wait)
        defer { window.isHidden = true }
        let live = await drawn(window)
        #expect(wait.started == 0, "live while it is the only screen")
        let top = ShellRoute.approval("connection:p0", swapped: true)
        model.path.append(top)
        #expect(await eventually(within: .seconds(30)) { wait.started == 1 }, "the swapped screen on top counts its second")
        wait.advance()
        for _ in 0..<50 { await Task.yield() }
        let before = wait.started
        model.close(top)
        #expect(model.path == [.approval("connection:p1")] && model.revealed == ["connection:p1": 1])
        #expect(await eventually(within: .seconds(60)) { wait.started > before }, "a second starts for the revealed request")
        #expect(await eventually(within: .seconds(30)) { bottom(window) != live }, "its decisions are drawn settling")
        // The stack's pop hides and shows the revealed screen once more (slowly, in a window of a test, and at times after the
        // advance): its second starts again in front. Every second it starts is advanced; at most that one more may start.
        #expect(await eventually(within: .seconds(30)) { wait.advance(); return bottom(window) == live }, "and live after it")
        try? await Task.sleep(for: .seconds(1))
        #expect(bottom(window) == live, "it stays live")
        #expect(wait.started - before <= 2, "its own second and at most one more from the stack's hide and show")
    }

    /// The screen's own route is what an answered request closes.
    @Test func aRequestsHostClosesItsOwnRouteNotTheTop() {
        let a = ShellRoute.approval("connection:p0")
        let s = shell(a)
        s.model.path = [a, .approval("connection:p1", swapped: true)]
        _ = s.approvalsHost(closing: a).onClose?()
        #expect(s.model.path == [.approval("connection:p1", swapped: true)])
        #expect(s.approvalsHost.onClose == nil, "the list's host keeps Back as its close")
    }

    private func pushIDs(_ model: ShellModel) -> [Int] {
        model.path.compactMap { if case .approval(_, _, _, let id) = $0 { id.value } else { nil } }
    }

    /// A notification tap onto an open request pushes a copy of it over the screen in front: `[A, N, A]`. The copies are equal
    /// routes, yet each keeps its own push id through the rendered stack, which writes no stale or swapped id back into the path
    /// before or after a close, and the model's close of the lower copy removes the lower one and leaves the top one (the
    /// reverse case too). The close is the model's: a rendered copy's own host (its Close button) cannot be driven from a test
    /// without a change to the screen, so this does not tap it.
    @Test(arguments: [true, false])
    func theRealStackKeepsEachCopysOwnPushThroughRenderingAndCloses(lowerFirst: Bool) async {
        let wait = ManualWait()
        let model = ShellModel(account: repo, vault: repo, ownerChecks: repo)
        model.push(.approval("connection:p1"))
        model.push(.approval("connection:p0"))
        model.push(.approval("connection:p1"))
        let ids = pushIDs(model)
        #expect(ids.count == 3 && Set(ids).count == 3 && model.path[0] == model.path[2])
        let window = hosted(model.path[0], model: model, path: model.path, wait: wait)
        defer { window.isHidden = true }
        let shot = await drawn(window)
        try? await Task.sleep(for: .seconds(1))
        #expect(pushIDs(model) == ids, "the stack wrote no other id into the path")
        let lower = model.path[0], top = model.path[2]
        let left: [Int]
        if lowerFirst {
            #expect(model.close(lower))
            left = [ids[1], ids[2]]
            #expect(model.path.last == top && model.revealed.isEmpty, "the top copy stays")
        } else {
            #expect(model.close(top))
            left = [ids[0], ids[1]]
            #expect(model.path.first == lower && model.revealed == ["connection:p0": 1], "the request under the top copy settles")
        }
        #expect(pushIDs(model) == left, "the right copy is gone")
        // The stack takes the new path in: it draws again, and writes nothing back (the exact ids, not a count).
        #expect(await drawn(window).count == shot.count, "it still draws")
        try? await Task.sleep(for: .seconds(1))
        #expect(pushIDs(model) == left, "the stack wrote no other id into the path after the close")
    }
}
#endif
