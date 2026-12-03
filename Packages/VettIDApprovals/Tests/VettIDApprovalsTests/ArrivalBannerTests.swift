import Foundation
import os
import Testing
@testable import VettIDApprovals
@testable import VettIDData

// Fixtures stay on one line each.
// swiftlint:disable line_length

/// The in-app banner for a new time-critical request (ANDROID-PLAN §4 "The approvals indicator" 7, 12; IOS-PLAN §4.12): one per
/// entry, never for a replay, only where the gates allow, its length, and View as a notification tap.
@MainActor
@Suite struct ArrivalBannerTests {
    /// Time that passes when the test says so, and what was asked of it.
    final class TestSleep: @unchecked Sendable {
        private let state = OSAllocatedUnfairLock(initialState: (asked: [Duration](), passes: 0))

        var asked: [Duration] { state.withLock { $0.asked } }

        /// Returns when ``pass()`` is called after it began, or throws when cancelled.
        func sleep(_ d: Duration) async throws {
            let began = state.withLock { s -> Int in
                s.asked.append(d)
                return s.passes
            }
            while state.withLock({ $0.passes }) == began {
                try Task.checkCancellation()
                await Task.yield()
            }
        }

        /// The time runs out for every sleep under way.
        func pass() { state.withLock { $0.passes += 1 } }

        func waitForAsks(_ n: Int) async {
            for _ in 0..<2_000 where asked.count < n { await Task.yield() }
        }
    }

    let taps = NotificationOpenInbox()
    let clock = TestSleep()
    var spoken = OSAllocatedUnfairLock(initialState: [String]())

    func banner(assistive: Bool = false) -> ArrivalBanner {
        let spoken = spoken
        return ArrivalBanner(taps: taps, assistive: { assistive }, announce: { t in spoken.withLock { $0.append(t) } }, sleep: { try await clock.sleep($0) })
    }

    static let auth = Samples.auth("a1", conn: "c1", purpose: .signin)
    static func text(_ a: ApprovalArrival) -> String { "T:\(a.key)" }
    static func arrive(_ b: ArrivalBanner, _ ref: String = "a1", item: String = "item-1", kind: String = "connection.authenticate.requested") {
        b.arrived(kind: kind, ref: ref, itemID: item)
    }

    @Test func oneBannerPerEntryAndNotAgainForTheSame() {
        let b = banner()
        Self.arrive(b)
        b.update(entries: [Self.auth], mayShow: true, text: Self.text)
        #expect(b.current?.text == "T:auth:a1" && spoken.withLock { $0 } == ["T:auth:a1"])
        b.dismiss()
        // The same entry again: read again, delivered again by the feed as a changed item, listed again.
        Self.arrive(b)
        b.update(entries: [Self.auth], mayShow: true, text: Self.text)
        b.update(entries: [Self.auth], mayShow: true, text: Self.text)
        #expect(b.current == nil && spoken.withLock { $0 }.count == 1)
    }

    /// A waiting ask replayed after a passed check, and an entry a read brought back, reach the list without a feed arrival.
    @Test func aReplayOfWaitingAsksShowsNothing() {
        let b = banner()
        b.update(entries: [Self.auth, Samples.device("approval.pending")], mayShow: true, text: Self.text)
        #expect(b.current == nil && spoken.withLock { $0 }.isEmpty)
        // One that arrived shows; the replayed one beside it does not.
        Self.arrive(b, "d1", kind: "approval.pending")
        b.update(entries: [Self.auth, Samples.device("approval.pending")], mayShow: true, text: Self.text)
        #expect(b.current?.arrival.key == "device:approval.pending:d1" && spoken.withLock { $0 }.count == 1)
    }

    @Test func anEntryListedAfterItsItemShowsWhenListed() {
        let b = banner()
        Self.arrive(b)
        b.update(entries: [], mayShow: true, text: Self.text)
        #expect(b.current == nil)
        b.update(entries: [Self.auth], mayShow: true, text: Self.text)
        #expect(b.current?.arrival.key == "auth:a1")
    }

    @Test func onlyTimeCriticalKindsAndEntriesGetOne() {
        let b = banner()
        b.arrived(kind: "grant.request", ref: "g1", itemID: "i2")
        b.arrived(kind: "message.received", ref: "m1", itemID: "i3")
        Self.arrive(b, "d2", kind: "device.session.pending")
        b.update(entries: [Samples.grant("g1"), Samples.device("device.session.pending")], mayShow: true, text: Self.text)
        // The session request id is "d1" in the sample, so no entry has the arrival's key: none.
        #expect(b.current == nil)
    }

