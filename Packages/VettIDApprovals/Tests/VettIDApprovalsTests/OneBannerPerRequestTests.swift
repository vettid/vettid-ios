import Foundation
import os
import Testing
@testable import VettIDApprovals
@testable import VettIDData

/// One banner per request (IOS-PLAN 0.1.95 §4.12) across the banner and its choices together: the notification's answer and
/// the in-app banner share one ``BannerChoices``, as in the app.
///
/// The two-request case is the spec's stated residual: there is no queue of in-app banners, so while request A's banner shows,
/// request B's notification gets the usual options, and its system banner may cover A's **View**; A stays on the indicator
/// and the Approvals list, and keeps its choice. Its tests:
/// - ``aSecondRequestWhileABannerShowsGetsTheUsualOptionsAndTheFirstKeepsItsBannerAndItsPlace()`` (below);
/// - `ArrivalBannerTests.aSecondRequestDuringABannerGetsItsSystemBannerAndNoInAppOne()` (no in-app banner for B, before or
///   after A's closes);
/// - `BannerChoicesTests.anotherRequestWhileABannerShowsGetsTheUsualOptions()` (the two answers);
/// - `NotificationsTests.aRequestTheInAppBannerIsForGetsItsSoundAndTheListOnly()` in the app's tests (the presentation
///   options `willPresent` gives each).
/// The device test of the banner (`testStagingApprovalsArrival`) covers a single request with no other notification arriving
/// during its banner. A batch's later ask has its own tests (`OneBannerLaterAskTests`).
@MainActor
@Suite struct OneBannerPerRequestTests {
    let clock = ArrivalBannerTests.TestSleep()
    let taps = NotificationOpenInbox()
    /// The items whose latest arrival got a notification that shows a banner.
    let alerting = OSAllocatedUnfairLock(initialState: Set<String>())

    static let signin = "connection.authenticate.requested"
    static let a = Samples.auth("a1", conn: "c1", purpose: .signin)
    static let b = Samples.auth("b1", conn: "c2", purpose: .signin)

    func banner() -> ArrivalBanner {
        let clock = clock
        let alerting = alerting
        let choices = BannerChoices(sleep: { try await clock.sleep($0) })
        return ArrivalBanner(
            taps: taps, alerted: { id in alerting.withLock { $0.remove(id) != nil } }, sleep: { try await clock.sleep($0) },
            choices: choices
        )
    }

    static func note(_ ref: String, connection: String) -> BannerChoices.Note {
        BannerChoices.Note(kind: signin, ref: ref, connectionID: connection)
    }

    static func answer(_ b: ArrivalBanner, _ n: BannerChoices.Note, active: @escaping @MainActor () -> Bool = { true }) async
        -> BannerChoices.Answer {
        await b.choices.answer(n, blocked: { false }, active: active)
    }

    static func entry(_ ref: String) -> PendingApproval { Samples.auth(ref, conn: "c1", purpose: .signin) }

    /// [ref]'s notification waits its 2 s and runs out with no entry: the usual options.
    func ranOut(_ b: ArrivalBanner, _ ref: String) async throws {
        let asked = clock.asked.count
        let task = Task { await Self.answer(b, Self.note(ref, connection: "c1")) }
        try await clock.waitForAsks(asked + 1)
        clock.pass(BannerChoices.wait)
        #expect(await task.value == .usual, "\(ref)")
    }

    /// [ref]'s entry comes, listed with [open], where the banner can show.
    func comes(_ b: ArrivalBanner, _ ref: String, open: [String] = []) async {
        b.arrived(kind: Self.signin, ref: ref, itemID: "item-\(ref)")
        b.update(entries: (open + [ref]).map(Self.entry), mayShow: true, text: { $0.key })
        await settle()
    }

    func settle() async { for _ in 0..<50 { await Task.yield() } }

    // MARK: - A choice made before the entry exists

