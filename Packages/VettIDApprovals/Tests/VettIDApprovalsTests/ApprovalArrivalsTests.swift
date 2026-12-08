import Foundation
import Testing
@testable import VettIDApprovals
@testable import VettIDData

/// Which entries are new time-critical requests (ANDROID-PLAN §4 "The approvals indicator" 5 (a), 7), pure.
@Suite struct ApprovalArrivalsTests {
    @Test func theKindByPurposeAndRequest() {
        #expect(ApprovalArrivals.kind(of: Samples.auth(purpose: .signin)) == .signin)
        #expect(ApprovalArrivals.kind(of: Samples.auth(purpose: .approval)) == .approval)
        #expect(ApprovalArrivals.kind(of: Samples.auth(purpose: .absent)) == .confirm)
        #expect(ApprovalArrivals.kind(of: Samples.device("approval.pending")) == .approval)
        #expect(ApprovalArrivals.kind(of: Samples.device("device.session.pending")) == .session)
        #expect(ApprovalArrivals.kind(of: Samples.grant()) == nil)
        #expect(ApprovalArrivals.kind(of: Samples.share()) == nil)
    }

    /// An arrival left waiting because the scene was only inactive does not run out while held: on return, however long
    /// after, it is taken.
    @Test func aHeldArrivalDoesNotExpireWhileHeld() {
        var a = ApprovalArrivals()
        let t0 = Samples.t0
        let entry = Samples.auth("a1", purpose: .signin)
        a.arrived(kind: "connection.authenticate.requested", ref: "a1", itemID: "i1", at: t0)
        #expect(a.takeAll([entry], now: t0.addingTimeInterval(1), holding: { _ in true }).arrivals.isEmpty)
        let back = a.takeAll([entry], now: t0.addingTimeInterval(ApprovalArrivals.waitingLife * 4))
        #expect(back.arrivals.map(\.key) == ["auth:a1"])
    }

    @Test func eachEntryOnceInArrivalOrder() {
        var a = ApprovalArrivals()
        a.arrived(kind: "connection.authenticate.requested", ref: "a1", itemID: "i1")
        a.arrived(kind: "approval.pending", ref: "d1", itemID: "i2")
        a.arrived(kind: "connection.authenticate.requested", ref: "a1", itemID: "i1")
        let entries = [Samples.device("approval.pending"), Samples.auth("a1")]
        #expect(a.take(entries).map(\.itemID) == ["i1", "i2"])
        #expect(a.take(entries).isEmpty)
        a.arrived(kind: "connection.authenticate.requested", ref: "a1", itemID: "i1")
        #expect(a.take(entries).isEmpty)
    }

    @Test func noArrivalMeansNoBannerAndOtherKindsAreIgnored() {
        var a = ApprovalArrivals()
        #expect(a.take([Samples.auth("a1")]).isEmpty)
        a.arrived(kind: "grant.request", ref: "g1", itemID: "i1")
        a.arrived(kind: "connection.authenticate.requested", ref: nil, itemID: "i2")
        a.arrived(kind: "connection.authenticate.requested", ref: "", itemID: "i3")
        #expect(!a.isWaiting)
    }

    @Test func anArrivalWaitsForItsEntry() {
        var a = ApprovalArrivals()
        a.arrived(kind: "connection.authenticate.requested", ref: "a1", itemID: "i1")
        #expect(a.take([]).isEmpty && a.isWaiting)
        #expect(a.take([Samples.auth("a1")]).count == 1 && !a.isWaiting)
    }

    /// A batch item that left the feed is forgotten: when it comes back it is first seen, not a change.
    @Test func aBatchItemThatLeftTheFeedComesBackAsFirstSeen() {
        var a = ApprovalArrivals()
        func item(_ n: Int) -> [ArrivalFeedItem] {
            [ArrivalFeedItem(itemID: "b1", kind: "connection.authenticate.requested", connectionID: "c1", count: n)]
        }
        a.itemsChanged(item(1))
        a.itemsChanged([])
        a.itemsChanged(item(3))
        #expect(!a.isWaiting)
    }
}
