#if os(iOS)
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import VettIDApprovals
@testable import VettIDData
import VettIDDataTesting
import VettIDOnboarding
@testable import VettIDShell
@testable import VettIDShellUI
import VettIDUI

/// The shell's part in a released system choice (IOS-PLAN 0.1.95 §4.12): the banner offers the request's in-app banner again
/// at its next update, and a release changes nothing the shell reads but the banner's ``ArrivalBanner/revision``. That change
/// alone makes the shell update the banner, so the banner shows with nothing else happening.
@MainActor
@Suite(.serialized) struct ShellArrivalReofferTests {
    let repo = FakeVaultRepository(.unlocked)
    let connections = FakeConnections()
    let approvals: FakeApprovals
    let model: ShellModel

    init() {
        approvals = FakeApprovals(connections: connections)
        model = ShellModel(account: repo, vault: repo, ownerChecks: repo)
    }

    static let signin = "connection.authenticate.requested"

    /// The shell in a window, drawn once, so that its trigger has a first value: a change of it after that calls the update.
    private func hosted(_ arrivals: ArrivalBanner) async -> UIWindow {
        let gate = OwnerCheckGate(gated: false, warning: false, holdOff: false, notices: [], presenceUnrecorded: false)
        let shell = AppShell(
            account: repo, vault: repo, ownerChecks: repo, credential: repo, profiles: repo, appLock: StillAppLock(),
            model: model, gate: gate, now: Date(), version: AppVersion(name: "2.0.0", build: 1), installedFrom: .apple,
            promptReason: "Unlock VettID", connections: connections, connectionRequests: connections, approvals: approvals,
            arrivals: arrivals
        ) {}
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        // A window of a test has no scene: its phase is the test's.
        window.rootViewController = UIHostingController(rootView: shell.vettIDTheme(.light).environment(\.scenePhase, .active))
        window.isHidden = false
        window.layoutIfNeeded()
        try? await Task.sleep(for: .milliseconds(200))
        return window
    }

    /// A request arrives on the Approvals list (its system banner, the arrival kept as its fallback), the member goes to another
    /// screen, and the request's notification is then replaced before it was handed over: nothing the shell reads changes
    /// but the banner's revision, and the in-app banner shows.
    @Test func aReleaseAloneBringsTheInAppBanner() async {
        approvals.listed = [.authentication(AuthenticationRequest(
            requestID: "a1", connectionID: "c1", context: nil, receivedAt: Date(), exp: nil, purpose: .signin
        ))]
        model.navigate(.approvals)
        let arrivals = ArrivalBanner(taps: NotificationOpenInbox())
        let window = await hosted(arrivals)
        defer { window.isHidden = true }
        arrivals.arrived(kind: Self.signin, ref: "a1", itemID: "i1")
        // The revision alone changed: the shell's update keeps the arrival on the Approvals list.
        #expect(await eventually(within: .seconds(10)) { arrivals.fallbackKeys == ["auth:a1"] }, "kept on the Approvals list")
        model.navigate(.messages)
        #expect(await eventually(within: .seconds(10)) { arrivals.choices.gatesOpen == true }, "the shell updated on leaving")
        #expect(arrivals.current == nil)
        let revision = arrivals.revision
        final class Reads { var count = 0 }
        let reads = Reads()
        let answer = await arrivals.choices.answer(
            BannerChoices.Note(kind: Self.signin, ref: "a1", connectionID: "c1"), blocked: { false }, active: { true },
            posted: {
                reads.count += 1
                return reads.count < 2
            }
        )
        #expect(answer == .remove, "replaced before the handoff")
        #expect(arrivals.revision == revision + 1)
        #expect(await eventually(within: .seconds(10)) { arrivals.current?.arrival.key == "auth:a1" })
    }
}
#endif
