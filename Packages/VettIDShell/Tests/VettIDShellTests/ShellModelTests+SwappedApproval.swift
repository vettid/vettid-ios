import Foundation
import Testing
import VettIDData
import VettIDDataTesting
import VettIDVault
@testable import VettIDShell

/// Which openings of a request's screen are "swapped in" (ANDROID-PLAN §4 "The approvals indicator" 9; vettid-android
/// `ApprovalDetailRoute.swapped`): a notification or the feed opening a request while another request's screen is in front.
/// Every other opening is live at once.
@MainActor
@Suite struct SwappedApprovalTests {
    let repo = FakeVaultRepository(.unlocked)
    var model: ShellModel { ShellModel(account: repo, vault: repo, ownerChecks: repo) }

    @Test func theRoutesDefaultIsNotSwapped() {
        #expect(ShellRoute.approval("grant:g1") == .approval("grant:g1", swapped: false))
        #expect(ShellRoute.approval("grant:g1") != .approval("grant:g1", swapped: true))
    }

    @Test func aTapForAnotherRequestOverARequestScreenOpensSwappedIn() {
        let m = model
        m.path = [.approval("grant:g1")]
        m.openFeedTarget(.approval(key: "grant:g2"))
        #expect(m.path == [.approval("grant:g1"), .approval("grant:g2", swapped: true)])
        // And again over that one: swapped in over a request that was itself swapped in.
        m.openFeedTarget(.approval(key: "grant:g3"))
        #expect(m.path.last == .approval("grant:g3", swapped: true))
    }

    @Test func theSameRequestInFrontStaysAsItIs() {
        let m = model
        m.path = [.approval("grant:g1")]
        m.openFeedTarget(.approval(key: "grant:g1"))
        #expect(m.path == [.approval("grant:g1")])
        m.path = [.approval("grant:g1"), .approval("grant:g2", swapped: true)]
        m.openFeedTarget(.approval(key: "grant:g2"))
        #expect(m.path == [.approval("grant:g1"), .approval("grant:g2", swapped: true)],
                "a screen settling is not made live, nor pushed again")
    }

    @Test func theFeedOpensLiveWithNoRequestInFront() {
        let m = model
        m.openNotifications()
        m.openFeedTarget(.approval(key: "grant:g1"))
        #expect(m.path == [.notifications(archived: false), .approval("grant:g1")])
        // Over a request's screen that is not in front: a conversation over it, then the feed.
        m.path = [.approval("grant:g1"), .conversation("c1")]
        m.openFeedTarget(.approval(key: "grant:g2"))
        #expect(m.path.last == .approval("grant:g2"))
        m.navigate(.messages)
        m.openFeedTarget(.approval(key: "grant:g3"))
        #expect(m.path == [.approval("grant:g3")])
    }

    @Test func aNotificationTapOpensLiveWithNothingInFrontAndSwappedOverARequest() {
        func tap(_ id: String, _ ref: String) -> FeedItem {
            FeedItem(itemID: id, seq: 1, kind: "grant.request", at: "2026-10-19T12:00:00.000Z", status: "active", ref: ref)
        }
        let m = model
        m.openNotified(tap("f1", "g1"))
        #expect(m.path == [.approval("grant:g1")])
        m.openNotified(tap("f2", "g2"))
        #expect(m.path == [.approval("grant:g1"), .approval("grant:g2", swapped: true)])
    }

    private func swappedRoutes(_ m: ShellModel) -> [ShellRoute] {
        m.path.filter { if case .approval(_, true) = $0 { true } else { false } }
    }

    @Test func theMarkNeverCarriesToAnotherRequest() {
        let m = model
        m.path = [.approval("grant:g1")]
        m.openFeedTarget(.approval(key: "grant:g2"))
        // The list opens a request (a direct open): live, though a swapped one is in front.
        m.push(.approval("grant:g3"))
        #expect(m.path.last == .approval("grant:g3", swapped: false))
        #expect(swappedRoutes(m) == [.approval("grant:g2", swapped: true)])
    }
}
