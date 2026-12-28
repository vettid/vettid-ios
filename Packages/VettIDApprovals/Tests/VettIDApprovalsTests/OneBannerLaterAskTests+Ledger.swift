import Foundation
import Testing
@testable import VettIDApprovals
@testable import VettIDData

/// The ledger's edges (IOS-PLAN 0.1.95 §4.12, "One banner per request"; chosen; not in the spec): what it outlives, what
/// takes a banner down without using its ask up, and what asks the shell for the update that offers it.
extension OneBannerLaterAskTests {
    // MARK: - The app lock, a hold, a wipe

    /// The app lock comes up (``ArrivalBanner/reset()``, as the app's cover does) and the list is dropped with the vault: the
    /// ask stays due, and shows once the list is back with it.
    @Test func aDueAskOutlivesTheAppLockAndTheDroppedList() async throws {
        let b = banner()
        guard try await releasedAtTheHandoff(b) else { return }
        b.reset()
        b.update(entries: [], mayShow: true, forgets: 1, loaded: false, text: { $0.key })
        #expect(b.dueKeys == ["auth:a1"], "a list not read back is not read as answered")
        b.update(entries: [Self.a1], mayShow: true, forgets: 1, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a1")
    }

    /// The feed cleared (a lock or a hold): the ask stays due, and goes when the list comes back without it.
    @Test func aDueAskOutlivesAClearedFeedUntilTheListIsBackWithoutIt() async throws {
        let b = banner()
        guard try await releasedAtTheHandoff(b) else { return }
        b.feedCleared()
        b.update(entries: [], mayShow: true, forgets: 1, loaded: false, text: { $0.key })
        #expect(b.dueKeys == ["auth:a1"])
        b.update(entries: [Self.b1], mayShow: false, forgets: 1, text: { $0.key })
        #expect(b.dueKeys.isEmpty, "the list came back without it")
    }

    /// A hold keeps the list unavailable through many updates (the shell's gates change, the feed moves): the ask stays due
    /// however many pass, and shows once the list is back with it (IOS-PLAN 0.1.96 §4.12: a hold keeps what is owed).
    @Test func aDueAskOutlivesManyUpdatesWhileTheListIsUnavailable() async throws {
        let b = banner()
        guard try await releasedAtTheHandoff(b) else { return }
        b.feedCleared()
        for _ in 0..<3 { b.update(entries: [], mayShow: true, forgets: 1, loaded: false, text: { $0.key }) }
        #expect(b.dueKeys == ["auth:a1"], "an unavailable list prunes nothing")
        b.update(entries: [Self.a1], mayShow: true, forgets: 1, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a1")
    }

    /// The list read back empty is a known list: what it no longer holds was answered or expired.
    @Test func aLoadedEmptyListPrunesTheLedger() async throws {
        let b = banner()
        guard try await releasedAtTheHandoff(b) else { return }
        b.feedCleared()
        b.update(entries: [], mayShow: false, forgets: 1, text: { $0.key })
        #expect(b.dueKeys.isEmpty)
    }

    /// A wipe (``ArrivalBanner/forget()``): nothing stays due.
    @Test func aWipeForgetsTheLedger() async throws {
        let b = banner()
        guard try await releasedAtTheHandoff(b) else { return }
        b.forget()
        #expect(b.dueKeys.isEmpty)
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current == nil)
    }

    /// A notifier read begun before the feed was cleared does nothing when it answers.
    @Test func aNotifierReadFromBeforeAClearedFeedDoesNothing() async {
        let gate = TestGate()
        let b = heldBanner(gate)
        b.arrived(kind: Self.signin, ref: "b1", itemID: "i2")
        b.update(entries: [Self.b1], mayShow: true, text: { $0.key })
        b.arrived(kind: Self.signin, ref: "a1", itemID: "i1")
        b.update(entries: [Self.b1, Self.a1], mayShow: true, text: { $0.key })
        b.feedCleared()
        let revision = b.revision
        gate.open()
        await settle()
        #expect(b.choices.choices["auth:a1"] == nil && b.current == nil && b.revision == revision)
    }

    // MARK: - View, and a gate before the banner is seen

    /// Two due (no `exp`: the older first); View on the first opens it, asking for no update. The request's screen closes the gates, and on the return
    /// the second shows.
    @Test func viewOnOneBannerLeavesTheNextForTheReturn() async throws {
        let b = banner()
        b.arrived(kind: Self.signin, ref: "a1", itemID: "i1")
        b.arrived(kind: Self.signin, ref: "b1", itemID: "i2")
        b.update(entries: [Self.a1, Self.b1], mayShow: false, text: { $0.key })
        b.update(entries: [Self.a1, Self.b1], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a1")
        try await arm(b, arms: 1)
        let revision = b.revision
        b.view()
        #expect(taps.approvalKey == "auth:a1" && b.current == nil && b.revision == revision)
        b.update(entries: [Self.a1, Self.b1], mayShow: false, text: { $0.key })
        #expect(b.current == nil)
        b.update(entries: [Self.a1, Self.b1], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:b1")
    }

    /// A banner a gate takes down before it could be seen (not armed yet) goes back to the ledger, and shows again.
    @Test func aBannerAGateTakesDownBeforeItIsSeenIsDueAgain() {
        let b = banner()
        b.arrived(kind: Self.signin, ref: "a1", itemID: "i1")
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a1" && !b.armed)
        b.update(entries: [Self.a1], mayShow: false, text: { $0.key })
        #expect(b.current == nil && b.dueKeys == ["auth:a1"] && b.choices.choices["auth:a1"] == nil)
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a1")
    }

    // MARK: - The end of what is in flight asks for an update

    /// A notification waiting in `willPresent` for its entry, which comes where no banner can show: its answer (the list only)
    /// delivers no banner, the ask stays due, and the handoff asks the shell for an update.
    @Test func theHandoffOfADueAsksNotificationAsksForAnUpdate() async throws {
        let b = banner()
        b.arrived(kind: Self.signin, ref: "a1", itemID: "i1")
        let task = Task { await answer(b, Note(kind: Self.signin, ref: "a1", connectionID: "c1")) }
        try await clock.waitForAsks(1, of: BannerChoices.wait)
        let revision = b.revision
        b.update(entries: [Self.a1], mayShow: false, text: { $0.key })
        #expect(b.revision == revision)
        _ = await task.value
        #expect(b.dueKeys == ["auth:a1"] && b.revision > revision)
    }

    /// A notifier read past its limit is no longer in flight: the shell is asked for an update, the ask shows, and the read's
    /// late answer changes nothing.
    @Test func aNotifierReadPastItsLimitLetsTheAskShow() async throws {
        let gate = TestGate()
        let b = heldBanner(gate)
        b.arrived(kind: Self.signin, ref: "b1", itemID: "i2")
        b.update(entries: [Self.b1], mayShow: true, text: { $0.key })
        b.arrived(kind: Self.signin, ref: "a1", itemID: "i1")
        b.update(entries: [Self.b1, Self.a1], mayShow: true, text: { $0.key })
        try await runOut(b)
        b.update(entries: [Self.b1, Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current == nil, "the read is in flight")
        let revision = b.revision
        try await clock.waitForAsks(1, of: ArrivalBanner.readLimit)
        clock.pass(ArrivalBanner.readLimit)
        #expect(await waitUntil { b.revision > revision }, "the read's limit")
        b.update(entries: [Self.b1, Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a1")
        gate.open()
        await settle()
        #expect(b.current?.arrival.key == "auth:a1" && b.choices.choices["auth:a1"] == .inApp)
    }

    /// A presentation over the shell that the shell does not see (any sheet, not only the account's): its end asks for an
    /// update, and the ask due shows.
    @Test func theEndOfAnyPresentationAsksForAnUpdate() async throws {
        let sheet = Flag()
        let b = banner(sheet: sheet)
        guard try await releasedAtTheHandoff(b) else { return }
        sheet.on = true
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current == nil)
        try await clock.waitForAsks(1, of: ArrivalBanner.presentationPoll)
        let revision = b.revision
        clock.pass(ArrivalBanner.presentationPoll)
        try await clock.waitForAsks(2, of: ArrivalBanner.presentationPoll)
        #expect(b.revision == revision)
        sheet.on = false
        clock.pass(ArrivalBanner.presentationPoll)
        #expect(await waitUntil { b.revision > revision }, "it ended")
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a1")
    }

    // MARK: - A batch's other asks

    /// A count that grew by two with two new time-critical asks, taken where no banner can show: both are owed, and show
    /// the older first (no `exp`: ties by arrival).
    @Test func aBatchsOtherCriticalAskIsDueItsBanner() async throws {
        let b = await firstAskClosed()
        let a3 = Samples.auth("a3", conn: "c1", at: Samples.t0.addingTimeInterval(1), purpose: .signin)
        b.itemsChanged(Self.batch(3))
        b.update(entries: [Self.a1, Self.a2, a3], mayShow: false, text: { $0.key })
        #expect(b.dueKeys == ["auth:a2", "auth:a3"])
        b.update(entries: [Self.a1, Self.a2, a3], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a2")
        try await runOut(b)
        b.update(entries: [Self.a1, Self.a2, a3], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a3")
    }

    // MARK: - An ask that could get no banner

    /// An ask arriving on the Approvals list with notifications off (no notification presented, so no banner of either kind):
    /// it stays due, and its in-app banner shows on leaving.
    @Test func anAskThatArrivedOnTheListShowsItsBannerOnLeaving() async {
        let b = banner()
        b.arrived(kind: Self.signin, ref: "a1", itemID: "i1")
        b.update(entries: [Self.a1], mayShow: false, text: { $0.key })
        b.update(entries: [Self.a1], mayShow: false, text: { $0.key })
        #expect(b.current == nil && b.dueKeys == ["auth:a1"], "no banner on the list")
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a1")
    }

    /// An ask opened from the list (its own request screen showed) and backed out of, undecided: it counts as delivered, and
    /// gets no banner on leaving.
    @Test func anAskOpenedFromTheListAndBackedOutOfGetsNoBanner() async {
        let b = banner()
        b.arrived(kind: Self.signin, ref: "a1", itemID: "i1")
        b.update(entries: [Self.a1], mayShow: false, text: { $0.key })
        b.opened("auth:a1", gates: ArrivalGates())
        #expect(b.dueKeys.isEmpty)
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current == nil)
        b.reset()
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current == nil, "still seen after the app lock")
    }

    /// An ask arriving while another request's screen is open: it stays due, and its banner shows on leaving that screen.
    @Test func anAskThatArrivedOnAnotherRequestsScreenShowsItsBannerOnLeaving() async {
        let b = banner()
        b.opened("auth:b1", gates: ArrivalGates())
        b.arrived(kind: Self.signin, ref: "a1", itemID: "i1")
        b.update(entries: [Self.b1, Self.a1], mayShow: false, text: { $0.key })
        #expect(b.dueKeys == ["auth:a1"])
        b.update(entries: [Self.b1, Self.a1], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a1")
    }

    // MARK: - The presentation's re-read stops

    /// A banner with an ask due under a sheet, the sheet's re-read under way. False when a step failed.
    func watched(_ b: ArrivalBanner, _ sheet: Flag) async throws -> Bool {
        guard try await releasedAtTheHandoff(b) else { return false }
        sheet.on = true
        b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
        try await clock.waitForAsks(1, of: ArrivalBanner.presentationPoll)
        return b.watchingPresentation
    }

    /// The re-read stops with nothing due: the ask left the list.
    @Test func theReReadStopsWithNothingDue() async throws {
        let sheet = Flag()
        let b = banner(sheet: sheet)
        guard try await watched(b, sheet) else {
            Issue.record("watched")
            return
        }
        b.update(entries: [], mayShow: true, text: { $0.key })
        #expect(!b.watchingPresentation && b.dueKeys.isEmpty)
        clock.pass(ArrivalBanner.presentationPoll)
        await settle()
        #expect(clock.asked(ArrivalBanner.presentationPoll) == 1, "no further reads")
    }

    /// The re-read stops once the sheet closes.
    @Test func theReReadStopsWhenTheSheetCloses() async throws {
        let sheet = Flag()
        let b = banner(sheet: sheet)
        guard try await watched(b, sheet) else {
            Issue.record("watched")
            return
        }
        sheet.on = false
        clock.pass(ArrivalBanner.presentationPoll)
        #expect(await waitUntil { !b.watchingPresentation })
        await settle()
        #expect(clock.asked(ArrivalBanner.presentationPoll) == 1, "no further reads")
    }

    /// The re-read stops when an update finds the scene not active.
    @Test func theReReadStopsWhenTheSceneIsNotActive() async throws {
        let sheet = Flag()
        let b = banner(sheet: sheet)
        guard try await watched(b, sheet) else {
            Issue.record("watched")
            return
        }
        b.update(entries: [Self.a1], mayShow: false, active: false, text: { $0.key })
        #expect(!b.watchingPresentation)
        clock.pass(ArrivalBanner.presentationPoll)
        await settle()
        #expect(clock.asked(ArrivalBanner.presentationPoll) == 1, "no further reads")
    }

    /// The re-read stops at a reset (the app lock's cover, the background).
    @Test func theReReadStopsAtAReset() async throws {
        let sheet = Flag()
        let b = banner(sheet: sheet)
        guard try await watched(b, sheet) else {
            Issue.record("watched")
            return
        }
        b.reset()
        #expect(!b.watchingPresentation)
        clock.pass(ArrivalBanner.presentationPoll)
        await settle()
        #expect(clock.asked(ArrivalBanner.presentationPoll) == 1, "no further reads")
    }

    /// The re-read stops when the app lock covers the app, read live at its next tick.
    @Test func theReReadStopsUnderTheAppLock() async throws {
        let sheet = Flag()
        let locked = Flag()
        let b = banner(sheet: sheet, locked: locked)
        guard try await watched(b, sheet) else {
            Issue.record("watched")
            return
        }
        locked.on = true
        clock.pass(ArrivalBanner.presentationPoll)
        #expect(await waitUntil { !b.watchingPresentation })
        await settle()
        #expect(clock.asked(ArrivalBanner.presentationPoll) == 1, "no further reads")
    }

    // MARK: - A request screen seen

    /// A request screen appearing active and uncovered marks its ask seen; one appearing under the app lock (or the daily
    /// check, a call, an inactive scene) does not, and the ask stays due.
    @Test func aRequestScreenIsSeenOnlyActiveAndUncovered() {
        var gates: [(String, ArrivalGates)] = []
        var g = ArrivalGates()
        g.locked = true
        gates.append(("the app lock", g))
        g = ArrivalGates()
        g.inFront = false
        gates.append(("the daily check", g))
        g = ArrivalGates()
        g.call = true
        gates.append(("a call", g))
        g = ArrivalGates()
        g.active = false
        gates.append(("inactive", g))
        for (name, g) in gates {
            let b = banner()
            b.arrived(kind: Self.signin, ref: "a1", itemID: "i1")
            b.update(entries: [Self.a1], mayShow: false, text: { $0.key })
            b.opened("auth:a1", gates: g)
            #expect(b.dueKeys == ["auth:a1"], "\(name): not seen")
            b.update(entries: [Self.a1], mayShow: true, text: { $0.key })
            #expect(b.current?.arrival.key == "auth:a1", "\(name): its banner on leaving")
        }
        let locked = Flag()
        let b = banner(locked: locked)
        b.arrived(kind: Self.signin, ref: "a1", itemID: "i1")
        b.update(entries: [Self.a1], mayShow: false, text: { $0.key })
        locked.on = true
        b.opened("auth:a1", gates: ArrivalGates())
        #expect(b.dueKeys == ["auth:a1"], "the app lock read live")
        locked.on = false
        b.opened("auth:a1", gates: ArrivalGates())
        #expect(b.dueKeys.isEmpty, "active and uncovered: seen")
    }
}
