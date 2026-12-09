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

/// The shell's part in the banner's ledger (IOS-PLAN 0.1.95 §4.12; chosen; not in the spec): an ask due its in-app banner is
/// offered at the shell's next update, and the banner asks for one by its ``ArrivalBanner/revision`` alone (a release, a
/// banner going with asks due), so the next banner shows with nothing else happening.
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

    static func auth(_ id: String) -> PendingApproval {
        .authentication(AuthenticationRequest(
            requestID: id, connectionID: "c1", context: nil, receivedAt: Date(), exp: nil, purpose: .signin
        ))
    }

    /// The notification of [ref], replaced before it is handed over: its system choice is released.
    static func abandon(_ arrivals: ArrivalBanner, _ ref: String) async -> BannerChoices.Answer {
        final class Reads { var count = 0 }
        let reads = Reads()
        return await arrivals.choices.answer(
            BannerChoices.Note(kind: signin, ref: ref, connectionID: "c1"), blocked: { false }, active: { true },
            posted: {
                reads.count += 1
                return reads.count < 2
            }
        )
    }

    /// A request arriving while another's banner shows gets the system banner (its notification shows one) and is due its
    /// in-app banner, none being delivered yet. When the first banner's time runs out, nothing the shell reads changes but the
    /// banner's revision, and the second request's in-app banner shows.
    @Test func theNextDueAskShowsWhenTheBannerGoesThroughTheRevisionAlone() async {
        approvals.listed = [Self.auth("b1"), Self.auth("a1")]
        model.navigate(.messages)
        let arrivals = ArrivalBanner(taps: NotificationOpenInbox(), alerted: { _ in true }, sleep: { d in
            try await Task.sleep(for: d == ArrivalBanner.shortDuration ? .milliseconds(1_500) : d)
        })
        let window = await hosted(arrivals)
        defer { window.isHidden = true }
        arrivals.arrived(kind: Self.signin, ref: "b1", itemID: "i2")
        #expect(await eventually(within: .seconds(10)) { arrivals.current?.arrival.key == "auth:b1" })
        arrivals.arrived(kind: Self.signin, ref: "a1", itemID: "i1")
        #expect(await eventually(within: .seconds(10)) { arrivals.choices.choices["auth:a1"] == .system }, "its system banner")
        #expect(arrivals.dueKeys == ["auth:a1"])
        #expect(await eventually(within: .seconds(10)) { arrivals.current?.arrival.key == "auth:a1" })
    }

    /// A request arriving under the account sheet gets the system banner; its notification is then replaced before it was
    /// handed over. No banner while the sheet is up, and the in-app banner when it closes.
    @Test func aReleaseUnderTheAccountSheetShowsOnClose() async {
        approvals.listed = [Self.auth("a1")]
        model.navigate(.messages)
        model.showAccount = true
        let arrivals = ArrivalBanner(taps: NotificationOpenInbox())
        let window = await hosted(arrivals)
        defer { window.isHidden = true }
        arrivals.arrived(kind: Self.signin, ref: "a1", itemID: "i1")
        #expect(await eventually(within: .seconds(10)) { arrivals.dueKeys == ["auth:a1"] }, "kept under the sheet")
        let revision = arrivals.revision
        #expect(await Self.abandon(arrivals, "a1") == .remove, "replaced before the handoff")
        #expect(arrivals.revision > revision, "the next update is asked for")
        #expect(arrivals.current == nil)
        model.showAccount = false
        #expect(await eventually(within: .seconds(10)) { arrivals.current?.arrival.key == "auth:a1" })
    }

    /// A sheet the shell does not track (any view controller presented over it, read as the app reads UIKit's presented
    /// state; a test window has no scene to finish a real dismissal, so the read is a flag here): a request arriving under it
    /// is due, and its in-app banner shows once the sheet goes, with no update made by hand.
    @Test func anAskUnderAnotherSheetShowsWhenItCloses() async {
        approvals.listed = [Self.auth("a1")]
        model.navigate(.messages)
        let sheet = SheetFlag()
        sheet.up = true
        let arrivals = ArrivalBanner(taps: NotificationOpenInbox(), presented: { sheet.up })
        let window = await hosted(arrivals)
        defer { window.isHidden = true }
        arrivals.arrived(kind: Self.signin, ref: "a1", itemID: "i1")
        #expect(await eventually(within: .seconds(10)) { arrivals.dueKeys == ["auth:a1"] }, "kept under the sheet")
        #expect(arrivals.current == nil)
        #expect(arrivals.watchingPresentation, "the presentation is watched")
        sheet.up = false
        #expect(await eventually(within: .seconds(10)) { arrivals.current?.arrival.key == "auth:a1" })
    }

    /// An ask whose own request screen the member opened from the list, then backed out of undecided, gets no banner.
    @Test func anAskOpenedFromTheListGetsNoBannerOnLeaving() async {
        approvals.listed = [Self.auth("a1")]
        model.navigate(.approvals)
        let arrivals = ArrivalBanner(taps: NotificationOpenInbox())
        let window = await hosted(arrivals)
        defer { window.isHidden = true }
        arrivals.arrived(kind: Self.signin, ref: "a1", itemID: "i1")
        #expect(await eventually(within: .seconds(10)) { arrivals.dueKeys == ["auth:a1"] }, "due on the list")
        model.openApproval("auth:a1")
        #expect(await eventually(within: .seconds(10)) { arrivals.dueKeys.isEmpty }, "its screen showed")
        model.pop()
        model.navigate(.messages)
        try? await Task.sleep(for: .seconds(1))
        #expect(arrivals.current == nil)
    }

    /// An ask arriving while another request's screen is open shows its banner once the member leaves that screen.
    @Test func anAskArrivingOnAnotherRequestsScreenShowsOnLeaving() async {
        approvals.listed = [Self.auth("b1"), Self.auth("a1")]
        model.navigate(.messages)
        let arrivals = ArrivalBanner(taps: NotificationOpenInbox())
        let window = await hosted(arrivals)
        defer { window.isHidden = true }
        model.openApproval("auth:b1")
        try? await Task.sleep(for: .milliseconds(500))
        arrivals.arrived(kind: Self.signin, ref: "a1", itemID: "i1")
        #expect(await eventually(within: .seconds(10)) { arrivals.dueKeys == ["auth:a1"] }, "due on the other screen")
        #expect(arrivals.current == nil)
        model.pop()
        #expect(await eventually(within: .seconds(10)) { arrivals.current?.arrival.key == "auth:a1" })
    }

    /// A request screen opened under the daily check's cover is seen once the cover lifts with it still in front: no banner
    /// on leaving (IOS-PLAN 0.1.96 §4.12).
    @Test func aScreenOpenedUnderACoverIsSeenWhenTheCoverLifts() async {
        approvals.listed = [Self.auth("a1")]
        model.navigate(.messages)
        model.checkCovers = true
        let arrivals = ArrivalBanner(taps: NotificationOpenInbox())
        let window = await hosted(arrivals)
        defer { window.isHidden = true }
        arrivals.arrived(kind: Self.signin, ref: "a1", itemID: "i1")
        #expect(await eventually(within: .seconds(10)) { arrivals.dueKeys == ["auth:a1"] }, "due under the cover")
        model.openApproval("auth:a1")
        try? await Task.sleep(for: .milliseconds(500))
        #expect(arrivals.dueKeys == ["auth:a1"], "not seen while covered")
        model.checkCovers = false
        #expect(await eventually(within: .seconds(10)) { arrivals.dueKeys.isEmpty }, "seen once the cover lifted")
        model.pop()
        try? await Task.sleep(for: .seconds(1))
        #expect(arrivals.current == nil)
    }

    /// A request screen covered for its whole appearance was never seen: its ask stays owed, and shows once uncovered.
    @Test func aScreenCoveredForItsWholeAppearanceLeavesTheAskOwed() async {
        approvals.listed = [Self.auth("a1")]
        model.navigate(.messages)
        model.checkCovers = true
        let arrivals = ArrivalBanner(taps: NotificationOpenInbox())
        let window = await hosted(arrivals)
        defer { window.isHidden = true }
        arrivals.arrived(kind: Self.signin, ref: "a1", itemID: "i1")
        #expect(await eventually(within: .seconds(10)) { arrivals.dueKeys == ["auth:a1"] }, "due under the cover")
        model.openApproval("auth:a1")
        try? await Task.sleep(for: .milliseconds(500))
        model.pop()
        try? await Task.sleep(for: .milliseconds(500))
        #expect(arrivals.dueKeys == ["auth:a1"], "never seen")
        model.checkCovers = false
        #expect(await eventually(within: .seconds(10)) { arrivals.current?.arrival.key == "auth:a1" })
    }

    /// A request screen under the account sheet for its whole appearance was never seen: its ask stays owed, and shows once
    /// the member is back where the banner can show.
    @Test func aScreenUnderASheetThroughoutLeavesTheAskOwed() async {
        approvals.listed = [Self.auth("a1")]
        model.navigate(.messages)
        let arrivals = ArrivalBanner(taps: NotificationOpenInbox())
        let window = await hosted(arrivals)
        defer { window.isHidden = true }
        model.showAccount = true
        arrivals.arrived(kind: Self.signin, ref: "a1", itemID: "i1")
        #expect(await eventually(within: .seconds(10)) { arrivals.dueKeys == ["auth:a1"] }, "due under the sheet")
        model.openApproval("auth:a1")
        model.showAccount = true
        try? await Task.sleep(for: .milliseconds(500))
        model.pop()
        try? await Task.sleep(for: .milliseconds(500))
        #expect(arrivals.dueKeys == ["auth:a1"], "never seen")
        model.showAccount = false
        #expect(await eventually(within: .seconds(10)) { arrivals.current?.arrival.key == "auth:a1" })
    }

    /// The open list going from unavailable to loaded with no entry changes nothing else the shell reads: the update it makes
    /// prunes the ask that left the list.
    @Test func aListLoadedEmptyPrunesTheLedger() async {
        approvals.listed = [Self.auth("a1")]
        model.navigate(.messages)
        model.showAccount = true
        let arrivals = ArrivalBanner(taps: NotificationOpenInbox())
        let window = await hosted(arrivals)
        defer { window.isHidden = true }
        arrivals.arrived(kind: Self.signin, ref: "a1", itemID: "i1")
        #expect(await eventually(within: .seconds(10)) { arrivals.dueKeys == ["auth:a1"] }, "due under the sheet")
        approvals.forgetOpenVault()
        try? await Task.sleep(for: .milliseconds(500))
        #expect(arrivals.dueKeys == ["auth:a1"], "the list unavailable prunes nothing")
        approvals.listLoaded = true
        #expect(await eventually(within: .seconds(10)) { arrivals.dueKeys.isEmpty }, "loaded without it")
    }
}

/// A sheet over the shell, up while [up] is.
@MainActor final class SheetFlag {
    var up = false
}
#endif
