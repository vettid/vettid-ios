import Foundation
import os
import Testing
@testable import VettIDApprovals
@testable import VettIDData

/// A batch's later ask (IOS-PLAN 0.1.95 §4.12, "One banner per request"; VAULT-MESSAGING §10.4.1): judged on its own, by its
/// own key, once per ask, whatever the batch's earlier choice was. Observed as the answer `willPresent` gets and what the
/// banner shows, with the banner and its choices together as in the app.
@MainActor
@Suite struct OneBannerLaterAskTests {
    typealias Note = BannerChoices.Note

    let clock = ArrivalBannerTests.TestSleep()
    let taps = NotificationOpenInbox()
    /// The items whose latest arrival got a notification that shows a banner.
    let alerting = OSAllocatedUnfairLock(initialState: Set<String>())

    static let signin = "connection.authenticate.requested"
    static let a1 = Samples.auth("a1", conn: "c1", purpose: .signin)
    static let a2 = Samples.auth("a2", conn: "c1", purpose: .signin)
    static let b1 = Samples.auth("b1", conn: "c2", purpose: .signin)

    func banner() -> ArrivalBanner {
        let clock = clock
        let alerting = alerting
        return ArrivalBanner(
            taps: taps, alerted: { id in alerting.withLock { $0.remove(id) != nil } }, now: { Samples.t0 },
            sleep: { try await clock.sleep($0) }, choices: BannerChoices(sleep: { try await clock.sleep($0) })
        )
    }

    static func batch(_ count: Int?) -> [ArrivalFeedItem] {
        [ArrivalFeedItem(itemID: "batch-1", kind: signin, connectionID: "c1", count: count)]
    }

    /// The later ask's notification before phase P: the batch item's, with the first ask's `ref` and the count it brought.
    static func later(update: Bool = false) -> Note {
        Note(kind: signin, ref: "a1", connectionID: "c1", update: update, itemID: "batch-1", laterAsk: 2)
    }

    func answer(_ b: ArrivalBanner, _ n: Note) async -> BannerChoices.Answer {
        await b.choices.answer(n, blocked: { false }, active: { true })
    }

    func settle() async { for _ in 0..<50 { await Task.yield() } }

    /// The answer of a notification expected with no wait. Should it wait, its 2 s run out, so that it fails rather than hangs.
    func answerNow(_ b: ArrivalBanner, _ n: Note) async -> BannerChoices.Answer {
        let asked = clock.asked.count
        let task = Task { await answer(b, n) }
        for _ in 0..<500 where clock.asked.count == asked { await Task.yield() }
        clock.pass(BannerChoices.wait)
        return await task.value
    }

    /// The batch's first ask a1: with [inApp] its in-app banner shows (and stays); else it came where no banner could show (the
    /// Approvals list) and got the system banner, and the member then left for another screen.
    func firstAsk(_ b: ArrivalBanner, inApp: Bool) {
        b.itemsChanged(Self.batch(nil))
        b.arrived(kind: Self.signin, ref: "a1", itemID: "batch-1")
        b.update(entries: [Self.a1], mayShow: inApp, text: { $0.key })
        if !inApp { b.update(entries: [Self.a1], mayShow: true, text: { $0.key }) }
        #expect(b.choices.choices["auth:a1"] == (inApp ? .inApp : .system))
    }

    /// The later ask a2 is kept into the batch's entry, with [also] listed beside it.
    func laterAsk(_ b: ArrivalBanner, also: [PendingApproval] = []) {
        b.itemsChanged(Self.batch(2))
        b.update(entries: [Self.a1] + also + [Self.a2], mayShow: true, text: { $0.key })
    }

    func arm(_ b: ArrivalBanner, arms n: Int) async {
        await clock.waitForArms(n)
        clock.pass(ArrivalBanner.armDelay)
        for _ in 0..<2_000 where !b.armed { await Task.yield() }
    }

    // MARK: - Its notification before its ask is kept

    /// From phase P the push carries the later ask's own `ref`: a push 1 s before the ask is kept into its batch's entry waits
    /// for it and gets the sound and the list only, though the batch's first ask got the system banner.
    @Test func fromPhasePALaterAsksPushBeforeItsAskIsKeptGetsSoundAndListOnly() async {
        let b = banner()
        firstAsk(b, inApp: false)
        let task = Task { await answer(b, Note(kind: Self.signin, ref: "a2", connectionID: "c1")) }
        await clock.waitForAsks(1)
        #expect(clock.asked == [BannerChoices.wait])
        laterAsk(b)
        // The 2 s then run out: the answer was given when the ask was kept (and a test of a broken wait does not hang).
        clock.pass(BannerChoices.wait)
        #expect(await task.value == .inApp)
        #expect(b.current?.arrival.key == "auth:a2")
    }

