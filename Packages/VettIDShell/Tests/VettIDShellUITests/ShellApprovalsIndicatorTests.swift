#if os(iOS)
import Foundation
import SwiftUI
import Testing
import VettIDApprovals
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

    func shell(gated: Bool = false, calls: ShellCalls? = nil, withApprovals: Bool = true) -> AppShell {
        let gate = OwnerCheckGate(gated: gated, warning: false, holdOff: false, notices: [], presenceUnrecorded: false)
        return AppShell(
            account: repo, vault: repo, ownerChecks: repo, credential: repo, profiles: repo, appLock: StillAppLock(),
            model: model, gate: gate, now: Date(), version: AppVersion(name: "2.0.0", build: 1), installedFrom: .apple,
            promptReason: "Unlock VettID", connections: connections, connectionRequests: connections,
            approvals: withApprovals ? approvals : nil, votes: votes, calls: calls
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
}
#endif
