import Foundation
import os
import Testing
@testable import VettIDApprovals
@testable import VettIDData

/// One banner per request (IOS-PLAN 0.1.94 §4.12) across the banner and its choices together: the notification's answer and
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
/// The device test of the banner (`testStagingApprovalsArrival`) covers a single request on its own.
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

    static func answer(_ b: ArrivalBanner, _ n: BannerChoices.Note) async -> BannerChoices.Answer {
        await b.choices.answer(n, blocked: { false }, active: { true })
    }

    func settle() async { for _ in 0..<50 { await Task.yield() } }

    // MARK: - A choice made before the entry exists

    /// The notification's wait ran out with no entry: the request got the system banner, and the choice is kept by its key
    /// with no entry yet. The entry, listed later where the banner could show, gets no in-app banner, and its notification,
    /// presented again, keeps the usual options with no second wait.
    @Test func aLateEntryAfterTheWaitRanOutGetsNoBannerAndItsNotificationKeepsTheUsualOptions() async {
        let b = banner()
        b.update(entries: [], mayShow: true, text: { $0.key })
        #expect(b.choices.gatesOpen == true)
        let note = Self.note("a1", connection: "c1")
        let task = Task { await Self.answer(b, note) }
        await clock.waitForAsks(1)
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

    // MARK: - Two requests: the residual

    /// While A's in-app banner shows, B arrives and its notification shows a banner: B gets the usual options (its system
    /// banner may cover A's View), A's banner stays, A stays in the open list (the indicator and the Approvals list), and
    /// A's notification keeps `[.list, .sound]`, also after A's banner closed by its time.
    @Test func aSecondRequestWhileABannerShowsGetsTheUsualOptionsAndTheFirstKeepsItsBannerAndItsPlace() async {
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

        await clock.waitForAsks(1)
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
