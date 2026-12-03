#if os(iOS)
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import VettIDData
import VettIDDataTesting
import VettIDOnboarding
import VettIDShell
@testable import VettIDShellUI
import VettIDUI

/// The approvals indicator the shell provides (ANDROID-PLAN §4 "The approvals indicator" 1, 2, 6, 8; IOS-PLAN §4.12): its
/// count follows the open approvals, none at 0, while held or due or at the app lock, none for votes, a tap opens the
/// Approvals list, and the drawer badge is the same count. Mirrors vettid-android `ShellApprovalsIndicatorTest`.
@MainActor
@Suite struct ShellApprovalsIndicatorTests {
    let repo = FakeVaultRepository(.unlocked)
    let connections = FakeConnections()
    let votes = FakeVotes()
    let approvals: FakeApprovals
    let model: ShellModel

    init() {
        approvals = FakeApprovals(connections: connections)
        model = ShellModel(account: repo, vault: repo, ownerChecks: repo)
    }

    func shell(
        gated: Bool = false, calls: ShellCalls? = nil, messages: (any MessagesRepository)? = nil, approvals own: FakeApprovals? = nil
    ) -> AppShell {
        let gate = OwnerCheckGate(gated: gated, warning: false, holdOff: false, notices: [], presenceUnrecorded: false)
        return AppShell(
            account: repo, vault: repo, ownerChecks: repo, credential: repo, profiles: repo, appLock: StillAppLock(),
            model: model, gate: gate, now: Date(), version: AppVersion(name: "2.0.0", build: 1), installedFrom: .apple,
            promptReason: "Unlock VettID", connections: connections, connectionRequests: connections, messages: messages,
            approvals: own ?? approvals, votes: votes, calls: calls
        ) {}
    }

    static func grant(_ id: String, conn: String, at: TimeInterval = 0, exp: Date? = nil) -> PendingApproval {
        .grant(GrantRequest(
            requestID: id, connectionID: conn, entries: [], uses: nil, expiresIn: nil, reason: nil,
            receivedAt: Date().addingTimeInterval(at), exp: exp
        ))
    }

    @Test func theCountFollowsTheOpenApprovals() {
        approvals.listed = [Self.grant("g1", conn: "c1")]
        #expect(shell().approvalsIndicator(locked: false)?.count == 1)
        approvals.listed += [Self.grant("g2", conn: "c2"), Self.grant("g3", conn: "c3")]
        #expect(shell().approvalsIndicator(locked: false)?.count == 3)
    }

    @Test func noneAtZeroWhileHeldOrDueOrAtTheAppLock() {
        #expect(shell().approvalsIndicator(locked: false) == nil)
        approvals.listed = [Self.grant("g1", conn: "c1")]
        #expect(shell(gated: true).approvalsIndicator(locked: false) == nil)
        #expect(shell().approvalsIndicator(locked: true) == nil)
        #expect(shell().approvalsIndicator(locked: false) != nil)
    }

    /// An open vote is the Votes badge's, never an approval.
    @Test func votesAreNotCounted() {
        votes.votes = [VoteSummary(proposalID: "p1", connectionID: "c1", title: "Adopt the budget", state: .open)]
        #expect(shell().approvalsIndicator(locked: false) == nil)
        #expect(shell().badges[.approvals] == 0)
    }

    /// Always the list, never the single request, even at 1 (6), from wherever the member is.
    @Test func aTapOpensTheApprovalsList() throws {
        approvals.listed = [Self.grant("g1", conn: "c1")]
        model.navigate(.messages)
        model.path = [.conversation("c1")]
        try #require(shell().approvalsIndicator(locked: false)).onTap()
        #expect(model.destination == .approvals && model.path.isEmpty)
    }

    /// The drawer's Approvals badge is the indicator's count (8): a batch is one, and an expired entry is not counted.
    @Test func theDrawerBadgeIsTheSameCount() {
        approvals.listed = [
            Self.grant("g1", conn: "c1"), Self.grant("g2", conn: "c1", at: 60),
            Self.grant("old", conn: "c2", exp: Date().addingTimeInterval(-1)),
        ]
        let s = shell()
        #expect(s.badges[.approvals] == 1 && s.approvalsIndicator(locked: false)?.count == 1)
    }

    /// None on Approvals itself, or on the screens of `INDICATOR_HIDDEN_ON`; every other screen gets the shell's.
    @Test func approvalsAndTheHiddenScreensGetNone() throws {
        approvals.listed = [Self.grant("g1", conn: "c1")]
        let s = shell()
        let i = try #require(s.indicator)
        model.navigate(.messages)
        #expect(s.rootIndicator(i) == i)
        model.navigate(.approvals)
        #expect(s.rootIndicator(i) == nil)
        #expect(s.detailIndicator(.approval("grant:g1"), i) == nil && s.detailIndicator(.transferOut, i) == nil)
        #expect(s.detailIndicator(.conversation("c1"), i) == i && s.detailIndicator(.connection("c1"), i) == i)
    }