    /// Before phase P the later ask's notification carries its batch item's `ref`, the first ask's: it is judged by the ask
    /// kept for its change, not by the first ask's choice (the system banner here).
    @Test func beforePhasePALaterAsksNotificationBeforeItsAskIsJudgedByThatAsk() async {
        let b = banner()
        firstAsk(b, inApp: false)
        // The batch's change is seen before its notification is posted (the feed's items, then its arrival).
        b.itemsChanged(Self.batch(2))
        let task = Task { await answer(b, Self.later()) }
        await clock.waitForAsks(1)
        #expect(clock.asked == [BannerChoices.wait], "it waits for its own ask")
        laterAsk(b)
        // The 2 s then run out: the answer was given when the ask was kept (and a test of a broken wait does not hang).
        clock.pass(BannerChoices.wait)
        #expect(await task.value == .inApp)
        #expect(b.current?.arrival.key == "auth:a2")
        #expect(b.choices.choices["auth:a1"] == .system, "the first ask's choice is its own")
    }

    /// Its wait runs out with no ask: the usual options, and the ask, when it is kept, gets no in-app banner; its notification,
    /// presented again, keeps the usual options with no second wait.
    @Test func aLaterAskWhoseWaitRanOutGetsNoInAppBannerWhenItComes() async {
        let b = banner()
        firstAsk(b, inApp: false)
        b.itemsChanged(Self.batch(2))
        let task = Task { await answer(b, Self.later()) }
        await clock.waitForAsks(1)
        clock.pass(BannerChoices.wait)
        #expect(await task.value == .usual)
        laterAsk(b)
        await settle()
        #expect(b.current == nil && b.choices.choices["auth:a2"] == .system)
        #expect(await answerNow(b, Self.later()) == .usual)
        #expect(clock.asked == [BannerChoices.wait])
    }

    // MARK: - None of its batch posted

    /// Before phase P the batch's notification went when the app went to the background. Back in front, the later ask's
    /// notification is a new one, and the ask gets one banner: the in-app one, its notification the sound and the list only.
    @Test func aLaterAskAfterTheAppWentToTheBackgroundAndReturnedGetsOneBanner() async {
        let b = banner()
        firstAsk(b, inApp: false)
        b.reset()
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        alerting.withLock { _ = $0.insert("batch-1") }
        laterAsk(b)
        await settle()
        #expect(b.current?.arrival.key == "auth:a2")
        #expect(await answerNow(b, Self.later()) == .inApp, "no system banner beside the in-app one")
        #expect(clock.asked == [ArrivalBanner.shortDuration], "no wait: its ask was kept")
    }

    /// With none of its batch posted, while another request's banner, or its own batch's, shows: its notification shows a
    /// banner, so it gets the system banner and no in-app one, and the banner showing stays.
    @Test func aLaterAskWithANewNotificationDuringABannerGetsTheSystemBannerOnly() async {
        for showing in ["own", "other"] {
            let b = banner()
            firstAsk(b, inApp: true)
            var also: [PendingApproval] = []
            if showing == "other" {
                b.dismiss()
                b.arrived(kind: Self.signin, ref: "b1", itemID: "item-b")
                b.update(entries: [Self.a1, Self.b1], mayShow: true, text: { $0.key })
                also = [Self.b1]
            }
            let shown = b.current?.arrival.key
            alerting.withLock { _ = $0.insert("batch-1") }
            laterAsk(b, also: also)
            await settle()
            #expect(b.current?.arrival.key == shown, "\(showing)")
            #expect(b.choices.choices["auth:a2"] == .system, "\(showing)")
            #expect(await answerNow(b, Self.later()) == .usual, "\(showing): its system banner")
        }
    }

    // MARK: - Its batch's notification still posted

    /// Its notification updates the first ask's, still posted: the list only, no sound, no wait. That shows no banner, so its
    /// in-app banner replaces the one showing, its own batch's or another request's, and its View opens the later ask.
    @Test func aLaterAsksUpdateInPlaceIsSilentAndItsBannerReplacesTheOneShowingAndOpensIt() async {
        for showing in ["own", "other"] {
            let b = banner()
            taps.consume()
            var arms = clock.armsAsked + 1
            firstAsk(b, inApp: true)
            var also: [PendingApproval] = []
            if showing == "other" {
                b.dismiss()
                b.arrived(kind: Self.signin, ref: "b1", itemID: "item-b")
                b.update(entries: [Self.a1, Self.b1], mayShow: true, text: { $0.key })
                also = [Self.b1]
                arms += 1
            }
            #expect(b.current != nil, "\(showing)")
            laterAsk(b, also: also)
            await settle()
            #expect(b.current?.arrival.key == "auth:a2", "\(showing): replaced")
            #expect(await answerNow(b, Self.later(update: true)) == .usual, "\(showing): the update's own options, the list only")
            #expect(!clock.asked.contains(BannerChoices.wait), "\(showing)")
            await arm(b, arms: arms + 1)
            b.view()
            #expect(taps.itemID == "batch-1" && taps.approvalKey == "auth:a2", "\(showing): View opens the later ask")
        }
    }

