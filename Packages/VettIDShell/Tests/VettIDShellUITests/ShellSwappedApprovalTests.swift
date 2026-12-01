#if os(iOS)
import Foundation
import SwiftUI
import Testing
import UIKit
import VettIDApprovals
import VettIDData
import VettIDDataTesting
import VettIDOnboarding
import VettIDShell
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

    private func shell(_ route: ShellRoute, model: ShellModel? = nil) -> AppShell {
        let model = model ?? ShellModel(account: repo, vault: repo, ownerChecks: repo)
        model.navigate(.approvals)
        model.path = [route]
        let gate = OwnerCheckGate(gated: false, warning: false, holdOff: false, notices: [], presenceUnrecorded: false)
        return AppShell(
            account: repo, vault: repo, ownerChecks: repo, credential: repo, profiles: repo, appLock: StillAppLock(),
            model: model, gate: gate, now: Date(), version: AppVersion(name: "2.0.0", build: 1), installedFrom: .apple,
            promptReason: "Unlock VettID", connections: connections, connectionRequests: connections, approvals: approvals
        ) {}
    }

    /// The Approvals list opens a request live, even over another request's screen.
    @Test func theListOpensARequestLive() {
        let s = shell(.approval("connection:p0"))
        s.approvalsHost.onOpen("connection:p1")
        #expect(s.model.path == [.approval("connection:p0"), .approval("connection:p1", swapped: false)])
    }

    /// [wait]: the screens' second is its virtual time, not the clock's, given through the environment.
    private func hosted(_ route: ShellRoute, model: ShellModel? = nil, wait: ManualWait) -> UIWindow {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        // A window of a test has no scene: its phase is the test's.
        let root = shell(route, model: model).vettIDTheme(.light).environment(\.scenePhase, .active)
            .environment(\.vettIDDecisionSettleSleep) { await wait.sleep($0) }
        window.rootViewController = UIHostingController(rootView: root)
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
            #expect(wait.durations == [DecisionSettle.delay + DecisionSettle.pushAllowance], "counted from the end of the slide-in")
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
}
#endif