    /// The call screen over the app hides it on every route, and it comes back once the screen is gone (vettid-android
    /// `hiddenUnderACall`).
    @Test func hiddenUnderACall() {
        approvals.listed = [Self.grant("g1", conn: "c1")]
        var shown = true
        let calls = ShellCalls(canCall: { true }, call: { _ in }, screenShown: { shown })
        #expect(shell(calls: calls).approvalsIndicator(locked: false) == nil)
        #expect(shell(calls: calls).indicator == nil)
        shown = false
        #expect(shell(calls: calls).approvalsIndicator(locked: false) != nil)
        #expect(shell().approvalsIndicator(locked: false) != nil, "no calls: never hidden by one")
    }

    /// The clock starts again when its points change and on a return from the background, not when the app is only inactive.
    @Test func theClockRestartsOnNewPointsAndAReturnFromTheBackground() {
        let p = [Date(timeIntervalSince1970: 100)]
        #expect(ApprovalsClock.key(p, .active) == ApprovalsClock.key(p, .inactive))
        #expect(ApprovalsClock.key(p, .active) != ApprovalsClock.key(p, .background))
        #expect(ApprovalsClock.key(p, .active) != ApprovalsClock.key(p + [Date(timeIntervalSince1970: 200)], .active))
    }

    /// A change of the wall clock while the app is in front starts it again (it counts from the old time otherwise).
    @Test func theClockRestartsOnAChangeOfTheWallClock() {
        let p = [Date(timeIntervalSince1970: 100)]
        #expect(ApprovalsClock.key(p, .active, timeChanges: 0) != ApprovalsClock.key(p, .active, timeChanges: 1))
        #expect(ApprovalsClock.key(p, .active, timeChanges: 1) == ApprovalsClock.key(p, .inactive, timeChanges: 1))
    }

    /// Time-critical: the soonest entry's connection by its title, bidi-isolated, and its deadline.
    @Test func aTimeCriticalEntryIsNamedByItsConnection() throws {
        var c = ConnectionInfo(id: "c1", name: "", state: .active)
        c.firstName = "Sam"
        c.lastName = "Lee"
        connections.connections = [c]
        let exp = Date().addingTimeInterval(60)
        approvals.listed = [Self.grant("g1", conn: "c1", exp: exp)]
        let i = try #require(shell().approvalsIndicator(locked: false))
        #expect(i.critical && i.urgent && i.deadline == exp && i.label == "\u{2068}Sam Lee\u{2069}")
    }

    // MARK: through the drawn shell

    /// The shell drawn in a window. [phase]: a test's window has no scene, so its phase is the test's.
    private func drawn(_ shell: AppShell, phase: ScenePhase = .active) -> UIWindow {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let root = shell.vettIDTheme(.light).environment(\.scenePhase, phase)
        window.rootViewController = UIHostingController(rootView: root)
        window.isHidden = false
        return window
    }

    /// The top bar of the window as drawn: where the indicator is.
    private func topBar(_ window: UIWindow) -> [UInt8] {
        window.layoutIfNeeded()
        let w = 390, h = 140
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
        return data
    }

    /// An entry with an `exp` stops counting once the shell's clock passes it, with no new read: the indicator goes, and the
    /// top bar is what it is with no approvals at all.
    @Test func anEntryDropsByTimeThroughTheShell() async {
        model.navigate(.messages)
        let none = drawn(shell(approvals: FakeApprovals(connections: connections)))
        defer { none.isHidden = true }
        approvals.listed = [Self.grant("g1", conn: "c1", exp: Date().addingTimeInterval(2))]
        let window = drawn(shell())
        defer { window.isHidden = true }
        _ = await eventually(within: .seconds(10)) { topBar(window) != topBar(none) }
        #expect(topBar(window) != topBar(none), "it counts first")
        #expect(await eventually(within: .seconds(15)) { topBar(window) == topBar(none) }, "the clock drops it")
    }

    /// Backgrounded, the shell's clock does not run: an entry past its deadline is still counted until the app is back
    /// (vettid-android `noTickWhileTheScreenIsBehind`).
    @Test func nothingTicksInTheBackground() async {
        model.navigate(.messages)
        let none = drawn(shell(approvals: FakeApprovals(connections: connections)))
        defer { none.isHidden = true }
        approvals.listed = [Self.grant("g1", conn: "c1", exp: Date().addingTimeInterval(1))]
        let window = drawn(shell(), phase: .background)
        defer { window.isHidden = true }
        _ = await eventually(within: .seconds(10)) { topBar(window) != topBar(none) }
        try? await Task.sleep(for: .seconds(4))
        #expect(topBar(window) != topBar(none), "no tick moved the time past the deadline")
    }
}
#endif
