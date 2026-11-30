#if os(iOS)
import Foundation
import SwiftUI
import Testing
import UIKit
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

    private func shell(_ route: ShellRoute) -> AppShell {
        let model = ShellModel(account: repo, vault: repo, ownerChecks: repo)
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

    /// The bottom of the screen as drawn once the request's screen shows its buttons.
    private func bottom(_ route: ShellRoute) async -> [UInt8] {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = UIHostingController(rootView: shell(route).vettIDTheme(.light))
        window.isHidden = false
        defer { window.isHidden = true }
        let w = 390, h = 844
        func draw() -> [UInt8] {
            window.layoutIfNeeded()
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
        var shot = draw()
        // The request's screen reads its request on appearing: until its buttons are drawn.
        _ = await eventually {
            shot = draw()
            return Set(shot).count > 2
        }
        return shot
    }

    @Test func aSwappedInRouteDrawsItsButtonsDisabledAndTheOthersLive() async {
        let swapped = await bottom(.approval("connection:p1", swapped: true))
        let live = await bottom(.approval("connection:p1"))
        let explicit = await bottom(.approval("connection:p1", swapped: false))
        #expect(swapped != live, "the swapped-in screen is settling")
        #expect(live == explicit)
    }
}
#endif
