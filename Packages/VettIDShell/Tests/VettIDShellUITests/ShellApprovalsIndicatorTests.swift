#if os(iOS)
import Foundation
import Observation
import SwiftUI
import Testing
import UIKit
@testable import VettIDData
import VettIDApprovals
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
        gated: Bool = false, calls: ShellCalls? = nil, withApprovals: Bool = true, approvals own: FakeApprovals? = nil,
        messages: FakeMessages? = nil
    ) -> AppShell {
        let gate = OwnerCheckGate(gated: gated, warning: false, holdOff: false, notices: [], presenceUnrecorded: false)
        return AppShell(
            account: repo, vault: repo, ownerChecks: repo, credential: repo, profiles: repo, appLock: StillAppLock(),
            model: model, gate: gate, now: Date(), version: AppVersion(name: "2.0.0", build: 1), installedFrom: .apple,
            promptReason: "Unlock VettID", connections: connections, connectionRequests: connections,
            messages: messages, approvals: withApprovals ? (own ?? approvals) : nil, votes: votes, calls: calls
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

    /// The Messages badge counts the conversations with unread messages, never a service's (Messages does not list services),
    /// as vettid-android's `ShellViewModel`.
    @Test func theMessagesBadgeCountsNoService() {
        let messages = FakeMessages()
        var service = ConnectionInfo(id: "svc", name: "", state: .active)
        service.isService = true
        messages.connections = [ConnectionInfo(id: "c1", name: "", state: .active), service]
        messages.byConnection = [
            "c1": [MessageInfo(connectionID: "c1", messageID: "m1", outgoing: false, text: "Hi", sentAt: Date(), read: false)],
            "svc": [MessageInfo(connectionID: "svc", messageID: "m2", outgoing: false, text: "Hi", sentAt: Date(), read: false)],
        ]
        #expect(messages.conversations.allSatisfy { $0.unread == 1 })
        #expect(shell(messages: messages).badges[.messages] == 1)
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

    /// The clock starts again when its points change and on a return from the background, not when the app is only inactive.
    @Test func theClockRestartsOnNewPointsAndAReturnFromTheBackground() {
        let p = [Date(timeIntervalSince1970: 100)]
        #expect(ApprovalsClock.key(p, .active) == ApprovalsClock.key(p, .inactive))
        #expect(ApprovalsClock.key(p, .active) != ApprovalsClock.key(p, .background))
        #expect(ApprovalsClock.key(p, .active) != ApprovalsClock.key(p + [Date(timeIntervalSince1970: 200)], .active))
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

    /// The banner for a new time-critical request shows only on another screen (ANDROID-PLAN §4 "The approvals indicator" 7, 8):
    /// not on Approvals, a request or a full-screen flow, not held or due, not at the app lock, not while the app is not active.
    @Test func theBannerMayShowOnlyOnAnotherScreen() {
        model.navigate(.messages)
        #expect(shell().arrivalGates(locked: false, active: true).mayShow)
        model.path = [.conversation("c1")]
        #expect(shell().arrivalGates(locked: false, active: true).mayShow)
        #expect(!shell(gated: true).arrivalGates(locked: false, active: true).mayShow)
        #expect(!shell().arrivalGates(locked: true, active: true).mayShow)
        #expect(!shell().arrivalGates(locked: false, active: false).mayShow)
        model.path = [.approval("auth:a1")]
        #expect(!shell().arrivalGates(locked: false, active: true).mayShow)
        model.path = [.transferOut]
        #expect(!shell().arrivalGates(locked: false, active: true).mayShow)
        model.navigate(.approvals)
        #expect(!shell().arrivalGates(locked: false, active: true).mayShow)
        // A screen pushed over Approvals is another screen.
        model.path = [.conversation("c1")]
        #expect(shell().arrivalGates(locked: false, active: true).mayShow)
    }

    @Test func theBannerIsNotShownOverTheAccountSheetOrAnAskedCheck() {
        model.navigate(.messages)
        model.showAccount = true
        #expect(!shell().arrivalGates(locked: false, active: true).mayShow)
        model.showAccount = false
        model.checkCovers = true
        #expect(!shell().arrivalGates(locked: false, active: true).mayShow)
    }

    /// The screens the indicator hides on are the screens the banner is not shown on: a photo, pairing, the scanner
    /// are blocked; the invitation's own screen is another screen.
    @Test func theFullScreenFlowsAreBlockedAndTheInviteIsNot() {
        model.navigate(.messages)
        let blockedRoutes: [ShellRoute] = [
            .photo(connectionID: "c1", messageID: "m1"), .pair(held: false, desktop: false),
            .pair(held: true, desktop: true), .connect(.scan),
        ]
        for blocked in blockedRoutes {
            model.path = [blocked]
            #expect(!shell().arrivalGates(locked: false, active: true).mayShow, "\(blocked)")
        }
        model.path = [.connect(.invite)]
        #expect(shell().arrivalGates(locked: false, active: true).mayShow)
    }

    @Test func noBannerWithoutApprovalsOrWhileTheCallScreenIsUp() {
        model.navigate(.messages)
        #expect(!shell(withApprovals: false).arrivalGates(locked: false, active: true).mayShow)
        let up = ShellCalls(canCall: { true }, call: { _ in }, screenShown: { true })
        let down = ShellCalls(canCall: { true }, call: { _ in }, screenShown: { false })
        #expect(!shell(calls: up).arrivalGates(locked: false, active: true).mayShow)
        #expect(shell(calls: down).arrivalGates(locked: false, active: true).mayShow)
    }

    // MARK: through the drawn shell

    /// The time the approvals clock reads, moved by hand.
    final class FakeNow: @unchecked Sendable {
        private let lock = NSLock()
        private var date: Date
        init(_ date: Date) { self.date = date }
        var value: Date {
            get { lock.withLock { date } }
            set { lock.withLock { date = newValue } }
        }
    }

    /// Whether the app's call screen is shown, as the app's calls feed it (`ShellCalls.screenShown`).
    @Observable final class CallWindow { var shown = false }

    /// The shell drawn in a window. [phase]: a test's window has no scene, so its phase is the test's. [now] and [wait]: the
    /// approvals clock's time and sleep, by hand.
    private func drawn(_ shell: AppShell, phase: ScenePhase = .active, now: FakeNow? = nil, wait: ManualWait? = nil) -> UIWindow {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let clock = DeadlineClock(now: { now?.value ?? Date() }, sleep: { seconds in
            if let wait { await wait.sleep(.seconds(seconds)) } else { try await Task.sleep(for: .seconds(seconds)) }
        })
        let root = shell.vettIDTheme(.light).environment(\.scenePhase, phase).environment(\.vettIDApprovalsClock, clock)
        window.rootViewController = UIHostingController(rootView: root)
        window.isHidden = false
        return window
    }

    /// A shell with no approvals at all, on the same screen: what the top bar is with no indicator.
    private func control(now: FakeNow? = nil, wait: ManualWait? = nil) -> UIWindow {
        model.navigate(.messages)
        return drawn(shell(approvals: FakeApprovals(connections: connections)), now: now, wait: wait)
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

    /// The call screen over the app hides it on every route, and it comes back once the screen is gone, on a shell that stays
    /// drawn (vettid-android `hiddenUnderACall`).
    @Test func hiddenUnderACall() async {
        let none = control()
        defer { none.isHidden = true }
        approvals.listed = [Self.grant("g1", conn: "c1")]
        let call = CallWindow()
        let calls = ShellCalls(canCall: { true }, call: { _ in }, screenShown: { call.shown })
        let window = drawn(shell(calls: calls))
        defer { window.isHidden = true }
        #expect(await eventually(within: .seconds(10)) { topBar(window) != topBar(none) }, "it shows")
        call.shown = true
        #expect(await eventually(within: .seconds(10)) { topBar(window) == topBar(none) }, "the call screen hides it")
        call.shown = false
        #expect(await eventually(within: .seconds(10)) { topBar(window) != topBar(none) }, "it is back once the screen is gone")
    }

    /// An entry with an `exp` stops counting once the shell's clock passes it, with no new read: the indicator goes, and the
    /// top bar is what it is with no approvals at all. The clock's time and sleep are the test's own.
    @Test func anEntryDropsByTimeThroughTheShell() async {
        let base = Date()
        let now = FakeNow(base)
        let wait = ManualWait()
        let none = control(now: now, wait: wait)
        defer { none.isHidden = true }
        approvals.listed = [Self.grant("g1", conn: "c1", exp: base.addingTimeInterval(10))]
        let window = drawn(shell(), now: now, wait: wait)
        defer { window.isHidden = true }
        #expect(await eventually(within: .seconds(10)) { topBar(window) != topBar(none) && wait.started >= 1 }, "it counts first")
        now.value = base.addingTimeInterval(11)
        wait.advance()
        #expect(await eventually(within: .seconds(10)) { topBar(window) == topBar(none) }, "the clock drops it")
    }

    /// A change of the wall clock while the app is in front restarts the clock: it reads the time again, through the real
    /// notification, and an entry that the new time has passed goes.
    @Test func aChangeOfTheWallClockRestartsTheClock() async {
        let base = Date()
        let now = FakeNow(base)
        let wait = ManualWait()
        let none = control(now: now, wait: wait)
        defer { none.isHidden = true }
        approvals.listed = [Self.grant("g1", conn: "c1", exp: base.addingTimeInterval(60))]
        let window = drawn(shell(), now: now, wait: wait)
        defer { window.isHidden = true }
        #expect(await eventually(within: .seconds(10)) { topBar(window) != topBar(none) && wait.started >= 1 }, "it counts first")
        now.value = base.addingTimeInterval(120)
        NotificationCenter.default.post(name: UIApplication.significantTimeChangeNotification, object: nil)
        #expect(await eventually(within: .seconds(10)) { topBar(window) == topBar(none) }, "the new time drops it")
    }

    /// Backgrounded, the shell's clock does not run at all: an entry that the time has passed is still counted until the app
    /// is back, where the same time drops it (vettid-android `noTickWhileTheScreenIsBehind`).
    @Test func nothingTicksInTheBackground() async {
        let base = Date()
        let now = FakeNow(base.addingTimeInterval(120))
        let wait = ManualWait()
        let none = control(now: now, wait: wait)
        defer { none.isHidden = true }
        approvals.listed = [Self.grant("g1", conn: "c1", exp: base.addingTimeInterval(60))]
        let front = drawn(shell(), now: now, wait: wait)
        defer { front.isHidden = true }
        #expect(await eventually(within: .seconds(10)) { topBar(front) == topBar(none) }, "in front, the time drops it")
        let behind = drawn(shell(), phase: .background, now: now, wait: wait)
        defer { behind.isHidden = true }
        try? await Task.sleep(for: .milliseconds(500))
        #expect(topBar(behind) != topBar(none), "backgrounded, it is still counted: nothing read the time")
    }
}
#endif