    @Test func noBannerWhereTheGatesSayNoAndItDoesNotComeLater() {
        var cases: [(String, (inout ArrivalGates) -> Void)] = []
        cases.append(("approvals", { $0.onApprovals = true }))
        cases.append(("a request or flow", { $0.requestOrFlow = true }))
        cases.append(("a call", { $0.call = true }))
        cases.append(("held or due", { $0.held = true }))
        cases.append(("locked", { $0.locked = true }))
        cases.append(("not in front", { $0.inFront = false }))
        cases.append(("inactive", { $0.active = false }))
        cases.append(("a sheet", { $0.sheet = true }))
        for (name, change) in cases {
            var g = ArrivalGates()
            change(&g)
            #expect(!g.mayShow, "\(name)")
            let b = banner()
            Self.arrive(b)
            b.update(entries: [Self.auth], mayShow: g.mayShow, text: Self.text)
            #expect(b.current == nil, "\(name)")
            b.update(entries: [Self.auth], mayShow: true, text: Self.text)
            #expect(b.current == nil, "\(name): not shown after the gate lifts")
        }
        #expect(ArrivalGates().mayShow)
    }

    @Test func aBannerGoesWhenTheMemberReachesAGatedScreen() {
        let b = banner()
        Self.arrive(b)
        b.update(entries: [Self.auth], mayShow: true, text: Self.text)
        #expect(b.current != nil)
        b.update(entries: [Self.auth], mayShow: false, text: Self.text)
        #expect(b.current == nil)
    }

    @Test func aBannerGoesWhenItsEntryIsDecided() {
        let b = banner()
        Self.arrive(b)
        b.update(entries: [Self.auth], mayShow: true, text: Self.text)
        b.update(entries: [], mayShow: true, text: Self.text)
        #expect(b.current == nil)
    }

    @Test func itShowsTenSecondsAndThenGoes() async {
        let b = banner()
        Self.arrive(b)
        b.update(entries: [Self.auth], mayShow: true, text: Self.text)
        await clock.waitForAsks(1)
        #expect(clock.asked == [.seconds(10)] && b.current != nil)
        clock.pass()
        for _ in 0..<2_000 where b.current != nil { await Task.yield() }
        #expect(b.current == nil)
    }

    @Test func itShowsLongerWhileVoiceOverOrSwitchControlRuns() async {
        let b = banner(assistive: true)
        Self.arrive(b)
        b.update(entries: [Self.auth], mayShow: true, text: Self.text)
        await clock.waitForAsks(1)
        #expect(clock.asked == [.seconds(20)])
        #expect(ArrivalBanner.assistiveDuration > ArrivalBanner.shortDuration)
    }

    @Test func aNewerBannerTakesTheEarlierOnesPlaceWithItsOwnTime() async {
        let b = banner()
        Self.arrive(b)
        b.update(entries: [Self.auth], mayShow: true, text: Self.text)
        await clock.waitForAsks(1)
        let second = Samples.auth("a2", conn: "c1", purpose: .approval)
        Self.arrive(b, "a2", item: "item-2")
        b.update(entries: [Self.auth, second], mayShow: true, text: Self.text)
        #expect(b.current?.arrival.key == "auth:a2")
        await clock.waitForAsks(2)
        // Each banner has its own ten seconds; the first one's ran out of its place when the second came.
        #expect(clock.asked == [.seconds(10), .seconds(10)] && b.current?.arrival.key == "auth:a2")
        #expect(spoken.withLock { $0 } == ["T:auth:a1", "T:auth:a2"])
    }

    @Test func viewOpensTheRequestAsANotificationTapDoes() {
        let b = banner()
        Self.arrive(b, item: "item-7")
        b.update(entries: [Self.auth], mayShow: true, text: Self.text)
        b.view()
        #expect(taps.itemID == "item-7" && b.current == nil)
    }

    @Test func viewWithNothingShownOpensNothing() {
        banner().view()
        #expect(taps.itemID == nil)
    }

    @Test func aResetForgetsWhatWaitsButNotWhatWasShown() {
        let b = banner()
        Self.arrive(b)
        b.reset()
        b.update(entries: [Self.auth], mayShow: true, text: Self.text)
        #expect(b.current == nil)
        Self.arrive(b)
        b.update(entries: [Self.auth], mayShow: true, text: Self.text)
        b.reset()
        Self.arrive(b)
        b.update(entries: [Self.auth], mayShow: true, text: Self.text)
        #expect(b.current == nil)
    }
}
// swiftlint:enable line_length