    // MARK: - One change, one ask

    static let a3 = Samples.auth("a3", conn: "c1", purpose: .signin)

    /// The later ask's notification of [count], as before phase P.
    static func later(_ count: Int) -> Note {
        Note(kind: signin, ref: "a1", connectionID: "c1", itemID: "batch-1", laterAsk: count)
    }

    /// Two changes of the batch seen before either ask is kept: which ask came with which change is not known, so none is
    /// guessed. Neither ask gets an in-app banner, and each notification gets the usual options with no wait.
    @Test func twoChangesWaitingTogetherAreLinkedToNoAsk() async {
        let b = banner()
        firstAsk(b, inApp: false)
        b.itemsChanged(Self.batch(2))
        b.itemsChanged(Self.batch(3))
        b.update(entries: [Self.a1, Self.a2, Self.a3], mayShow: true, text: { $0.key })
        await settle()
        #expect(b.current == nil, "no banner for a guessed ask")
        #expect(b.choices.choices["auth:a2"] == .system && b.choices.choices["auth:a3"] == .system)
        #expect(await answerNow(b, Self.later(2)) == .usual)
        #expect(await answerNow(b, Self.later(3)) == .usual)
        #expect(clock.asked.isEmpty, "no wait")
    }

    /// A count that grew by two at once brought two asks under one notification: not guessed either.
    @Test func aCountThatGrewByTwoAtOnceIsLinkedToNoAsk() async {
        let b = banner()
        firstAsk(b, inApp: false)
        b.itemsChanged(Self.batch(3))
        b.update(entries: [Self.a1, Self.a2, Self.a3], mayShow: true, text: { $0.key })
        await settle()
        #expect(b.current == nil)
        #expect(await answerNow(b, Self.later(3)) == .usual)
        #expect(clock.asked.isEmpty)
    }

    /// One change at a time, each linked to the ask that came with it, of whatever kind: a grant that joins the batch is
    /// linked to its change, and its notification gets the usual options at once, with no wait and whatever the scene
    /// (it is not time-critical from arrival); the sign-in after it gets its own in-app banner, under its own change.
    @Test func eachChangeIsLinkedToItsOwnAskOfAnyKind() async {
        let b = banner()
        firstAsk(b, inApp: false)
        let g2 = Samples.grant("g2", conn: "c1")
        b.itemsChanged(Self.batch(2))
        b.update(entries: [Self.a1, g2], mayShow: true, text: { $0.key })
        await settle()
        #expect(b.current == nil && b.choices.choices["grant:g2"] == .system)
        let inactive = Task { await b.choices.answer(Self.later(2), blocked: { false }, active: { false }) }
        for _ in 0..<500 where clock.asked.isEmpty { await Task.yield() }
        clock.pass(BannerChoices.wait)
        #expect(await inactive.value == .usual, "a grant: the usual options, not removed")
        #expect(clock.asked.isEmpty, "no wait")
        b.itemsChanged(Self.batch(3))
        b.update(entries: [Self.a1, g2, Self.a3], mayShow: true, text: { $0.key })
        await settle()
        #expect(b.current?.arrival.key == "auth:a3")
        #expect(await answerNow(b, Self.later(3)) == .inApp)
        #expect(await answerNow(b, Self.later(2)) == .usual, "the grant's change keeps its own ask")
    }

    /// A batch that began with a grant just before: its first ask is never taken for the later one.
    @Test func aBatchsFirstAskIsNeverItsLaterAsk() async {
        let b = banner()
        let grants = { (n: Int?) in
            [ArrivalFeedItem(itemID: "batch-g", kind: "grant.request", connectionID: "c1", count: n, ref: "g1")]
        }
        b.itemsChanged(grants(nil))
        b.itemsChanged(grants(2))
        b.update(entries: [Samples.grant("g1", conn: "c1"), Self.a1], mayShow: true, text: { $0.key })
        await settle()
        #expect(b.current?.arrival.key == "auth:a1" && b.current?.arrival.itemID == "batch-g")
    }

    // MARK: - An item first seen with its count

    /// The batch item first seen at count 2 (a catch-up): no change was seen, and the notification announces the first ask's
    /// arrival. It is judged by its own key, as a request's is: the in-app banner shows its first ask, so the sound and the
    /// list only, with no wait.
    @Test func anItemFirstSeenAtCountTwoIsJudgedByItsOwnKey() async {
        let b = banner()
        b.itemsChanged(Self.batch(2))
        b.arrived(kind: Self.signin, ref: "a1", itemID: "batch-1")
        b.update(entries: [Self.a1, Self.a2], mayShow: true, text: { $0.key })
        await settle()
        #expect(b.current?.arrival.key == "auth:a1")
        #expect(await answerNow(b, Self.later(2)) == .inApp, "no system banner beside the in-app one")
        #expect(clock.asked == [ArrivalBanner.shortDuration], "no wait")
    }
}
