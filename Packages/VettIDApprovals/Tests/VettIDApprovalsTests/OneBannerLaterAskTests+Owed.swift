import Foundation
import Testing
@testable import VettIDApprovals
@testable import VettIDData

/// Owed banners (IOS-PLAN 0.1.96 §4.12, pending): the order, a passed check's replay, a banner handed over that shows none,
/// and a batch's list-only update in place.
extension OneBannerLaterAskTests {
    static func signin(_ id: String, conn: String = "c1", exp: Date?) -> PendingApproval {
        .authentication(AuthenticationRequest(
            requestID: id, connectionID: conn, context: nil, receivedAt: Samples.t0, exp: exp, purpose: .signin
        ))
    }

    /// A banner whose choices read the banner settings from [shows].
    func banner(bannersShow shows: @escaping @MainActor () -> Bool?) -> ArrivalBanner {
        let b = banner()
        b.choices.owed.bannersShow = shows
        return b
    }

    /// [ref]'s notification, waiting for no entry: its 2 s wait runs out with the usual options, handed over.
    func ranOut(_ b: ArrivalBanner, _ ref: String) async -> BannerChoices.Answer? {
        let asked = clock.asked(BannerChoices.wait)
        let task = Task { await answer(b, Note(kind: Self.signin, ref: ref, connectionID: "c1")) }
        guard started(await clock.waitForAsks(asked + 1, of: BannerChoices.wait), task, "the wait began") else { return nil }
        clock.pass(BannerChoices.wait)
        return await task.value
    }

    // MARK: - The order

    /// Two owed requests show one after the other, the soonest to expire first, though it arrived first.
    @Test func twoOwedShowTheSoonestToExpireFirst() async {
        let b = banner()
        let soon = Self.signin("a1", exp: Samples.t0.addingTimeInterval(60))
        let later = Self.signin("b1", conn: "c2", exp: Samples.t0.addingTimeInterval(120))
        b.arrived(kind: Self.signin, ref: "a1", itemID: "i1")
        b.arrived(kind: Self.signin, ref: "b1", itemID: "i2")
        b.update(entries: [soon, later], mayShow: false, text: { $0.key })
        b.update(entries: [soon, later], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a1", "the soonest to expire")
        await runOut(b)
        b.update(entries: [soon, later], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:b1")
    }

    // MARK: - A banner handed over that shows none

    /// A wait that runs out with the usual options while the banner style is None (or the settings' read is under way), then
    /// its entry: nothing was delivered, so the in-app banner shows.
    @Test func aWaitRunOutWithNoBannerShowingLeavesTheRequestOwed() async {
        for (name, shows) in [("style None", false), ("settings unknown", nil)] as [(String, Bool?)] {
            let b = banner(bannersShow: { shows })
            b.arrived(kind: Self.signin, ref: "a1", itemID: "i1")
            #expect(await ranOut(b, "a1") == .usual, "\(name)")
            b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
            #expect(b.current?.arrival.key == "auth:a1", "\(name): owed")
        }
        let b = banner(bannersShow: { true })
        b.arrived(kind: Self.signin, ref: "a1", itemID: "i1")
        #expect(await ranOut(b, "a1") == .usual)
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current == nil && b.dueKeys.isEmpty, "a banner showing: delivered")
    }

    /// Arriving on another request's screen with the banner style None: the system banner shows none, and the in-app banner
    /// shows on leaving.
    @Test func withBannerStyleNoneAnAskOnAnotherRequestsScreenShowsOnLeaving() async {
        let b = banner(bannersShow: { false })
        b.arrived(kind: Self.signin, ref: "a1", itemID: "i1")
        b.update(entries: [Self.a1], mayShow: false, text: { $0.key })
        #expect(await answerNow(b, Note(kind: Self.signin, ref: "a1", connectionID: "c1")) == .usual)
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a1")
    }

    // MARK: - A batch's list-only update in place

    /// A batch's later ask arriving on the Approvals list while the first ask's notification is still posted: its
    /// notification is the list-only update in place, which delivers no banner, and its in-app banner shows on leaving.
    @Test func aLaterAskUpdatedInPlaceOnTheListShowsOnLeaving() async {
        let b = banner()
        await firstAsk(b, inApp: false)
        b.itemsChanged(Self.batch(2))
        b.update(entries: [Self.a1, Self.a2], mayShow: false, text: { $0.key })
        #expect(await answerNow(b, Self.later(update: true)) == .usual, "the list only")
        b.update(entries: [Self.a1, Self.a2], mayShow: false, text: { $0.key })
        #expect(b.dueKeys == ["auth:a2"])
        b.update(entries: [Self.a1, Self.a2], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a2")
    }

    // MARK: - A passed check's replay

    /// An owed request whose notification a passed check replays. [alerting]: the notifier's read says it shows a banner.
    func replayed(_ b: ArrivalBanner, alerting shows: Bool) {
        b.arrived(kind: Self.signin, ref: "a1", itemID: "i1")
        b.update(entries: [Self.a1], mayShow: false, text: { $0.key })
        if shows { alerting.withLock { _ = $0.insert("i1") } }
        b.replaying(kind: Self.signin, ref: "a1", itemID: "i1")
    }

    /// With notifications allowed: the owed banner waits for the replay, whose system banner is the one banner.
    @Test func aReplayWithNotificationsAllowedGivesOneBanner() async {
        let gate = TestGate()
        let b = heldBanner(gate)
        b.arrived(kind: Self.signin, ref: "a1", itemID: "i1")
        b.update(entries: [Self.a1], mayShow: false, text: { $0.key })
        b.replaying(kind: Self.signin, ref: "a1", itemID: "i1")
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current == nil, "waits for the replay")
        var replay = Note(kind: Self.signin, ref: "a1", connectionID: "c1")
        replay.replay = true
        #expect(await answerNow(b, replay) == .usual, "the replay's system banner")
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current == nil && b.dueKeys.isEmpty, "delivered: no second banner")
        gate.open()
    }