    /// The notification's wait ran out with no entry: the request got the system banner, and the choice is kept by its key
    /// with no entry yet. The entry, listed later where the banner could show, gets no in-app banner, and its notification,
    /// presented again, keeps the usual options with no second wait.
    @Test func aLateEntryAfterTheWaitRanOutGetsNoBannerAndItsNotificationKeepsTheUsualOptions() async throws {
        let b = banner()
        b.update(entries: [], mayShow: true, text: { $0.key })
        #expect(b.choices.gatesOpen == true)
        let note = Self.note("a1", connection: "c1")
        let task = Task { await Self.answer(b, note) }
        try await clock.waitForAsks(1)
        #expect(clock.asked == [BannerChoices.wait])
        clock.pass(BannerChoices.wait)
        #expect(await task.value == .usual)
        #expect(b.choices.choices == ["auth:a1": .system] && !b.choices.isOpen("auth:a1"), "kept with no entry yet")

        b.arrived(kind: Self.signin, ref: "a1", itemID: "item-a")
        b.update(entries: [Self.a], mayShow: true, text: { $0.key })
        await settle()
        #expect(b.current == nil, "no in-app banner for the late entry")
        #expect(b.choices.choices["auth:a1"] == .system && b.choices.isOpen("auth:a1"))
        #expect(await Self.answer(b, note) == .usual)
        #expect(clock.asked == [BannerChoices.wait], "no second wait, and no banner's time asked")
    }

    // MARK: - The choices kept with no entry: 256, the oldest dropped first

    /// After 257 waits that ran out with no entry, the 1st `ref`'s choice was dropped, but its system banner is still known as
    /// delivered by its own key (kept for 512 keys): its entry gets no in-app banner, nor does the 2nd's, whose choice is kept.
    @Test func after257WaitsNeitherTheFirstNorTheSecondGetsABanner() async throws {
        let b = banner()
        b.update(entries: [], mayShow: true, text: { $0.key })
        for i in 1...257 { try await ranOut(b, "x\(i)") }
        #expect(b.choices.choices["auth:x1"] == nil && b.choices.choices["auth:x2"] == .system, "the 1st's choice dropped")
        await comes(b, "x1")
        #expect(b.current == nil, "delivered by its own key")
        await comes(b, "x2", open: ["x1"])
        #expect(b.current == nil, "the 2nd's choice is kept")
        #expect(await Self.answer(b, Self.note("x2", connection: "c1")) == .usual)
    }

    /// After 256 such waits, one of their entries coming and one more wait, the 1st `ref`'s choice is still kept: a choice
    /// whose entry came no longer counts toward the 256.
    @Test func aChoiceWhoseEntryCameIsNotCountedTowardTheCap() async throws {
        let b = banner()
        b.update(entries: [], mayShow: true, text: { $0.key })
        for i in 1...256 { try await ranOut(b, "x\(i)") }
        await comes(b, "x2")
        #expect(b.current == nil, "the 2nd's entry: its choice kept")
        try await ranOut(b, "x257")
        await comes(b, "x1", open: ["x2"])
        #expect(b.current == nil, "the 1st's entry still gets none")
        #expect(await Self.answer(b, Self.note("x1", connection: "c1")) == .usual)
    }

    // MARK: - A wait that ends in []

