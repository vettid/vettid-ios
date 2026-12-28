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
        private let state = OSAllocatedUnfairLock(initialState: [Duration]())
        private let sleepers = Parked<Duration>()

        /// What was asked of the time, the arming second not counted.
        var asked: [Duration] { state.withLock { $0 }.filter { !Self.bookkeeping.contains($0) } }
        /// The banner's own timers besides a banner's time and a notification's wait: the arming second, the notifier read's
        /// limit and the presentation's re-read.
        static let bookkeeping: Set<Duration> = [ArrivalBanner.armDelay, ArrivalBanner.readLimit, ArrivalBanner.presentationPoll]
        var armsAsked: Int { state.withLock { $0 }.filter { $0 == ArrivalBanner.armDelay }.count }

        /// Returns when ``pass(_:)`` is called for [d] after it began, or throws when cancelled. It waits parked, never
        /// polling: a sleep left at a test's end (a banner still showing) costs nothing.
        func sleep(_ d: Duration) async throws {
            try await sleepers.park(d) { state.withLock { $0.append(d) } }
        }

        /// The time runs out for every sleep of [d] under way.
        func pass(_ d: Duration = .seconds(10)) { sleepers.resume { $0 == d } }

        /// Waits until [n] sleeps were asked, for up to 10 s of real time (a count of yields runs out under a loaded run, and a
        /// ``pass(_:)`` before its sleep began would then leave that sleep waiting for ever), and throws when they were not: a
        /// test must end at a wait that failed, rather than await a sleep that is never passed.
        func waitForAsks(_ n: Int) async throws {
            guard await waitUntil({ self.asked.count >= n }) else {
                throw ClockAsksMissed(what: "\(n) sleeps asked, \(asked.count) came")
            }
        }

        func waitForArms(_ n: Int) async throws {
            guard await waitUntil({ self.armsAsked >= n }) else {
                throw ClockAsksMissed(what: "\(n) arming sleeps asked, \(armsAsked) came")
            }
        }

        /// The sleeps of [d] asked so far.
        func asked(_ d: Duration) -> Int { state.withLock { $0 }.filter { $0 == d }.count }

        /// Waits until [n] sleeps of [d] were asked, for up to 10 s of real time, and throws when they were not: a count of all
        /// asks can be met by another sleep (a banner's showing time), and a ``pass(_:)`` for [d] would then come too early.
        func waitForAsks(_ n: Int, of d: Duration) async throws {
            guard await waitUntil({ self.asked(d) >= n }) else {
                throw ClockAsksMissed(what: "\(n) sleeps of \(d) asked, \(asked(d)) came")
            }
        }

        @discardableResult
        private func waitUntil(_ done: () -> Bool) async -> Bool {
            let end = ContinuousClock.now + .seconds(10)
            while !done(), ContinuousClock.now < end { await Task.yield() }
            return done()
        }
    }

    let taps = NotificationOpenInbox()
    let clock = TestSleep()

    var spoken = OSAllocatedUnfairLock(initialState: [String]())
    /// The items an alerting system notification was presented for; a take forgets it, as the notifier's does.
    var alerting = OSAllocatedUnfairLock(initialState: Set<String>())

    func banner(assistive: Bool = false, covered: @escaping @MainActor () -> Bool = { false }, blocked: @escaping @MainActor () -> Bool = { false }, now: Date = Date()) -> ArrivalBanner {
        let spoken = spoken
        let alerting = alerting
        return ArrivalBanner(
            taps: taps, assistive: { assistive }, announce: { t in spoken.withLock { $0.append(t) } },
            alerted: { id in alerting.withLock { $0.remove(id) != nil } }, covered: covered, blocked: blocked, now: { now },
            sleep: { try await clock.sleep($0) }
        )
    }

    /// The second after a banner appears runs out.
    func arm(_ b: ArrivalBanner, arms n: Int = 1) async throws {
        try await clock.waitForArms(n)
        clock.pass(ArrivalBanner.armDelay)
        for _ in 0..<2_000 where !b.armed { await Task.yield() }
    }

    static let auth = Samples.auth("a1", conn: "c1", purpose: .signin)

    /// The notification of [ref] (or of [item]'s later ask at [laterAsk]), presented while its request's system choice holds:
    /// its system banner shows, delivered, so the request is no longer due its in-app banner.
    func deliver(_ b: ArrivalBanner, _ ref: String = "a1", item: String? = nil, laterAsk: Int? = nil) async {
        let note = BannerChoices.Note(
            kind: "connection.authenticate.requested", ref: ref, connectionID: "c1", itemID: item, laterAsk: laterAsk
        )
        #expect(await b.choices.answer(note, blocked: { false }, active: { true }) == .usual, "its system banner")
    }

    static func text(_ a: ApprovalArrival) -> String { "T:\(a.key)" }
    static func arrive(_ b: ArrivalBanner, _ ref: String = "a1", item: String = "item-1", kind: String = "connection.authenticate.requested") {
        b.arrived(kind: kind, ref: ref, itemID: item)
    }

    @Test func oneBannerPerEntryAndNotAgainForTheSame() {
        let b = banner()
        Self.arrive(b)
        b.update(entries: [Self.auth], mayShow: true, text: Self.text)
        #expect(b.current?.text == "T:auth:a1")
        b.dismiss()
        // The same entry again: read again, delivered again by the feed as a changed item, listed again.
        Self.arrive(b)
        b.update(entries: [Self.auth], mayShow: true, text: Self.text)
        b.update(entries: [Self.auth], mayShow: true, text: Self.text)
        #expect(b.current == nil)
    }

    /// A waiting ask replayed after a passed check, and an entry a read brought back, reach the list without a feed arrival.
    @Test func aReplayOfWaitingAsksShowsNothing() {
        let b = banner()
        b.update(entries: [Self.auth, Samples.device("approval.pending")], mayShow: true, text: Self.text)
        #expect(b.current == nil)
        // One that arrived shows; the replayed one beside it does not.
        Self.arrive(b, "d1", kind: "approval.pending")
        b.update(entries: [Self.auth, Samples.device("approval.pending")], mayShow: true, text: Self.text)
        #expect(b.current?.arrival.key == "device:approval.pending:d1")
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

    /// The gates saying no: no banner, and its notification's system banner shows; it does not come later.
    @Test func noBannerWhereTheGatesSayNoAndItDoesNotComeLater() async {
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
            await deliver(b)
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

    @Test func itShowsTenSecondsAndThenGoes() async throws {
        let b = banner()
        Self.arrive(b)
        b.update(entries: [Self.auth], mayShow: true, text: Self.text)
        try await clock.waitForAsks(1)
        #expect(clock.asked == [.seconds(10)] && b.current != nil)
        clock.pass(.seconds(10))
        for _ in 0..<2_000 where b.current != nil { await Task.yield() }
        #expect(b.current == nil)
    }

    @Test func itShowsLongerWhileVoiceOverOrSwitchControlRuns() async throws {
        let b = banner(assistive: true)
        Self.arrive(b)
        b.update(entries: [Self.auth], mayShow: true, text: Self.text)
        try await clock.waitForAsks(1)
        #expect(clock.asked == [.seconds(20)])
        #expect(ArrivalBanner.assistiveDuration > ArrivalBanner.shortDuration)
    }

    /// A second request whose notification shows no banner (notifications not allowed, the banner style None, none posted)
    /// replaces the banner showing (IOS-PLAN 0.1.95 §4.12).
    @Test func aNewerBannerTakesTheEarlierOnesPlaceWithItsOwnTime() async throws {
        let b = banner()
        Self.arrive(b)
        b.update(entries: [Self.auth], mayShow: true, text: Self.text)
        try await clock.waitForAsks(1)
        let second = Samples.auth("a2", conn: "c1", purpose: .approval)
        Self.arrive(b, "a2", item: "item-2")
        b.update(entries: [Self.auth, second], mayShow: true, text: Self.text)
        await settle()
        // The notifier's answer (no banner) is read at the next update, which the revision asks for.
        b.update(entries: [Self.auth, second], mayShow: true, text: Self.text)
        #expect(b.current?.arrival.key == "auth:a2")
        #expect(b.choices.choices == ["auth:a1": .inApp, "auth:a2": .inApp])
        try await clock.waitForAsks(2)
        // Each banner has its own ten seconds; the first one's ran out of its place when the second came.
        #expect(clock.asked == [.seconds(10), .seconds(10)] && b.current?.arrival.key == "auth:a2")
    }

    @Test func viewOpensTheRequestAsANotificationTapDoes() async throws {
        let b = banner()
        Self.arrive(b, item: "item-7")
        b.update(entries: [Self.auth], mayShow: true, text: Self.text)
        try await arm(b)
        b.view()
        #expect(taps.itemID == "item-7" && taps.approvalKey == "auth:a1" && b.current == nil)
    }

    /// The feed item of a batch names its first ask: View carries the banner's own ask, the later one.
    @Test func viewForALaterAskInABatchOpensThatAsk() async throws {
        let b = banner(now: Self.t)
        b.itemsChanged(Self.batch(nil))
        Self.arrive(b, item: "batch-1")
        b.update(entries: [Self.ask("a1")], mayShow: true, text: Self.text)
        b.dismiss()
        b.itemsChanged(Self.batch(2))
        b.update(entries: [Self.ask("a1"), Self.ask("a2")], mayShow: true, text: Self.text)
        try await arm(b, arms: 2)
        b.view()
        #expect(taps.itemID == "batch-1" && taps.approvalKey == "auth:a2")
    }

    @Test func viewForAChallengeJoiningAnotherKindsBatchOpensTheChallenge() async throws {
        let b = banner(now: Self.t)
        let grants = { (n: Int?) in [ArrivalFeedItem(itemID: "batch-g", kind: "grant.request", connectionID: "c1", count: n)] }
        b.itemsChanged(grants(nil))
        b.itemsChanged(grants(2))
        b.update(entries: [Samples.grant("g1", conn: "c1"), Self.ask("a1")], mayShow: true, text: Self.text)
        try await arm(b)
        b.view()
        #expect(taps.itemID == "batch-g" && taps.approvalKey == "auth:a1")
    }

    @Test func viewAfterTheFirstAskWasAnsweredOpensTheLaterAskNotTheGoneOne() async throws {
        let b = banner(now: Self.t)
        b.itemsChanged(Self.batch(nil))
        Self.arrive(b, item: "batch-1")
        b.update(entries: [Self.ask("a1")], mayShow: true, text: Self.text)
        b.update(entries: [], mayShow: true, text: Self.text)
        b.itemsChanged(Self.batch(2))
        b.update(entries: [Self.ask("a2")], mayShow: true, text: Self.text)
        try await arm(b, arms: 2)
        b.view()
        #expect(taps.approvalKey == "auth:a2" && taps.approvalKey != "auth:a1")
    }

    @Test func aTapOnViewOrCloseBeforeASecondDoesNothingAndAfterItActs() async throws {
        let b = banner()
        Self.arrive(b, item: "item-7")
        b.update(entries: [Self.auth], mayShow: true, text: Self.text)
        #expect(!b.armed)
        b.view()
        b.close()
        #expect(taps.itemID == nil && b.current != nil, "before the second: nothing")
        try await arm(b)
        b.close()
        #expect(b.current == nil && taps.itemID == nil, "after it: the close button closes")
        Self.arrive(b, "a2", item: "item-8")
        b.update(entries: [Samples.auth("a2", conn: "c1", purpose: .approval)], mayShow: true, text: Self.text)
        b.view()
        #expect(taps.itemID == nil, "a new banner is disarmed again")
        try await arm(b, arms: 2)
        b.view()
        #expect(taps.itemID == "item-8" && b.current == nil)
    }

    @Test func aSwapDisarmsViewAndCloseForASecondAgain() async throws {
        let b = banner()
        Self.arrive(b)
        b.update(entries: [Self.auth], mayShow: true, text: Self.text)
        try await arm(b)
        let second = Samples.auth("a2", conn: "c1", purpose: .approval)
        Self.arrive(b, "a2", item: "item-2")
        b.update(entries: [Self.auth, second], mayShow: true, text: Self.text)
        await settle()
        b.update(entries: [Self.auth, second], mayShow: true, text: Self.text)
        #expect(b.current?.arrival.key == "auth:a2" && !b.armed)
        b.view()
        b.close()
        #expect(taps.itemID == nil && b.current?.arrival.key == "auth:a2")
        try await arm(b, arms: 2)
        b.view()
        #expect(taps.itemID == "item-2")
    }

    @Test func nothingShowsWhileTheLockIsComingUp() async {
        let lock = OSAllocatedUnfairLock(initialState: true)
        let b = banner(covered: { lock.withLock { $0 } })
        Self.arrive(b)
        b.update(entries: [Self.auth], mayShow: true, text: Self.text)
        #expect(b.current == nil)
        await deliver(b)
        lock.withLock { $0 = false }
        b.update(entries: [Self.auth], mayShow: true, text: Self.text)
        #expect(b.current == nil, "used up while covered")
        Self.arrive(b, "a2", item: "i2")
        let two = Samples.auth("a2", conn: "c1", purpose: .approval)
        b.update(entries: [Self.auth, two], mayShow: true, text: Self.text)
        #expect(b.current != nil)
        lock.withLock { $0 = true }
        b.update(entries: [Self.auth, two], mayShow: true, text: Self.text)
        #expect(b.current == nil)
    }

    // A connection's later sign-in within the batch window changes its batch's feed item (VAULT-MESSAGING §10.4.1).
    static let t = Date(timeIntervalSince1970: 1_800_000_000)
    static func batch(_ count: Int?) -> [ArrivalFeedItem] {
        [ArrivalFeedItem(itemID: "batch-1", kind: "connection.authenticate.requested", connectionID: "c1", count: count)]
    }
    static func ask(_ id: String, at: Date = t) -> PendingApproval { Samples.auth(id, conn: "c1", at: at, purpose: .signin) }

    @Test func aSecondSignInInTheBatchAfterTheFirstsBannerGetsItsOwn() {
        let b = banner(now: Self.t)
        b.itemsChanged(Self.batch(nil))
        Self.arrive(b, item: "batch-1")
        b.update(entries: [Self.ask("a1")], mayShow: true, text: Self.text)
        #expect(b.current?.arrival.key == "auth:a1")
        b.dismiss()
        // The item is read: the later ask changes its count and brings no arrival.
        b.itemsChanged(Self.batch(2))
        b.update(entries: [Self.ask("a1"), Self.ask("a2")], mayShow: true, text: Self.text)
        #expect(b.current?.arrival.key == "auth:a2" && b.current?.arrival.itemID == "batch-1")
    }

    @Test func theSameAfterTheFirstWasDecided() {
        let b = banner(now: Self.t)
        b.itemsChanged(Self.batch(nil))
        Self.arrive(b, item: "batch-1")
        b.update(entries: [Self.ask("a1")], mayShow: true, text: Self.text)
        b.update(entries: [], mayShow: true, text: Self.text)
        b.itemsChanged(Self.batch(2))
        b.update(entries: [Self.ask("a2")], mayShow: true, text: Self.text)
        #expect(b.current?.arrival.key == "auth:a2")
    }

    /// A batch keeps its first ask's kind (§10.4.1): a challenge may join a grant batch.
    @Test func aChallengeJoiningABatchOfAnotherKindGetsItsBanner() {
        let b = banner(now: Self.t)
        let grants = { (n: Int?) in [ArrivalFeedItem(itemID: "batch-g", kind: "grant.request", connectionID: "c1", count: n)] }
        b.itemsChanged(grants(nil))
        b.itemsChanged(grants(2))
        b.update(entries: [Samples.grant("g1", conn: "c1"), Self.ask("a1")], mayShow: true, text: Self.text)
        #expect(b.current?.arrival.key == "auth:a1" && b.current?.arrival.itemID == "batch-g")
    }

    @Test func aFirstAskThatEndedBeforeItsEntryCameDoesNotWaitForEver() {
        var a = ApprovalArrivals()
        a.arrived(kind: "connection.authenticate.requested", ref: "a1", itemID: "batch-1", at: Self.t)
        #expect(a.take([], now: Self.t.addingTimeInterval(5)).isEmpty && a.isWaiting)
        #expect(a.take([], now: Self.t.addingTimeInterval(31)).isEmpty && !a.isWaiting)
    }

    @Test func anUpdateWithNoNewAskShowsNothing() {
        let b = banner(now: Self.t)
        let old = Self.t.addingTimeInterval(-100)
        b.itemsChanged(Self.batch(2))
        b.itemsChanged(Self.batch(2))
        b.update(entries: [Self.ask("a1", at: old), Self.ask("a2", at: old)], mayShow: true, text: Self.text)
        #expect(b.current == nil, "a status change keeps the count")
        b.itemsChanged(Self.batch(3))
        b.update(entries: [Self.ask("a1", at: old), Self.ask("a2", at: old), Self.ask("a3", at: old)], mayShow: true, text: Self.text)
        #expect(b.current == nil, "the count grew but no entry from the change is there: an older one is not the new ask")
    }

    @Test func aFullReadOrAReplayOfABatchShowsNothing() {
        let b = banner(now: Self.t)
        // First seen with its count (a full read, the first items after a clear): no change.
        b.itemsChanged(Self.batch(3))
        b.update(entries: [Self.ask("a1"), Self.ask("a2"), Self.ask("a3")], mayShow: true, text: Self.text)
        #expect(b.current == nil)
        b.feedCleared()
        b.itemsChanged(Self.batch(4))
        b.update(entries: [Self.ask("a1"), Self.ask("a2"), Self.ask("a3"), Self.ask("a4")], mayShow: true, text: Self.text)
        #expect(b.current == nil, "after a clear the count is set again, not compared")
    }

    @Test func aBatchChangeWhereTheGatesSayNoIsUsedUp() async {
        let b = banner(now: Self.t)
        b.itemsChanged(Self.batch(nil))
        b.itemsChanged(Self.batch(2))
        b.update(entries: [Self.ask("a2")], mayShow: false, text: Self.text)
        await deliver(b, item: "batch-1", laterAsk: 2)
        b.update(entries: [Self.ask("a2")], mayShow: true, text: Self.text)
        #expect(b.current == nil)
    }

    @Test func viewWithNothingShownOpensNothing() {
        banner().view()
        #expect(taps.itemID == nil)
    }

    @Test func aResetForgetsWhatWaitsButNotWhatWasShown() async throws {
        let b = banner()
        Self.arrive(b)
        b.reset()
        b.update(entries: [Self.auth], mayShow: true, text: Self.text)
        #expect(b.current == nil)
        Self.arrive(b)
        b.update(entries: [Self.auth], mayShow: true, text: Self.text)
        try await arm(b)
        b.reset()
        Self.arrive(b)
        b.update(entries: [Self.auth], mayShow: true, text: Self.text)
        #expect(b.current == nil)
    }
    /// Lets the banner's own tasks run: the answer of the notifier, then a swap.
    func settle() async { for _ in 0..<50 { await Task.yield() } }

    // One banner per request (IOS-PLAN 0.1.94 §4.12): the request the banner is for gets no system banner, so the banner
    // announces its text, once, whatever its notification did.
    @Test func aBannerAnnouncesItsTextOnceWhateverItsNotificationDid() async {
        for alerted in [false, true] {
            spoken.withLock { $0 = [] }
            let b = banner()
            if alerted { alerting.withLock { _ = $0.insert("item-1") } }
            Self.arrive(b)
            b.update(entries: [Self.auth], mayShow: true, text: Self.text)
            b.update(entries: [Self.auth], mayShow: true, text: Self.text)
            await settle()
            #expect(spoken.withLock { $0 } == ["T:auth:a1"], "alerted: \(alerted)")
            #expect(b.choices.choices["auth:a1"] == .inApp)
        }
    }

    @Test func aLaterAskInABatchIsAnnounced() async {
        let b = banner(now: Self.t)
        b.itemsChanged(Self.batch(nil))
        Self.arrive(b, item: "batch-1")
        b.update(entries: [Self.ask("a1")], mayShow: true, text: Self.text)
        b.dismiss()
        b.itemsChanged(Self.batch(2))
        b.update(entries: [Self.ask("a1"), Self.ask("a2")], mayShow: true, text: Self.text)
        await settle()
        #expect(spoken.withLock { $0 } == ["T:auth:a1", "T:auth:a2"])
    }

    /// A second request arriving while another's banner shows gets its system banner when its notification shows one: no
    /// in-app banner, before or after the first closes, and the first stays (IOS-PLAN 0.1.94 §4.12, no queue).
    @Test func aSecondRequestDuringABannerGetsItsSystemBannerAndNoInAppOne() async {
        let b = banner()
        Self.arrive(b)
        b.update(entries: [Self.auth], mayShow: true, text: Self.text)
        let second = Samples.auth("a2", conn: "c1", purpose: .approval)
        alerting.withLock { _ = $0.insert("item-2") }
        Self.arrive(b, "a2", item: "item-2")
        b.update(entries: [Self.auth, second], mayShow: true, text: Self.text)
        await settle()
        #expect(b.current?.arrival.key == "auth:a1")
        #expect(b.choices.choices == ["auth:a1": .inApp, "auth:a2": .system])
        await deliver(b, "a2")
        b.dismiss()
        b.update(entries: [Self.auth, second], mayShow: true, text: Self.text)
        await settle()
        #expect(b.current == nil && spoken.withLock { $0 } == ["T:auth:a1"])
    }

    /// A newer request whose notification shows no banner replaces the one showing only if, when the notifier has answered, its
    /// entry is still open and the vault is not locked, held or due: the ask is not instant.
    @Test func theNewestReplacesOnlyIfStillOpenAndNotBlockedAfterTheAsk() async {
        final class Flag { var on = false }
        for change in ["answered", "blocked"] {
            let blocked = Flag()
            let gate = OSAllocatedUnfairLock(initialState: false)
            let b = ArrivalBanner(
                taps: taps, alerted: { _ in
                    await waitUntil { gate.withLock { $0 } }
                    return false
                }, blocked: { blocked.on }, sleep: { try await clock.sleep($0) }
            )
            Self.arrive(b)
            b.update(entries: [Self.auth], mayShow: true, text: Self.text)
            let second = Samples.auth("a2", conn: "c1", purpose: .approval)
            Self.arrive(b, "a2", item: "item-2")
            b.update(entries: [Self.auth, second], mayShow: true, text: Self.text)
            await settle()
            if change == "answered" {
                b.update(entries: [Self.auth], mayShow: true, text: Self.text)
            } else {
                blocked.on = true
            }
            gate.withLock { $0 = true }
            await settle()
            #expect(b.current?.arrival.key == "auth:a1", "\(change)")
            #expect(b.choices.choices["auth:a2"] != .inApp, "\(change)")
        }
    }

    /// The gates saying no, or an entry that is not time-critical, choose the system banner as the entry is kept.
    @Test func whereNoBannerCanShowTheSystemBannerIsChosen() {
        let b = banner()
        Self.arrive(b)
        b.update(entries: [Self.auth], mayShow: false, text: Self.text)
        #expect(b.choices.choices["auth:a1"] == .system && b.choices.gatesOpen == false)
        b.reset()
        #expect(b.choices.gatesOpen == nil, "not known after a reset")
    }

    /// A notification whose wait ended with no entry chose the system banner, and showed it: the entry, when it comes, gets no
    /// in-app one.
    @Test func anEntryAfterItsNotificationsWaitEndedGetsNoBanner() async {
        let b = banner()
        b.choices.choose("auth:a1", .system)
        await deliver(b)
        Self.arrive(b)
        b.update(entries: [Self.auth], mayShow: true, text: Self.text)
        #expect(b.current == nil)
    }

    /// Without the notifier's answer wired, the banner speaks rather than going silent.
    @Test func aBannerWithNoAlertedAnswerWiredSpeaks() async {
        let said = OSAllocatedUnfairLock(initialState: [String]())
        let b = ArrivalBanner(taps: taps, announce: { t in said.withLock { $0.append(t) } }, sleep: { try await clock.sleep($0) })
        Self.arrive(b)
        b.update(entries: [Self.auth], mayShow: true, text: Self.text)
        await settle()
        #expect(said.withLock { $0 } == ["T:auth:a1"])
    }
}
// swiftlint:enable line_length
