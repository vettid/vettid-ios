import Foundation
import Testing
@testable import VettIDApprovals
@testable import VettIDData

/// One banner per request (IOS-PLAN 0.1.95 §4.12): the answer `willPresent` gives a request's notification while the app is in
/// front, for each case the plan lists, with the wait's time passed by the test.
@MainActor
@Suite struct BannerChoicesTests {
    typealias Note = BannerChoices.Note

    let clock = ArrivalBannerTests.TestSleep()
    /// The vault locked, held or due, or the app lock up; and the scene active.
    final class State {
        var blocked = false
        var active = true
        var now = Date(timeIntervalSince1970: 1_800_000_000)
    }

    let state = State()
    static let t = Date(timeIntervalSince1970: 1_800_000_000)
    static let signin = "connection.authenticate.requested"

    func choices(now: Date = t) -> BannerChoices {
        let c = BannerChoices(now: { now }, sleep: { [clock] in try await clock.sleep($0) })
        c.gatesOpen = true
        return c
    }

    func note(
        _ ref: String = "a1", kind: String = signin, connection: String? = "c1", replay: Bool = false, update: Bool = false,
        laterAsk: Int? = nil
    ) -> Note {
        Note(
            kind: kind, ref: ref, connectionID: connection, replay: replay, update: update,
            itemID: laterAsk == nil ? nil : "batch-1", laterAsk: laterAsk
        )
    }

    func answer(_ c: BannerChoices, _ n: Note) async -> BannerChoices.Answer {
        let state = state
        return await c.answer(n, blocked: { state.blocked }, active: { state.active })
    }

    /// Starts the answer, and waits until it waits for its entry.
    func waiting(_ c: BannerChoices, _ n: Note) async throws -> Task<BannerChoices.Answer, Never> {
        let asked = clock.asked.count
        let task = Task { await answer(c, n) }
        try await clock.waitForAsks(asked + 1)
        return task
    }

    static func auth(_ id: String, conn: String = "c1", exp: Date? = nil) -> PendingApproval {
        .authentication(AuthenticationRequest(requestID: id, connectionID: conn, context: nil, receivedAt: t, exp: exp, purpose: .signin))
    }

    // MARK: - The choice made

    @Test func theInAppBannersRequestGetsItsSoundAndTheListOnly() async {
        let c = choices()
        c.listed([Self.auth("a1")], forgets: 0)
        c.choose("auth:a1", .inApp)
        #expect(await answer(c, note()) == .inApp)
        #expect(clock.asked.isEmpty, "no wait")
    }

    @Test func anotherRequestWhileABannerShowsGetsTheUsualOptions() async {
        let c = choices()
        c.listed([Self.auth("a1"), Self.auth("a2")], forgets: 0)
        c.choose("auth:a1", .inApp)
        c.choose("auth:a2", .system)
        #expect(await answer(c, note("a2")) == .usual)
        #expect(await answer(c, note("a1")) == .inApp)
    }

    /// The newer request whose notification shows no banner took the in-app banner: its notification (if any) gets the sound.
    @Test func theNewestThatReplacedTheBannerGetsTheInAppChoice() async {
        let c = choices()
        c.choose("auth:a1", .inApp)
        c.choose("auth:a2", .inApp)
        #expect(await answer(c, note("a2")) == .inApp)
    }

    @Test func aChoiceIsMadeOnce() {
        let c = choices()
        #expect(c.choose("auth:a1", .system) == .system)
        #expect(c.choose("auth:a1", .inApp) == .system)
    }

    /// Kept however the banner closed, until the entry leaves the open list.
    @Test func theChoiceIsKeptUntilTheEntryLeavesTheOpenList() async {
        let c = choices()
        c.listed([Self.auth("a1")], forgets: 0)
        c.choose("auth:a1", .inApp)
        c.listed([Self.auth("a1")], forgets: 0)
        #expect(await answer(c, note()) == .inApp, "a late notification after the banner closed")
        c.listed([], forgets: 0)
        #expect(c.choices["auth:a1"] == nil)
        #expect(await answer(c, note()) == .remove, "answered: removed")
    }

    // MARK: - A notification before its entry

    @Test func anEntryWithinTwoSecondsGivesTheInAppChoice() async throws {
        let c = choices()
        let task = try await waiting(c, note())
        #expect(clock.asked == [BannerChoices.wait])
        c.choose("auth:a1", .inApp)
        #expect(await task.value == .inApp)
    }