    /// A wait of the app's own notification that ends in `[]` (the scene inactive) records no choice: the entry, coming 3 s
    /// later with the scene active, is judged as new and gets the in-app banner.
    @Test func aWaitThatEndedInNothingRecordsNoChoice() async throws {
        final class Flag: @unchecked Sendable { var on = true }
        let active = Flag()
        let b = banner()
        b.update(entries: [], mayShow: true, text: { $0.key })
        b.arrived(kind: Self.signin, ref: "a1", itemID: "item-a")
        let task = Task { await Self.answer(b, Self.note("a1", connection: "c1"), active: { active.on }) }
        try await clock.waitForAsks(1)
        active.on = false
        b.update(entries: [], mayShow: false, text: { $0.key })
        clock.pass(BannerChoices.wait)
        #expect(await task.value == .remove)
        #expect(b.choices.choices["auth:a1"] == nil, "no choice recorded")
        active.on = true
        b.update(entries: [Self.a], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a1")
        #expect(await Self.answer(b, Self.note("a1", connection: "c1")) == .inApp)
    }

    /// The extension's notification (a push) whose wait ends with the scene not active gets the usual options, kept as the system
    /// banner, so the entry coming later gets no in-app banner (IOS-PLAN §4.12: there a push must show).
    @Test func theExtensionsNotificationWhoseWaitEndsInactiveShows() async throws {
        let b = banner()
        b.update(entries: [], mayShow: true, text: { $0.key })
        b.arrived(kind: Self.signin, ref: "a1", itemID: "item-a")
        var n = Self.note("a1", connection: "c1")
        n.fromExtension = true
        let note = n
        let task = Task { await Self.answer(b, note, active: { false }) }
        try await clock.waitForAsks(1)
        b.update(entries: [], mayShow: false, text: { $0.key })
        clock.pass(BannerChoices.wait)
        #expect(await task.value == .usual)
        #expect(b.choices.choices["auth:a1"] == .system)
        b.update(entries: [Self.a], mayShow: true, text: { $0.key })
        #expect(b.current == nil, "its push showed: no in-app banner as well")
    }

    /// The extension's notification still goes when its wait ends blocked (a lock), ended or no longer posted, the scene not active.
    @Test(arguments: [0, 1, 2]) func theExtensionsNotificationStillGoesBlockedEndedOrRemoved(_ why: Int) async throws {
        final class Flag: @unchecked Sendable { var on = false }
        let blocked = Flag(), posted = Flag()
        posted.on = true
        let b = banner()
        b.update(entries: [], mayShow: true, text: { $0.key })
        b.arrived(kind: Self.signin, ref: "a1", itemID: "item-a")
        var n = Self.note("a1", connection: "c1")
        n.fromExtension = true
        let note = n
        let task = Task {
            await b.choices.answer(note, blocked: { blocked.on }, active: { false }, posted: { posted.on })
        }
        try await clock.waitForAsks(1)
        switch why {
        case 0: blocked.on = true
        case 1:
            // Answered on another device: listed, then gone while the list stays loaded.
            b.update(entries: [Self.a], mayShow: false, text: { $0.key })
            b.update(entries: [], mayShow: false, text: { $0.key })
        default: posted.on = false
        }
        clock.pass(BannerChoices.wait)
        #expect(await task.value == .remove, "case \(why)")
    }

    /// The extension's notification whose wait ends inactive while the iPhone's settings show no banner: no system banner was
    /// delivered, so its system choice is released and the entry, when it comes, gets its in-app banner.
    @Test func theExtensionsNotificationWithBannersOffLeavesTheRequestOwed() async throws {
        let b = banner()
        b.choices.owed.bannersShow = { false }
        b.update(entries: [], mayShow: true, text: { $0.key })
        b.arrived(kind: Self.signin, ref: "a1", itemID: "item-a")
        var n = Self.note("a1", connection: "c1")
        n.fromExtension = true
        let note = n
        let task = Task { await Self.answer(b, note, active: { false }) }
        try await clock.waitForAsks(1)
        clock.pass(BannerChoices.wait)
        _ = await task.value
        #expect(b.choices.choices["auth:a1"] == nil, "released: no banner was delivered")
        b.update(entries: [Self.a], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a1")
    }

    /// The wait ends in `[]` with the scene inactive, and the entry comes while it is still inactive, with no other gate
    /// closed: the arrival is not used up, and its in-app banner shows when the scene is active again. With another gate
    /// closed it gets the system banner as it is kept; no banner was delivered for it, so it is still due its in-app banner,
    /// which shows when the gates open.
    @Test func anEntryKeptWhileOnlyInactiveShowsOnReturn() async throws {
        for other in [false, true] {
            final class Flag: @unchecked Sendable { var on = true }
            let active = Flag()
            let b = banner()
            b.update(entries: [], mayShow: true, text: { $0.key })
            b.arrived(kind: Self.signin, ref: "a1", itemID: "item-a")
            let waits = clock.asked(BannerChoices.wait)
            let task = Task { await Self.answer(b, Self.note("a1", connection: "c1"), active: { active.on }) }
            try await clock.waitForAsks(waits + 1, of: BannerChoices.wait)
            active.on = false
            b.update(entries: [], mayShow: false, onlyInactive: !other, text: { $0.key })
            clock.pass(BannerChoices.wait)
            #expect(await task.value == .remove, "the spec's [] at the wait's end")
            b.update(entries: [Self.a], mayShow: false, onlyInactive: !other, text: { $0.key })
            #expect(b.choices.choices["auth:a1"] == (other ? .system : nil), "other gate: \(other)")
            active.on = true
            b.update(entries: [Self.a], mayShow: true, text: { $0.key })
            #expect(b.current?.arrival.key == "auth:a1", "other gate: \(other)")
        }
    }

    /// Only the scene not being active, of the shell's gates.
    @Test func onlyInactiveIsTheSceneAlone() {
        var g = ArrivalGates()
        #expect(!g.onlyInactive)
        g.active = false
        #expect(g.onlyInactive)
        g.sheet = true
        #expect(!g.onlyInactive)
    }

    // MARK: - A repeat, and the replay

    /// A repeat of the notification with no replay mark, for a `ref` the in-app banner was for: the sound and the list only.
    /// The same with the replay mark (IOS-PLAN §6.7, 0.1.76): the usual options, and no in-app banner.
    @Test func aRepeatKeepsTheSoundAndTheListOnlyAndTheMarkedReplayGetsTheUsualOptions() async {
        let b = banner()
        b.arrived(kind: Self.signin, ref: "a1", itemID: "item-a")
        b.update(entries: [Self.a], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a1")
        b.dismiss()
        #expect(await Self.answer(b, Self.note("a1", connection: "c1")) == .inApp, "a repeat with no mark")
        b.replayBarrier(true) // the passed check whose replay this is
        b.replayBarrier(false)
        var replay = Self.note("a1", connection: "c1")
        replay.replay = true
        #expect(await Self.answer(b, replay) == .usual, "the replay: a system banner")
        b.update(entries: [Self.a], mayShow: true, text: { $0.key })
        #expect(b.current == nil, "and no in-app banner")
    }

    // MARK: - Two requests: the residual

    /// While A's in-app banner shows, B arrives and its notification shows a banner: B gets the usual options (its system
    /// banner may cover A's View), A's banner stays, A stays in the open list (the indicator and the Approvals list), and
    /// A's notification keeps `[.list, .sound]`, also after A's banner closed by its time.
    @Test func aSecondRequestWhileABannerShowsGetsTheUsualOptionsAndTheFirstKeepsItsBannerAndItsPlace() async throws {
        let b = banner()
        b.arrived(kind: Self.signin, ref: "a1", itemID: "item-a")
        b.update(entries: [Self.a], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a1")
        #expect(await Self.answer(b, Self.note("a1", connection: "c1")) == .inApp)

        alerting.withLock { _ = $0.insert("item-b") }
        b.arrived(kind: Self.signin, ref: "b1", itemID: "item-b")
        b.update(entries: [Self.a, Self.b], mayShow: true, text: { $0.key })
        await settle()
        #expect(await Self.answer(b, Self.note("b1", connection: "c2")) == .usual, "B: the usual options, a system banner")
        #expect(b.current?.arrival.key == "auth:a1", "A's banner stays: no queue, no replacement")
        #expect(b.choices.isOpen("auth:a1") && b.choices.isOpen("auth:b1"), "both on the indicator and the Approvals list")
        #expect(b.choices.choices == ["auth:a1": .inApp, "auth:b1": .system])
        #expect(await Self.answer(b, Self.note("a1", connection: "c1")) == .inApp, "A keeps its sound and the list only")

        try await clock.waitForAsks(1)
        clock.pass(ArrivalBanner.shortDuration)
        for _ in 0..<2_000 where b.current != nil { await Task.yield() }
        #expect(b.current == nil)
        b.update(entries: [Self.a, Self.b], mayShow: true, text: { $0.key })
        await settle()
        #expect(b.current == nil, "B gets no in-app banner after A's closed")
        #expect(b.choices.isOpen("auth:a1") && b.choices.choices["auth:a1"] == .inApp)
        #expect(await Self.answer(b, Self.note("a1", connection: "c1")) == .inApp, "kept however the banner closed")
    }
}
