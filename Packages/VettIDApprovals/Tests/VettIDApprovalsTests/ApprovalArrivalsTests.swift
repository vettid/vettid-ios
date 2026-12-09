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

    static func batch(_ count: Int?) -> [ArrivalFeedItem] {
        [ArrivalFeedItem(itemID: "b1", kind: "connection.authenticate.requested", connectionID: "c1", count: count, ref: "a1")]
    }

    /// An old open ask listed again after an unlock, stamped as received now, is not a new ask of a count that grew then; an
    /// ask first listed after the count grew is.
    @Test func anAskListedBeforeIsNotNewThoughRestamped() {
        var a = ApprovalArrivals()
        let t0 = Samples.t0
        _ = a.takeAll([Samples.auth("a1", purpose: .signin), Samples.auth("old", purpose: .signin)], now: t0)
        a.reset()
        let later = t0.addingTimeInterval(600)
        a.itemsChanged(Self.batch(nil), at: later)
        a.itemsChanged(Self.batch(2), at: later)
        let relisted = [Samples.auth("a1", at: later, purpose: .signin), Samples.auth("old", at: later, purpose: .signin)]
        #expect(a.takeAll(relisted, now: later).links.isEmpty)
        let new = relisted + [Samples.auth("a2", at: later, purpose: .signin)]
        #expect(a.takeAll(new, now: later).links.map(\.key) == ["auth:a2"])
    }

    /// The first listings are capped oldest first: a listing that leaves out a recent ask (a lock, a short list) does not lose
    /// it, and an old one listed again is still not new.
    @Test func firstListingsAreCappedOldestFirst() {
        var a = ApprovalArrivals()
        let t0 = Samples.t0
        _ = a.takeAll([Samples.auth("oldest", purpose: .signin)], now: t0)
        _ = a.takeAll((0..<100).map { Samples.grant("a\($0)") }, now: t0)
        _ = a.takeAll([Samples.auth("old", purpose: .signin)], now: t0)
        _ = a.takeAll((0..<(ApprovalArrivals.listedLimit - 60)).map { Samples.grant("b\($0)") }, now: t0)
        _ = a.takeAll([], now: t0)
        let later = t0.addingTimeInterval(600)
        a.itemsChanged(Self.batch(nil), at: later)
        a.itemsChanged(Self.batch(2), at: later)
        let old = Samples.auth("old", at: later, purpose: .signin)
        #expect(a.takeAll([old], now: later).links.isEmpty, "a recent key is kept")
        let oldest = Samples.auth("oldest", at: later, purpose: .signin)
        #expect(a.takeAll([old, oldest], now: later).links.map(\.key) == ["auth:oldest"], "the oldest went first")
    }

    /// A key in the listing being taken is never pruned, however long that listing is.
    @Test func aKeyListedNowIsNeverPruned() {
        var a = ApprovalArrivals()
        let t0 = Samples.t0
        let keep = Samples.auth("keep", purpose: .signin)
        _ = a.takeAll([keep] + (0..<(ApprovalArrivals.listedLimit + 88)).map { Samples.grant("c\($0)") }, now: t0)
        let later = t0.addingTimeInterval(600)
        a.itemsChanged(Self.batch(nil), at: later)
        a.itemsChanged(Self.batch(2), at: later)
        #expect(a.takeAll([Samples.auth("keep", at: later, purpose: .signin)], now: later).links.isEmpty)
    }

    /// An ask whose own arrival waits (held while the scene is only inactive) is not taken as a batch's new ask.
    @Test func anAskWithItsOwnArrivalWaitingIsNotABatchsAsk() {
        var a = ApprovalArrivals()
        let t0 = Samples.t0
        a.itemsChanged(Self.batch(nil), at: t0)
        a.arrived(kind: "connection.authenticate.requested", ref: "x1", itemID: "i9", at: t0)
        a.itemsChanged(Self.batch(2), at: t0)
        let taken = a.takeAll(
            [Samples.auth("a1", purpose: .signin), Samples.auth("x1", purpose: .signin), Samples.grant("g2")], now: t0,
            holding: { $0 == "auth:x1" }
        )
        #expect(taken.links == [LaterLink(change: LaterChange(itemID: "b1", count: 2), key: nil)])
    }

    /// Counts reopened after a grant took them, their sign-in held while the scene is only inactive: they do not run out
    /// while held, and on return the sign-in takes them.
    @Test func reopenedCountsDoNotExpireWhileHeld() {
        var a = ApprovalArrivals()
        let t0 = Samples.t0
        a.itemsChanged(Self.batch(nil), at: t0)
        a.itemsChanged(Self.batch(2), at: t0)
        let grant = [Samples.auth("a1", purpose: .signin), Samples.grant("g2")]
        #expect(a.takeAll(grant, now: t0).links.map(\.key) == [nil])
        let withSignIn = grant + [Samples.auth("a3", purpose: .signin)]
        #expect(a.takeAll(withSignIn, now: t0.addingTimeInterval(1), holding: { _ in true }).links.isEmpty)
        let back = a.takeAll(withSignIn, now: t0.addingTimeInterval(ApprovalArrivals.waitingLife * 4))
        #expect(back.links.map(\.key) == ["auth:a3"])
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