    @Test func noEntryByTwoSecondsGivesTheUsualOptionsAndNoBannerLater() async throws {
        let c = choices()
        let task = try await waiting(c, note())
        clock.pass(BannerChoices.wait)
        #expect(await task.value == .usual)
        #expect(c.choose("auth:a1", .inApp) == .system, "the entry, when it comes, gets no in-app banner")
    }

    /// The entry and the deadline in the same moment: answered once (a second resume would trap).
    @Test func theEntryAndTheDeadlineTogetherAnswerOnce() async throws {
        let c = choices()
        let task = try await waiting(c, note())
        clock.pass(BannerChoices.wait)
        c.choose("auth:a1", .inApp)
        #expect(await task.value == .inApp)
        for _ in 0..<50 { await Task.yield() }
    }

    @Test func twoNotificationsOfOneRequestBothWaitAndBothAreAnswered() async throws {
        let c = choices()
        let one = try await waiting(c, note())
        let two = try await waiting(c, note())
        c.choose("auth:a1", .inApp)
        let answers = [await one.value, await two.value]
        #expect(answers == [.inApp, .inApp])
    }

    @Test func aWaitThatEndsUnderALockHoldOrTheAppLockIsRemoved() async throws {
        for choice in [BannerChoices.Choice.inApp, nil] {
            let c = choices()
            state.blocked = false
            let task = try await waiting(c, note())
            state.blocked = true
            if let choice { c.choose("auth:a1", choice) } else { clock.pass(BannerChoices.wait) }
            #expect(await task.value == .remove, "entry listed: \(choice != nil)")
        }
    }

    /// A wait that runs out with no entry and the scene no longer active: removed, with no choice recorded.
    @Test func aWaitThatEndsWithTheSceneInactiveAndNoEntryIsRemoved() async throws {
        let c = choices()
        let task = try await waiting(c, note())
        state.active = false
        clock.pass(BannerChoices.wait)
        #expect(await task.value == .remove)
        #expect(c.choices["auth:a1"] == nil)
    }

    /// The scene went inactive during the wait (Control Center, a system alert, the app switcher) and the entry was kept
    /// then, where no in-app banner could show: the system banner chosen as it was kept answers, the usual options, so the
    /// request still gets a banner (chosen; not in the spec).
    @Test func anEntryKeptDuringTheWaitWithTheSceneInactiveGetsTheUsualOptions() async throws {
        let c = choices()
        let task = try await waiting(c, note())
        state.active = false
        c.gatesOpen = false
        c.listed([Self.auth("a1")], forgets: 0)
        c.choose("auth:a1", .system)
        #expect(await task.value == .usual)
    }

    @Test func aWaitThatEndsAfterTheRequestExpiredIsRemoved() async throws {
        let now = State()
        let c = BannerChoices(now: { now.now }, sleep: { [clock] in try await clock.sleep($0) })
        c.gatesOpen = true
        let task = try await waiting(c, note())
        c.listed([Self.auth("a1", exp: Self.t.addingTimeInterval(1))], forgets: 0)
        now.now = Self.t.addingTimeInterval(2)
        clock.pass(BannerChoices.wait)
        #expect(await task.value == .remove)
    }

    // MARK: - Before the wait

    @Test func aBlockedRequestIsRemovedWithNoWait() async {
        let c = choices()
        c.choose("auth:a1", .inApp)
        state.blocked = true
        #expect(await answer(c, note()) == .remove)
        #expect(await answer(c, note(replay: true)) == .remove, "before the unchanged cases")
        #expect(clock.asked.isEmpty)
    }

    @Test func aKnownAnsweredOrExpiredRequestIsRemovedWithNoWait() async {
        let c = choices()
        c.listed([Self.auth("a1"), Self.auth("a2", conn: "c2", exp: Self.t)], forgets: 0)
        c.listed([Self.auth("a2", conn: "c2", exp: Self.t)], forgets: 0)
        #expect(await answer(c, note("a1")) == .remove, "answered")
        #expect(await answer(c, note("a2", connection: "c2")) == .remove, "expired")
        #expect(clock.asked.isEmpty)
    }