    /// With notifications off (the notifier's read says none shows), or a failing read: the owed in-app banner shows.
    @Test func aReplayWithNotificationsOffGivesTheOwedBanner() async {
        let b = banner()
        replayed(b, alerting: false)
        let revision = b.revision
        #expect(await waitUntil { b.revision > revision }, "the read ended")
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a1")
    }

    /// A replay's read that never answers holds the owed banner no longer than its limit.
    @Test func aReplaysReadThatFailsDoesNotHoldTheOwedBanner() async {
        let b = heldBanner(TestGate())
        b.arrived(kind: Self.signin, ref: "a1", itemID: "i1")
        b.update(entries: [Self.a1], mayShow: false, text: { $0.key })
        b.replaying(kind: Self.signin, ref: "a1", itemID: "i1")
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current == nil, "waits for the replay")
        #expect(await clock.waitForAsks(1, of: ArrivalBanner.readLimit))
        let revision = b.revision
        clock.pass(ArrivalBanner.readLimit)
        #expect(await waitUntil { b.revision > revision })
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a1")
    }

    /// A replay's read from before a reset does nothing after it.
    @Test func aReplaysReadFromBeforeAResetDoesNothing() async {
        let gate = TestGate()
        let b = heldBanner(gate)
        b.arrived(kind: Self.signin, ref: "a1", itemID: "i1")
        b.update(entries: [Self.a1], mayShow: false, text: { $0.key })
        b.replaying(kind: Self.signin, ref: "a1", itemID: "i1")
        b.reset()
        let revision = b.revision
        gate.open()
        await settle()
        #expect(b.revision == revision)
    }

    /// Once the owed banner appeared, the request's kept choice is the in-app banner's: a later notification of its `ref`
    /// gets the list and the sound only, and a replay after a later passed check the usual options, as any replay.
    @Test func afterTheOwedBannerALaterNotificationGetsTheListAndTheSoundOnly() async {
        let b = banner()
        guard await releasedAtTheHandoff(b) else { return }
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a1", "the owed banner")
        #expect(await answerNow(b, Note(kind: Self.signin, ref: "a1", connectionID: "c1")) == .inApp)
        b.replayBarrier(true) // a later passed check
        var replay = Note(kind: Self.signin, ref: "a1", connectionID: "c1")
        replay.replay = true
        #expect(await answerNow(b, replay) == .usual)
    }

    /// After a later ask's owed banner, a batch's update in place for that ask is list only with no sound.
    @Test func afterAnOwedBannerABatchsUpdateInPlaceIsListOnly() async {
        let b = banner()
        await firstAsk(b, inApp: false)
        b.itemsChanged(Self.batch(2))
        b.update(entries: [Self.a1, Self.a2], mayShow: false, text: { $0.key })
        #expect(await answerNow(b, Self.later(update: true)) == .usual)
        b.update(entries: [Self.a1, Self.a2], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a2", "the owed banner")
        // The usual options of a passive update in place: the list only, no sound (`SystemNotificationPoster.presentation`).
        #expect(await answerNow(b, Self.later(update: true)) == .usual)
    }

    /// Two owed requests with the same `exp`: the older arrival first.
    @Test func twoOwedWithTheSameExpShowOldestFirst() async {
        let b = banner()
        let exp = Samples.t0.addingTimeInterval(60)
        let first = Self.signin("a1", exp: exp), second = Self.signin("b1", conn: "c2", exp: exp)
        b.arrived(kind: Self.signin, ref: "a1", itemID: "i1")
        b.update(entries: [first], mayShow: false, text: { $0.key })
        b.arrived(kind: Self.signin, ref: "b1", itemID: "i2")
        b.update(entries: [first, second], mayShow: false, text: { $0.key })
        b.update(entries: [first, second], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a1")
    }

    /// A batch's earlier ask's screen open when a later ask arrives: only the earlier ask was seen, and the later stays owed.
    @Test func anEarlierAsksScreenLeavesALaterAskOwed() async {
        let b = banner()
        b.arrived(kind: Self.signin, ref: "a1", itemID: "batch-1")
        b.itemsChanged(Self.batch(nil))
        b.update(entries: [Self.a1], mayShow: false, text: { $0.key })
        b.opened("auth:a1", gates: ArrivalGates())
        b.itemsChanged(Self.batch(2))
        b.update(entries: [Self.a1, Self.a2], mayShow: false, text: { $0.key })
        #expect(b.dueKeys == ["auth:a2"])
        b.update(entries: [Self.a1, Self.a2], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a2")
    }

    /// A replay's posting that does not reach its handoff within the limit leaves its request owed, and its late completion
    /// is discarded.
    @Test func aReplayPastItsLimitLeavesTheRequestOwedAndItsLateReadIsDiscarded() async {
        let gate = TestGate()
        let b = heldBanner(gate)
        b.arrived(kind: Self.signin, ref: "a1", itemID: "i1")
        b.update(entries: [Self.a1], mayShow: false, text: { $0.key })
        b.replaying(kind: Self.signin, ref: "a1", itemID: "i1")
        #expect(await clock.waitForAsks(1, of: ArrivalBanner.readLimit))
        let before = b.revision
        clock.pass(ArrivalBanner.readLimit)
        #expect(await waitUntil { b.revision > before })
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a1", "owed")
        let revision = b.revision
        gate.open()
        await settle()
        #expect(b.revision == revision, "the late read is discarded")
    }

    // MARK: - The 3 s after the posting

    /// A `willPresent` 3.5 s after its posting, for a request still owed: `[]`, removed, and the owed in-app banner follows.
    /// Once the owed banner appeared, a late one is answered as for any request the in-app banner was for.
    @Test func aHandoffAtThreeAndAHalfSecondsIsRemovedAndTheOwedBannerFollows() async {
        let b = banner()
        b.choices.owed.now = { Samples.t0.addingTimeInterval(3.5) }
        b.arrived(kind: Self.signin, ref: "a1", itemID: "i1")
        b.update(entries: [Self.a1], mayShow: false, text: { $0.key })
        let late = Note(kind: Self.signin, ref: "a1", connectionID: "c1", postedAt: Samples.t0)
        #expect(await answerNow(b, late) == .remove)
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a1", "the owed banner")
        #expect(await answerNow(b, late) == .inApp, "no longer owed")
    }

    /// A settings read still under way at the handoff is waited for; it resolves to the banner style None, so nothing was
    /// delivered and the ask stays owed.
    @Test func aPendingSettingsReadResolvingToNoneLeavesTheAskOwed() async {
        final class Settings: @unchecked Sendable { var shows: Bool? }
        let settings = Settings()
        let gate = TestGate()
        let b = banner(bannersShow: { settings.shows })
        b.choices.owed.settingsRead = {
            try? await gate.wait()
            settings.shows = false
        }
        b.arrived(kind: Self.signin, ref: "a1", itemID: "i1")
        let asked = clock.asked(BannerChoices.wait)
        let task = Task { await answer(b, Note(kind: Self.signin, ref: "a1", connectionID: "c1")) }
        guard started(await clock.waitForAsks(asked + 1, of: BannerChoices.wait), task, "the wait began") else { return }
        clock.pass(BannerChoices.wait)
        await settle()
        gate.open()
        #expect(await task.value == .usual)
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a1", "owed")
    }

    /// A settings read still unknown when the 3 s end delivered nothing.
    @Test func aSettingsReadStillUnknownAfterThreeSecondsDeliversNothing() async {
        let clock = clock
        let b = banner(bannersShow: { nil })
        // A read that ignores cancellation (awaiting a task's value): the bound holds all the same.
        let never = TestGate()
        defer { never.open() }
        b.choices.owed.settingsRead = { await Task { try? await never.wait() }.value }
        b.choices.owed.sleep = { try await clock.sleep($0) }
        b.arrived(kind: Self.signin, ref: "a1", itemID: "i1")
        let done = Flag()
        let task = Task {
            let a = await answer(b, Note(kind: Self.signin, ref: "a1", connectionID: "c1"))
            done.on = true
            return a
        }
        guard started(await clock.waitForAsks(1, of: BannerChoices.wait), task, "the wait began") else { return }
        clock.pass(BannerChoices.wait)
        guard started(await clock.waitForAsks(1, of: BannerChoices.owedLimit), task, "the settings wait") else { return }
        clock.pass(BannerChoices.owedLimit)
        // Bounded by the 3 s alone: a wait that also needed the read would never end, so it fails here rather than hangs.
        guard await waitUntil({ done.on }) else {
            Issue.record("the settings wait outlived its 3 s")
            return
        }
        #expect(await task.value == .usual)
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a1", "owed")
    }

    /// A pending settings read that resolves to banners allowed: the banner handed over was delivered, and nothing is owed.
    @Test func aPendingSettingsReadResolvingToBannersDelivers() async {
        final class Settings: @unchecked Sendable { var shows: Bool? }
        let settings = Settings()
        let gate = TestGate()
        let b = banner(bannersShow: { settings.shows })
        b.choices.owed.settingsRead = {
            try? await gate.wait()
            settings.shows = true
        }
        b.arrived(kind: Self.signin, ref: "a1", itemID: "i1")
        let asked = clock.asked(BannerChoices.wait)
        let task = Task { await answer(b, Note(kind: Self.signin, ref: "a1", connectionID: "c1")) }
        guard started(await clock.waitForAsks(asked + 1, of: BannerChoices.wait), task, "the wait began") else { return }
        clock.pass(BannerChoices.wait)
        await settle()
        gate.open()
        #expect(await task.value == .usual)
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current == nil && b.dueKeys.isEmpty, "delivered")
    }

    /// An owed ask whose released choice left it no reservation: the replay's system banner is delivered by the ask's own
    /// key, and no second banner follows.
    @Test func aReplayOfAnAskWithNoReservationIsDeliveredByItsKey() async {
        let b = banner()
        guard await releasedAtTheHandoff(b) else { return }
        #expect(b.dueKeys == ["auth:a1"])
        var replay = Note(kind: Self.signin, ref: "a1", connectionID: "c1")
        replay.replay = true
        #expect(await answerNow(b, replay) == .usual)
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current == nil && b.dueKeys.isEmpty, "delivered")
    }

    /// An ask that got a system choice under another banner whose notification never delivered one: owed, its undelivered
    /// choice gives way to the owed banner, and a later notification of it gets the list and the sound only.
    @Test func anOwedBannerTakesOverAnUndeliveredSystemChoice() async {
        let b = banner()
        b.arrived(kind: Self.signin, ref: "b1", itemID: "i2")
        b.update(entries: [Self.b1], mayShow: true, text: { $0.key })
        alerting.withLock { _ = $0.insert("i1") }
        b.arrived(kind: Self.signin, ref: "a1", itemID: "i1")
        b.update(entries: [Self.b1, Self.a1], mayShow: true, text: { $0.key })
        #expect(await waitUntil { b.choices.choices["auth:a1"] == .system }, "its system choice")
        await runOut(b)
        b.update(entries: [Self.b1, Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a1", "the owed banner")
        #expect(await answerNow(b, Note(kind: Self.signin, ref: "a1", connectionID: "c1")) == .inApp)
    }
}
