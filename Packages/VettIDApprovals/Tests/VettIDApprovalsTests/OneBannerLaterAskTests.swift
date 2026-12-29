import Foundation
import os
import Testing
@testable import VettIDApprovals
@testable import VettIDData

/// A batch's later ask (IOS-PLAN 0.1.95 §4.12, "One banner per request"; VAULT-MESSAGING §10.4.1): judged on its own, by its
/// own key, once per ask, whatever the batch's earlier choice was. Its notification names its change, not its ask, so it is
/// answered by the in-app banner its change got: the sound and the list only (an update in place, the list only) with it;
/// else the usual options, an update in place staying list only (a time-critical ask it brought that got no banner is owed
/// its in-app banner). Observed as the answer `willPresent` gets and what the banner shows,
/// with the banner and its choices together as in the app.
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

    final class Flag: @unchecked Sendable { var on = false }

    /// [sheet]: a sheet is presented over the shell while it is on. [locked]: the app lock covers the app while it is on.
    func banner(sheet: Flag = Flag(), locked: Flag = Flag()) -> ArrivalBanner {
        let clock = clock
        let alerting = alerting
        return ArrivalBanner(
            taps: taps, alerted: { id in alerting.withLock { $0.remove(id) != nil } }, covered: { locked.on },
            presented: { sheet.on },
            now: { Samples.t0 }, sleep: { try await clock.sleep($0) }, choices: BannerChoices(sleep: { try await clock.sleep($0) })
        )
    }

    static func batch(_ count: Int?) -> [ArrivalFeedItem] {
        [ArrivalFeedItem(itemID: "batch-1", kind: signin, connectionID: "c1", count: count, ref: "a1")]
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
    /// Approvals list) and got the system banner, its notification showing it, and the member then left for another screen.
    func firstAsk(_ b: ArrivalBanner, inApp: Bool) async {
        b.itemsChanged(Self.batch(nil))
        b.arrived(kind: Self.signin, ref: "a1", itemID: "batch-1")
        b.update(entries: [Self.a1], mayShow: inApp, text: { $0.key })
        if !inApp {
            #expect(await answerNow(b, Note(kind: Self.signin, ref: "a1", connectionID: "c1")) == .usual, "its system banner")
            b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        }
        #expect(b.choices.choices["auth:a1"] == (inApp ? .inApp : .system))
    }

    /// The later ask a2 is kept into the batch's entry, with [also] listed beside it.
    func laterAsk(_ b: ArrivalBanner, also: [PendingApproval] = []) {
        b.itemsChanged(Self.batch(2))
        b.update(entries: [Self.a1] + also + [Self.a2], mayShow: true, text: { $0.key })
    }

    func arm(_ b: ArrivalBanner, arms n: Int) async throws {
        try await clock.waitForArms(n)
        clock.pass(ArrivalBanner.armDelay)
        for _ in 0..<2_000 where !b.armed { await Task.yield() }
    }

    // MARK: - Its notification before its ask is kept

    /// From phase P the push carries the later ask's own `ref`: a push 1 s before the ask is kept into its batch's entry waits
    /// for it and gets the sound and the list only, though the batch's first ask got the system banner.
    @Test func fromPhasePALaterAsksPushBeforeItsAskIsKeptGetsSoundAndListOnly() async throws {
        let b = banner()
        await firstAsk(b, inApp: false)
        let task = Task { await answer(b, Note(kind: Self.signin, ref: "a2", connectionID: "c1")) }
        try await clock.waitForAsks(1)
        #expect(clock.asked == [BannerChoices.wait])
        laterAsk(b)
        // The 2 s then run out: the answer was given when the ask was kept (and a test of a broken wait does not hang).
        clock.pass(BannerChoices.wait)
        #expect(await task.value == .inApp)
        #expect(b.current?.arrival.key == "auth:a2")
    }

    /// Before phase P the later ask's notification carries its batch item's `ref`, the first ask's: it is judged by the ask
    /// kept for its change, not by the first ask's choice (the system banner here).
    @Test func beforePhasePALaterAsksNotificationBeforeItsAskIsJudgedByThatAsk() async throws {
        let b = banner()
        await firstAsk(b, inApp: false)
        // The batch's change is seen before its notification is posted (the feed's items, then its arrival).
        b.itemsChanged(Self.batch(2))
        let task = Task { await answer(b, Self.later()) }
        try await clock.waitForAsks(1)
        #expect(clock.asked == [BannerChoices.wait], "it waits for its own ask")
        laterAsk(b)
        // The 2 s then run out: the answer was given when the ask was kept (and a test of a broken wait does not hang).
        clock.pass(BannerChoices.wait)
        #expect(await task.value == .inApp)
        #expect(b.current?.arrival.key == "auth:a2")
        #expect(b.choices.choices["auth:a1"] == .system, "the first ask's choice is its own")
    }

    /// Its wait runs out with no ask: the usual options (a system banner), and the ask, when it is kept, gets no in-app banner;
    /// its notification, presented again, keeps them with no second wait.
    @Test func aLaterAskWhoseWaitRanOutGetsNoInAppBannerWhenItComes() async throws {
        let b = banner()
        await firstAsk(b, inApp: false)
        b.itemsChanged(Self.batch(2))
        let task = Task { await answer(b, Self.later()) }
        try await clock.waitForAsks(1)
        clock.pass(BannerChoices.wait)
        #expect(await task.value == .usual)
        laterAsk(b)
        await settle()
        #expect(b.current == nil && b.choices.choices["auth:a2"] == .system)
        #expect(await answerNow(b, Self.later()) == .usual)
        #expect(clock.asked == [BannerChoices.wait])
    }

    /// Its wait runs out with the scene not active: the app's own notification goes, as before phase P; the extension's, a push,
    /// gets the usual options and its ask, when kept, no in-app banner (IOS-PLAN §4.12: there a push must show).
    @Test(arguments: [false, true]) func aLaterAskWhoseWaitRunsOutInTheBackground(_ fromExtension: Bool) async throws {
        let b = banner()
        await firstAsk(b, inApp: false)
        b.itemsChanged(Self.batch(2))
        var n = Self.later()
        n.fromExtension = fromExtension
        let note = n
        let task = Task { await b.choices.answer(note, blocked: { false }, active: { false }) }
        try await clock.waitForAsks(1)
        clock.pass(BannerChoices.wait)
        #expect(await task.value == (fromExtension ? .usual : .remove))
        laterAsk(b)
        await settle()
        #expect((b.choices.choices["auth:a2"] == .system) == fromExtension, "the system banner is kept only for the push")
    }

    // MARK: - None of its batch posted

    /// Before phase P the batch's notification went when the app went to the background. Back in front, the later ask's
    /// notification is a new one, and the ask gets one banner: the in-app one, its notification the sound and the list only.
    @Test func aLaterAskAfterTheAppWentToTheBackgroundAndReturnedGetsOneBanner() async {
        let b = banner()
        await firstAsk(b, inApp: false)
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
            await firstAsk(b, inApp: true)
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

    /// The same change as an update in place: its time-critical ask got no in-app banner; the update stays list only, and
    /// the ask is owed its in-app banner (IOS-PLAN 0.1.96 §4.12).
    @Test func aTimeCriticalLaterAsksUpdateWithNoInAppBannerStaysListOnlyAndTheAskIsOwed() async {
        let b = banner()
        await firstAsk(b, inApp: true)
        alerting.withLock { _ = $0.insert("batch-1") }
        laterAsk(b)
        await settle()
        #expect(b.current?.arrival.key == "auth:a1")
        #expect(b.choices.choices["auth:a2"] == .system)
        #expect(await answerNow(b, Self.later(update: true)) == .usual)
        #expect(b.dueKeys.contains("auth:a2"), "owed")
    }

    // MARK: - Its batch's notification still posted

    /// Its notification updates the first ask's, still posted: the list only, no sound, no wait. That shows no banner, so its
    /// in-app banner replaces the one showing, its own batch's or another request's, and its View opens the later ask.
    @Test func aLaterAsksUpdateInPlaceIsSilentAndItsBannerReplacesTheOneShowingAndOpensIt() async throws {
        for showing in ["own", "other"] {
            let b = banner()
            taps.consume()
            var arms = clock.armsAsked + 1
            await firstAsk(b, inApp: true)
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
            // The notifier's answer (none shows) is read at the next update, which the revision asks for.
            b.update(entries: [Self.a1] + also + [Self.a2], mayShow: true, text: { $0.key })
            #expect(b.current?.arrival.key == "auth:a2", "\(showing): replaced")
            #expect(await answerNow(b, Self.later(update: true)) == .usual, "\(showing): the update's own options, the list only")
            #expect(!clock.asked.contains(BannerChoices.wait), "\(showing)")
            try await arm(b, arms: arms + 1)
            b.view()
            #expect(taps.itemID == "batch-1" && taps.approvalKey == "auth:a2", "\(showing): View opens the later ask")
        }
    }

    // MARK: - A change does not name its ask

    static let a3 = Samples.auth("a3", conn: "c1", at: Samples.t0.addingTimeInterval(1), purpose: .signin)
    static let g2 = Samples.grant("g2", conn: "c1")
    static let g3 = Samples.grant("g3", conn: "c1", at: Samples.t0.addingTimeInterval(2))

    /// The later ask's notification of [count], as before phase P.
    static func later(_ count: Int, update: Bool = false) -> Note {
        Note(kind: signin, ref: "a1", connectionID: "c1", update: update, itemID: "batch-1", laterAsk: count)
    }

    /// After the first ask's banner closed, the batch's notification still posted.
    func firstAskClosed() async -> ArrivalBanner {
        let b = banner()
        await firstAsk(b, inApp: false)
        return b
    }

    /// Two counts waiting, one new ask listed: which count brought it is not known, and nothing is guessed. One count is
    /// taken for the one ask, which gets the in-app banner by its own key, whose View opens it; that count's notification is
    /// answered by the banner (the list only for an update in place, the sound and the list only for a new one, with no
    /// wait). The other count waits for its own ask, which, listed next, gets a banner of its own.
    @Test func twoChangesWaitingWithOneNewAskGetItsBanner() async throws {
        let b = await firstAskClosed()
        b.itemsChanged(Self.batch(2))
        b.itemsChanged(Self.batch(3))
        b.update(entries: [Self.a1, Self.a3], mayShow: true, text: { $0.key })
        await settle()
        #expect(b.current?.arrival.key == "auth:a3")
        #expect(await answerNow(b, Self.later(2, update: true)) == .usual)
        #expect(await answerNow(b, Self.later(2)) == .inApp)
        #expect(clock.asked == [ArrivalBanner.shortDuration], "no wait")
        try await arm(b, arms: 1)
        b.view()
        #expect(taps.approvalKey == "auth:a3", "View opens a real ask")
        let next = Task { await answer(b, Self.later(3)) }
        try await clock.waitForAsks(2)
        b.update(entries: [Self.a1, Self.a3, Self.a2], mayShow: true, text: { $0.key })
        clock.pass(BannerChoices.wait)
        #expect(await next.value == .inApp)
        #expect(b.current?.arrival.key == "auth:a2")
    }

    /// Two counts waiting, a grant listed, then a sign-in: the grant takes one count with no time-critical ask, and the sign-in
    /// takes the other, with its in-app banner.
    @Test func twoChangesAGrantThenASignInGetsTheSignInsBanner() async {
        let b = await firstAskClosed()
        b.itemsChanged(Self.batch(2))
        b.itemsChanged(Self.batch(3))
        b.update(entries: [Self.a1, Self.g2], mayShow: true, text: { $0.key })
        await settle()
        #expect(b.current == nil)
        b.update(entries: [Self.a1, Self.g2, Self.a3], mayShow: true, text: { $0.key })
        await settle()
        #expect(b.current?.arrival.key == "auth:a3")
        #expect(await answerNow(b, Self.later(3, update: true)) == .usual, "its banner shows: the list only")
    }

    /// A count that grew by two at once, one new ask listed: that ask takes one count, and the other count's new notification
    /// waits for its own ask, whose in-app banner answers it.
    @Test func aCountThatGrewByTwoWithOneNewAskGetsItsBanner() async throws {
        let b = await firstAskClosed()
        b.itemsChanged(Self.batch(3))
        b.update(entries: [Self.a1, Self.a2], mayShow: true, text: { $0.key })
        await settle()
        #expect(b.current?.arrival.key == "auth:a2")
        #expect(await answerNow(b, Self.later(2, update: true)) == .usual)
        #expect(clock.asked == [ArrivalBanner.shortDuration], "no wait")
        let next = Task { await answer(b, Self.later(3)) }
        try await clock.waitForAsks(2)
        #expect(clock.asked.last == BannerChoices.wait, "count 3 waits for its ask")
        b.update(entries: [Self.a1, Self.a2, Self.a3], mayShow: true, text: { $0.key })
        await settle()
        b.update(entries: [Self.a1, Self.a2, Self.a3], mayShow: true, text: { $0.key })
        clock.pass(BannerChoices.wait)
        #expect(await next.value == .inApp)
    }

    /// A count that grew by two at once and a grant listed: the grant takes one count with no in-app banner; the other
    /// count's new notification waits, and the sign-in listed next gets the in-app banner that answers it.
    @Test func aCountThatGrewByTwoThenAGrantLeavesTheOtherCountWaiting() async throws {
        let b = await firstAskClosed()
        b.itemsChanged(Self.batch(3))
        b.update(entries: [Self.a1, Self.g2], mayShow: true, text: { $0.key })
        await settle()
        #expect(b.current == nil)
        let next = Task { await answer(b, Self.later(3)) }
        try await clock.waitForAsks(1)
        #expect(clock.asked == [BannerChoices.wait], "it waits")
        b.update(entries: [Self.a1, Self.g2, Self.a3], mayShow: true, text: { $0.key })
        clock.pass(BannerChoices.wait)
        #expect(await next.value == .inApp)
        #expect(b.current?.arrival.key == "auth:a3")
    }

    /// A grant takes a count first, then that count's new notification shows its system banner, then a sign-in reopens the
    /// count: the sign-in gets no in-app banner beside that system banner.
    @Test func aNewNotificationAfterAGrantTookItsCountKeepsTheSignInToOneBanner() async {
        let b = await firstAskClosed()
        b.itemsChanged(Self.batch(2))
        b.update(entries: [Self.a1, Self.g2], mayShow: true, text: { $0.key })
        await settle()
        #expect(await answerNow(b, Self.later(2)) == .usual)
        #expect(clock.asked.isEmpty, "no wait")
        b.update(entries: [Self.a1, Self.g2, Self.a3], mayShow: true, text: { $0.key })
        await settle()
        #expect(b.current == nil && b.choices.choices["auth:a3"] == .system)
    }

    /// The same with an update in place, which shows no banner: the sign-in still gets its in-app banner.
    @Test func anUpdateAfterAGrantTookItsCountLeavesTheSignInsBanner() async {
        let b = await firstAskClosed()
        b.itemsChanged(Self.batch(2))
        b.update(entries: [Self.a1, Self.g2], mayShow: true, text: { $0.key })
        await settle()
        #expect(await answerNow(b, Self.later(2, update: true)) == .usual)
        b.update(entries: [Self.a1, Self.g2, Self.a3], mayShow: true, text: { $0.key })
        await settle()
        #expect(b.current?.arrival.key == "auth:a3")
    }

    /// A count whose new notification already ran out (the system banner), taken by a grant, then reopened by a sign-in: the
    /// sign-in gets no in-app banner beside that system banner.
    @Test func aReopenedCountKeepsTheSystemBannerItHad() async {
        let b = await firstAskClosed()
        b.itemsChanged(Self.batch(2))
        #expect(await answerNow(b, Self.later(2)) == .usual)
        b.update(entries: [Self.a1, Self.g2], mayShow: true, text: { $0.key })
        await settle()
        b.update(entries: [Self.a1, Self.g2, Self.a3], mayShow: true, text: { $0.key })
        await settle()
        #expect(b.current == nil && b.choices.choices["auth:a3"] == .system)
    }

    /// One change with two new asks of mixed kinds, a grant listed after the sign-in: the banner goes to the newest ask that is
    /// time-critical from arrival, the sign-in, and the grant gets none.
    @Test func oneChangeWithTwoNewAsksOfMixedKindsGivesTheTimeCriticalOneTheBanner() async {
        let b = await firstAskClosed()
        b.itemsChanged(Self.batch(2))
        b.update(entries: [Self.a1, Self.a2, Self.g3], mayShow: true, text: { $0.key })
        await settle()
        #expect(b.current?.arrival.key == "auth:a2")
        #expect(b.choices.choices["grant:g3"] == .system)
        #expect(await answerNow(b, Self.later(2)) == .inApp)
    }

    /// Of two time-critical asks taken together, the newest gets the banner; the other gets none.
    @Test func ofTwoTimeCriticalNewAsksTheNewestGetsTheBanner() async {
        let b = await firstAskClosed()
        b.itemsChanged(Self.batch(3))
        b.update(entries: [Self.a1, Self.a3, Self.a2], mayShow: true, text: { $0.key })
        await settle()
        #expect(b.current?.arrival.key == "auth:a3")
        #expect(b.choices.choices["auth:a2"] == .system)
    }

    /// A batch of grants (no new ask time-critical) and no in-app banner: its update in place stays list only, with no wait
    /// (VAULT-MESSAGING §10.4.1: no notification for each ask of a batch).
    @Test func aBatchOfGrantsUpdateInPlaceStaysListOnly() async {
        let b = await firstAskClosed()
        b.itemsChanged(Self.batch(2))
        b.update(entries: [Self.a1, Self.g2, Self.g3], mayShow: true, text: { $0.key })
        await settle()
        #expect(b.current == nil)
        #expect(await answerNow(b, Self.later(2, update: true)) == .usual)
        #expect(clock.asked.isEmpty, "no wait")
    }

    /// Time-critical asks taken with the Approvals list in front (a gate that says no): the update in place stays list only
    /// (IOS-PLAN §4.12 "Unchanged").
    @Test func underTheApprovalsListAnUpdateInPlaceStaysListOnly() async {
        let b = await firstAskClosed()
        b.itemsChanged(Self.batch(2))
        b.itemsChanged(Self.batch(3))
        b.update(entries: [Self.a1, Self.a2, Self.a3], mayShow: false, text: { $0.key })
        await settle()
        #expect(b.current == nil && b.choices.choices["auth:a3"] == .system)
        #expect(await answerNow(b, Self.later(2, update: true)) == .usual)
        #expect(await answerNow(b, Self.later(3, update: true)) == .usual)
    }

    /// The same with a sheet up over the shell: list only.
    @Test func underASheetAnUpdateInPlaceStaysListOnly() async {
        let sheet = Flag()
        let b = banner(sheet: sheet)
        await firstAsk(b, inApp: false)
        sheet.on = true
        b.itemsChanged(Self.batch(2))
        b.update(entries: [Self.a1, Self.a2], mayShow: true, text: { $0.key })
        await settle()
        #expect(b.current == nil && b.choices.choices["auth:a2"] == .system)
        #expect(await answerNow(b, Self.later(2, update: true)) == .usual)
    }

    /// The later ask had expired by the time its banner would show: it gets no in-app banner, and its update in place stays
    /// list only, never the system banner.
    @Test func anExpiredLaterAskNeverGivesTheSystemBanner() async {
        let b = await firstAskClosed()
        let expired = PendingApproval.authentication(AuthenticationRequest(
            requestID: "a2", connectionID: "c1", context: nil, receivedAt: Samples.t0, exp: Samples.t0.addingTimeInterval(-1),
            purpose: .signin
        ))
        b.itemsChanged(Self.batch(2))
        b.update(entries: [Self.a1, expired], mayShow: true, text: { $0.key })
        await settle()
        #expect(b.current == nil && b.choices.choices["auth:a2"] == .system)
        #expect(await answerNow(b, Self.later(2, update: true)) == .usual)
    }

    /// Two connections' batches taken in one update: the newer one's ask gets the in-app banner, and the other's, with no
    /// gate saying list only, gives its update in place the system banner.
    @Test func ofTwoBatchesTakenTogetherTheOtherGetsTheSystemBanner() async {
        let b = await firstAskClosed()
        let other = { (n: Int?) in
            [ArrivalFeedItem(itemID: "batch-2", kind: Self.signin, connectionID: "c2", count: n, ref: "b1")]
        }
        b.itemsChanged(Self.batch(nil) + other(nil))
        let b2 = Samples.auth("b2", conn: "c2", purpose: .signin)
        b.itemsChanged(Self.batch(2) + other(nil))
        b.itemsChanged(Self.batch(2) + other(2))
        b.update(entries: [Self.a1, Self.a2, Self.b1, b2], mayShow: true, text: { $0.key })
        await settle()
        #expect(b.current?.arrival.key == "auth:b2")
        #expect(await answerNow(b, Self.later(2, update: true)) == .usual, "list only")
        #expect(b.dueKeys.contains("auth:a2"), "owed")
    }

    /// The batch's first ask, held while the scene is only inactive, and a change of the same item taken with a grant: the first
    /// ask is not dropped, and shows on return.
    @Test func aHeldFirstAskIsNotDroppedByAGrantsChange() async {
        let b = banner()
        b.itemsChanged(Self.batch(nil))
        b.arrived(kind: Self.signin, ref: "a1", itemID: "batch-1")
        b.itemsChanged(Self.batch(2))
        b.update(entries: [Self.a1, Self.g2], mayShow: false, onlyInactive: true, text: { $0.key })
        #expect(b.choices.choices["auth:a1"] == nil)
        b.update(entries: [Self.a1, Self.g2], mayShow: true, text: { $0.key })
        await settle()
        #expect(b.current?.arrival.key == "auth:a1")
    }

    /// A notification waiting for its change, which is then taken with two new asks: answered by the banner, when it shows.
    @Test func aWaitingNotificationIsAnsweredByItsChangesBanner() async throws {
        let b = await firstAskClosed()
        b.itemsChanged(Self.batch(3))
        let task = Task { await answer(b, Self.later(3)) }
        try await clock.waitForAsks(1)
        b.update(entries: [Self.a1, Self.a2, Self.a3], mayShow: true, text: { $0.key })
        clock.pass(BannerChoices.wait)
        #expect(await task.value == .inApp)
        #expect(b.current?.arrival.key == "auth:a3")
    }

    /// A lone new ask that is not the change's own, listed before the real one (here a grant of the same connection): no
    /// time-critical ask is known, so the update in place stays list only, and the count stays open: the real ask, listed
    /// after, still gets its in-app banner, whose View opens it.
    @Test func aLoneUnrelatedAskListedBeforeTheRealOneLeavesItsBanner() async throws {
        let b = await firstAskClosed()
        b.itemsChanged(Self.batch(2))
        b.update(entries: [Self.a1, Self.g2], mayShow: true, text: { $0.key })
        await settle()
        #expect(await answerNow(b, Self.later(2, update: true)) == .usual)
        b.update(entries: [Self.a1, Self.g2, Self.a2], mayShow: true, text: { $0.key })
        await settle()
        #expect(b.current?.arrival.key == "auth:a2")
        try await arm(b, arms: 1)
        b.view()
        #expect(taps.approvalKey == "auth:a2")
    }

    /// The same when the unrelated ask is time-critical: its banner is its own, by its own key, and View opens it, a real ask.
    @Test func aLoneUnrelatedTimeCriticalAskGetsItsOwnBanner() async throws {
        let b = await firstAskClosed()
        b.itemsChanged(Self.batch(2))
        b.update(entries: [Self.a1, Self.a3], mayShow: true, text: { $0.key })
        await settle()
        #expect(b.current?.arrival.key == "auth:a3")
        try await arm(b, arms: 1)
        b.view()
        #expect(taps.itemID == "batch-1" && taps.approvalKey == "auth:a3")
    }

    /// A grant that joins the batch, then a sign-in under the next change: the grant's change gets the usual options at once,
    /// with no wait and whatever the scene; the sign-in its own in-app banner, under its own change.
    @Test func eachChangeIsAnsweredByItsOwnTake() async {
        let b = await firstAskClosed()
        b.itemsChanged(Self.batch(2))
        b.update(entries: [Self.a1, Self.g2], mayShow: true, text: { $0.key })
        await settle()
        #expect(b.current == nil && b.choices.choices["grant:g2"] == .system)
        let inactive = Task { await b.choices.answer(Self.later(2), blocked: { false }, active: { false }) }
        for _ in 0..<500 where clock.asked.isEmpty { await Task.yield() }
        clock.pass(BannerChoices.wait)
        #expect(await inactive.value == .usual, "the usual options, not removed")
        #expect(clock.asked.isEmpty, "no wait")
        b.itemsChanged(Self.batch(3))
        b.update(entries: [Self.a1, Self.g2, Self.a3], mayShow: true, text: { $0.key })
        await settle()
        #expect(b.current?.arrival.key == "auth:a3")
        #expect(await answerNow(b, Self.later(3)) == .inApp)
        #expect(await answerNow(b, Self.later(2)) == .usual, "the grant's change keeps its own answer")
    }

    /// The batch's first ask, its arrival waiting for its entry when a change is taken with a new ask that gets no in-app banner:
    /// the first ask, listed later, still gets its own in-app banner.
    @Test func aFirstAskListedAfterItsBatchsChangeWasTakenGetsItsBanner() async {
        let b = banner()
        b.itemsChanged(Self.batch(nil))
        b.arrived(kind: Self.signin, ref: "a1", itemID: "batch-1")
        b.itemsChanged(Self.batch(2))
        b.update(entries: [Self.g2], mayShow: true, text: { $0.key })
        await settle()
        #expect(await answerNow(b, Self.later(2, update: true)) == .usual)
        b.update(entries: [Self.a1, Self.g2], mayShow: true, text: { $0.key })
        await settle()
        #expect(b.current?.arrival.key == "auth:a1")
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