    /// Entries dropped with the list (a lock, a hold, a wipe) were not answered: a replay after the check still shows.
    @Test func anEntryDroppedWithTheListIsNotKnownAsAnswered() async {
        let c = choices()
        c.listed([Self.auth("a1")], forgets: 0)
        c.listed([], forgets: 1)
        #expect(await answer(c, note(replay: true)) == .usual)
    }

    /// A batch's notification (before phase P its item's, with the count of a later ask) is judged by its batch: removed only
    /// when no ask of it is still open.
    @Test func aBatchsNotificationIsJudgedByItsBatch() async {
        let c = choices()
        c.listed([Self.auth("a1"), Self.auth("a2")], forgets: 0)
        c.listed([Self.auth("a2")], forgets: 0)
        #expect(await answer(c, note("a1", update: true, laterAsk: 2)) == .usual, "the later ask is open: an update in place")
        #expect(await answer(c, note("a1", laterAsk: 2)) == .usual, "no wait for an entry that ended")
        #expect(clock.asked.isEmpty)
        c.listed([], forgets: 0)
        #expect(await answer(c, note("a1", update: true, laterAsk: 2)) == .remove)
    }

    /// A single request's notification (no later ask) ends with its own request, though the same connection has another ask
    /// open.
    @Test func aSingleRequestsNotificationEndsWithItsRequestWhateverItsConnectionHasOpen() async {
        let c = choices()
        c.listed([Self.auth("a1"), Self.auth("a2")], forgets: 0)
        c.listed([Self.auth("a2")], forgets: 0)
        #expect(await answer(c, note("a1")) == .remove)
        #expect(await answer(c, note("a1", update: true)) == .remove)
        #expect(clock.asked.isEmpty)
    }

    @Test func theReplayGetsTheUsualOptionsAndNoInAppBanner() async {
        let c = choices()
        #expect(await answer(c, note(replay: true)) == .usual)
        #expect(c.choices.isEmpty && clock.asked.isEmpty)
    }

    @Test func anUpdateInPlaceGetsTheUsualOptions() async {
        let c = choices()
        #expect(await answer(c, note(update: true)) == .usual)
        #expect(clock.asked.isEmpty)
    }

    @Test func aRequestThatIsNotTimeCriticalGetsTheUsualOptionsWithNoWait() async {
        let c = choices()
        #expect(await answer(c, note("g1", kind: "grant.request")) == .usual)
        #expect(await answer(c, note("r1", kind: "connection.request")) == .usual)
        #expect(clock.asked.isEmpty)
    }

    @Test func whereTheBannerCannotShowTheSystemBannerIsChosenWithNoWait() async {
        let c = choices()
        c.gatesOpen = false
        #expect(await answer(c, note()) == .usual)
        #expect(c.choices["auth:a1"] == .system && clock.asked.isEmpty)
    }

    /// A request the in-app banner was for keeps its sound and the list only however the banner closed, even once the shell
    /// says no banner can show.
    @Test func aKeptInAppChoiceHoldsWhenTheGatesClose() async {
        let c = choices()
        c.listed([Self.auth("a1")], forgets: 0)
        c.choose("auth:a1", .inApp)
        c.gatesOpen = false
        #expect(await answer(c, note()) == .inApp)
        #expect(c.choices["auth:a1"] == .inApp && clock.asked.isEmpty)
    }

    /// Choices for keys whose entry never came are kept up to a limit, the oldest going first; a listed key's is not counted.
    @Test func choicesForKeysNeverListedAreCappedOldestFirst() {
        let c = choices()
        c.listed([Self.auth("open")], forgets: 0)
        c.choose("auth:open", .inApp)
        let n = BannerChoices.unlistedLimit
        for i in 0...n { c.choose("auth:x\(i)", .system) }
        #expect(c.choices.count == n + 1)
        #expect(c.choices["auth:x0"] == nil && c.choices["auth:x1"] == .system && c.choices["auth:x\(n)"] == .system)
        #expect(c.choices["auth:open"] == .inApp)
    }

    @Test func aNotificationOfNoRequestGetsTheUsualOptions() async {
        let c = choices()
        #expect(await answer(c, note("m1", kind: "message.received")) == .usual)
    }

    @Test func sessionAndHeldDeviceRequestsWait() async throws {
        let c = choices()
        for kind in ["device.session.pending", "approval.pending"] {
            let task = try await waiting(c, note("d1", kind: kind))
            c.choose("device:\(kind):d1", .inApp)
            #expect(await task.value == .inApp)
        }
    }
}
