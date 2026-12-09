import Foundation
import os
import Testing
@testable import VettIDApprovals
@testable import VettIDData

/// One banner per request (IOS-PLAN 0.1.95 §4.12) where the in-app banner cannot show: a sheet, a full-screen cover or an alert
/// over the shell ("the banner unable to show in the front window"), the vault locked, held or due, or a request that expired,
/// each read live as the banner decides and again as it shows.
@MainActor
@Suite struct OneBannerGatesTests {
    typealias Note = BannerChoices.Note

    let clock = ArrivalBannerTests.TestSleep()
    let taps = NotificationOpenInbox()
    static let t = Date(timeIntervalSince1970: 1_800_000_000)
    static let signin = "connection.authenticate.requested"

    /// What is live: a sheet presented, the vault blocked, the time, and whether the notifier's answer has come.
    final class Live: @unchecked Sendable {
        var presented = false
        var blocked = false
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        var answered = false
    }

    let live = Live()

    /// The notifier answers, once [Live/answered] is set, that the item's notification shows no banner.
    func banner() -> ArrivalBanner {
        let live = live
        let clock = clock
        return ArrivalBanner(
            taps: taps, alerted: { _ in
                await waitUntil { live.answered }
                return false
            }, presented: { live.presented }, blocked: { live.blocked }, now: { live.now },
            sleep: { try await clock.sleep($0) },
            choices: BannerChoices(now: { live.now }, sleep: { try await clock.sleep($0) })
        )
    }

    static func ask(_ id: String, exp: Date? = nil) -> PendingApproval {
        .authentication(AuthenticationRequest(requestID: id, connectionID: "c1", context: nil, receivedAt: t, exp: exp, purpose: .signin))
    }

    static func note(_ ref: String) -> Note { Note(kind: signin, ref: ref, connectionID: "c1") }

    func arrive(_ b: ArrivalBanner, _ ref: String) { b.arrived(kind: Self.signin, ref: ref, itemID: "item-\(ref)") }

    func settle() async { for _ in 0..<50 { await Task.yield() } }

    /// The answer of a notification expected with no wait. Should it wait, its 2 s run out, so that it fails rather than hangs.
    func answerNow(_ b: ArrivalBanner, _ n: Note) async -> BannerChoices.Answer {
        let asked = clock.asked.count
        let task = Task { await b.choices.answer(n, blocked: { false }, active: { true }) }
        for _ in 0..<500 where clock.asked.count == asked { await Task.yield() }
        clock.pass(BannerChoices.wait)
        return await task.value
    }

    // MARK: - A sheet over the shell

    /// A sheet is up (any of the app's sheets or covers, not only the account's): the request gets no in-app banner and its
    /// notification the usual options, the system banner; another request's notification, before its entry, gets them with no
    /// wait.
    @Test func withASheetUpARequestGetsTheUsualOptions() async {
        let b = banner()
        live.presented = true
        arrive(b, "a1")
        b.update(entries: [Self.ask("a1")], mayShow: true, text: { $0.key })
        #expect(b.current == nil)
        #expect(b.choices.gatesOpen == false)
        #expect(await answerNow(b, Self.note("a1")) == .usual)
        #expect(await answerNow(b, Self.note("a2")) == .usual)
        #expect(clock.asked.isEmpty, "no wait, and no banner's time")
    }

    /// A sheet that came up after the banner last decided: read again as the banner shows. The newer request that would
    /// replace the banner showing gets the system banner instead, and the banner under the sheet goes.
    @Test func aSheetThatCameUpBeforeTheBannerShowsIsReadThen() async {
        let b = banner()
        arrive(b, "a1")
        b.update(entries: [Self.ask("a1")], mayShow: true, text: { $0.key })
        #expect(b.current?.arrival.key == "auth:a1")
        arrive(b, "a2")
        b.update(entries: [Self.ask("a1"), Self.ask("a2")], mayShow: true, text: { $0.key })
        await settle()
        live.presented = true
        live.answered = true
        await settle()
        b.update(entries: [Self.ask("a1"), Self.ask("a2")], mayShow: true, text: { $0.key })
        #expect(b.current == nil, "under the sheet: gone")
        #expect(b.choices.choices["auth:a2"] == nil && b.dueKeys.contains("auth:a2"), "due once the sheet goes")
        #expect(await answerNow(b, Self.note("a2")) == .usual)
    }

    // MARK: - Read live as a banner shows

    /// A request whose `exp` has passed by the clock as it would show: no banner.
    @Test func anExpiredRequestDoesNotShow() async {
        let b = banner()
        arrive(b, "a1")
        b.update(entries: [Self.ask("a1", exp: Self.t)], mayShow: true, text: { $0.key })
        #expect(b.current == nil)
        #expect(b.choices.choices["auth:a1"] != .inApp)
    }

    /// The newer request expired while the notifier was asked: it does not replace the banner showing.
    @Test func aRequestThatExpiredDuringTheAskDoesNotReplaceTheBanner() async {
        let b = banner()
        arrive(b, "a1")
        b.update(entries: [Self.ask("a1")], mayShow: true, text: { $0.key })
        arrive(b, "a2")
        b.update(entries: [Self.ask("a1"), Self.ask("a2", exp: Self.t.addingTimeInterval(5))], mayShow: true, text: { $0.key })
        await settle()
        live.now = Self.t.addingTimeInterval(6)
        live.answered = true
        await settle()
        #expect(b.current?.arrival.key == "auth:a1")
        #expect(b.choices.choices["auth:a2"] != .inApp)
    }

    /// The vault locked, held or due, or the app lock up, read live as the banner would show (the shell's gates can lag): no
    /// banner.
    @Test func aBlockedRequestDoesNotShowThoughTheShellsGatesAreOpen() async {
        let b = banner()
        live.blocked = true
        arrive(b, "a1")
        b.update(entries: [Self.ask("a1")], mayShow: true, text: { $0.key })
        #expect(b.current == nil)
        #expect(b.choices.choices["auth:a1"] != .inApp)
    }
}
