import Foundation
import os
import Testing
@testable import VettIDApprovals
@testable import VettIDData

/// The wait of a notification before its entry (IOS-PLAN 0.1.95 §4.12): its deadline, its end, what it leaves behind, and
/// what a batch's later ask is judged by around it.
@MainActor
@Suite struct BannerChoicesWaitTests {
    typealias Note = BannerChoices.Note

    let clock = ArrivalBannerTests.TestSleep()
    static let t = Date(timeIntervalSince1970: 1_800_000_000)
    static let signin = "connection.authenticate.requested"

    final class Flag: @unchecked Sendable { var on = true }

    func choices() -> BannerChoices {
        let c = BannerChoices(now: { Self.t }, sleep: { [clock] in try await clock.sleep($0) })
        c.gatesOpen = true
        return c
    }

    static func note(_ ref: String = "a1", item: String? = nil, laterAsk: Int? = nil) -> Note {
        Note(kind: signin, ref: ref, connectionID: "c1", itemID: item, laterAsk: laterAsk)
    }

    static func auth(_ id: String) -> PendingApproval {
        .authentication(AuthenticationRequest(requestID: id, connectionID: "c1", context: nil, receivedAt: t, exp: nil, purpose: .signin))
    }

    func answer(_ c: BannerChoices, _ n: Note, posted: @escaping @MainActor () -> Bool = { true }) async -> BannerChoices.Answer {
        await c.answer(n, blocked: { false }, active: { true }, posted: posted)
    }

    /// The answer of a notification expected with no wait. Should it wait, its 2 s run out, so that it fails rather than hangs.
    func answerNow(_ c: BannerChoices, _ n: Note) async -> BannerChoices.Answer {
        let asked = clock.asked.count
        let task = Task { await answer(c, n) }
        for _ in 0..<500 where clock.asked.count == asked { await Task.yield() }
        clock.pass(BannerChoices.wait)
        return await task.value
    }

    func settle() async { for _ in 0..<50 { await Task.yield() } }

    // MARK: - The deadline and the end of a wait

    /// The deadline is fixed as the wait is registered, on the monotonic clock: time that passes before its timer starts does
    /// not lengthen it.
    @Test func theDeadlineIsFixedWhenTheWaitIsRegistered() async throws {
        let base = ContinuousClock.now
        let instant = OSAllocatedUnfairLock(initialState: base)
        let deadlines = OSAllocatedUnfairLock(initialState: [ContinuousClock.Instant]())
        let release = TestGate()
        let c = BannerChoices(now: { Self.t }, instant: { instant.withLock { $0 } }, sleepUntil: { d in
            deadlines.withLock { $0.append(d) }
            try await release.wait()
        })
        c.gatesOpen = true
        let task = Task { await answer(c, Self.note()) }
        try #require(await waitUntil { c.waitingKeys > 0 }, "the wait began")
        instant.withLock { $0 = base.advanced(by: .seconds(5)) }
        #expect(await waitUntil { !deadlines.withLock { $0.isEmpty } })
        #expect(deadlines.withLock { $0 } == [base.advanced(by: BannerChoices.wait)])
        release.open()
        #expect(await task.value == .usual)
    }

    /// A call cancelled during its wait ends at once and records nothing: no choice for its key (its entry, when it comes, is
    /// judged as new), and nothing left waiting.
    @Test func aCancelledWaitRecordsNothing() async throws {
        let c = choices()
        let task = Task { await answer(c, Self.note()) }
        try await clock.waitForAsks(1)
        task.cancel()
        await settle()
        clock.pass(BannerChoices.wait)
        _ = await task.value
        await settle()
        #expect(c.choices["auth:a1"] == nil)
        #expect(c.waitingKeys == 0)
    }

    /// A call cancelled during its wait reads the gates before any fallback: under the lock, the app lock, a hold or a due
    /// check, or with its notification gone, none and removed, never banner options. It still records nothing.
    @Test func aCancelledWaitReadsTheGatesFirst() async throws {
        for gate in ["blocked", "gone"] {
            let c = choices()
            let blocked = Flag()
            blocked.on = false
            let posted = Flag()
            let waits = clock.asked(BannerChoices.wait)
            let task = Task {
                await c.answer(Self.note(), blocked: { blocked.on }, active: { true }, posted: { posted.on })
            }
            try await clock.waitForAsks(waits + 1, of: BannerChoices.wait)
            if gate == "blocked" { blocked.on = true } else { posted.on = false }
            task.cancel()
            #expect(await task.value == .remove, "\(gate)")
            #expect(c.choices["auth:a1"] == nil, "\(gate): nothing recorded")
            clock.pass(BannerChoices.wait)
        }
    }

    /// The same for a batch's later ask waiting for its ask: a cancellation under the lock removes it.
    @Test func aCancelledLaterAsksWaitReadsTheGatesFirst() async throws {
        let c = choices()
        let blocked = Flag()
        blocked.on = false
        c.laterSeen(LaterChange(itemID: "batch-1", count: 2))
        let task = Task {
            await c.answer(Self.note(item: "batch-1", laterAsk: 2), blocked: { blocked.on }, active: { true })
        }
        try await clock.waitForAsks(1)
        blocked.on = true
        task.cancel()
        #expect(await task.value == .remove)
        clock.pass(BannerChoices.wait)
    }

    /// A clock whose deadline passes while the timer has not run yet (its sleep not returned).
    final class StuckTimer: @unchecked Sendable {
        let base = ContinuousClock.now
        let instant: OSAllocatedUnfairLock<ContinuousClock.Instant>
        /// Opened, the timer's sleep returns; until then it waits parked, never polling.
        let release = TestGate()
        init() { instant = OSAllocatedUnfairLock(initialState: base) }

        @MainActor func choices() -> BannerChoices {
            let instant = instant
            let c = BannerChoices(now: { BannerChoicesWaitTests.t }, instant: { instant.withLock { $0 } }, sleepUntil: { [release] _ in
                try await release.wait()
            })
            c.gatesOpen = true
            return c
        }
    }

    /// The deadline passed, its timer not run yet: an entry kept then comes after the wait ran out. Its choice is the system
    /// banner, the notification gets the usual options, and the in-app one is refused.
    @Test func aChoiceAfterThePendingDeadlineLosesToTheTimeout() async throws {
        let stuck = StuckTimer()
        let c = stuck.choices()
        let task = Task { await answer(c, Self.note()) }
        try #require(await waitUntil { c.waitingKeys > 0 }, "the wait began")
        stuck.instant.withLock { $0 = stuck.base.advanced(by: BannerChoices.wait) }
        #expect(c.choose("auth:a1", .inApp) == .system)
        #expect(await task.value == .usual)
        stuck.release.open()
    }

    /// Before the deadline the entry's choice wins, and answers the wait.
    @Test func aChoiceBeforeThePendingDeadlineAnswersTheWait() async throws {
        let stuck = StuckTimer()
        let c = stuck.choices()
        let task = Task { await answer(c, Self.note()) }
        try #require(await waitUntil { c.waitingKeys > 0 }, "the wait began")
        stuck.instant.withLock { $0 = stuck.base.advanced(by: .milliseconds(1_999)) }
        #expect(c.choose("auth:a1", .inApp) == .inApp)
        #expect(await task.value == .inApp)
        stuck.release.open()
    }

    /// The timeout's choice is made as the timer ends the wait, not later when the caller runs: by the time the wait has left
    /// its key, the system banner is recorded.
    @Test func theTimeoutsChoiceIsMadeAsTheWaitEnds() async throws {
        let c = choices()
        let task = Task { await answer(c, Self.note()) }
        try await clock.waitForAsks(1)
        clock.pass(BannerChoices.wait)
        try #require(await waitUntil { c.waitingKeys == 0 }, "the wait ended")
        #expect(c.choices["auth:a1"] == .system)
        #expect(c.choose("auth:a1", .inApp) == .system)
        #expect(await task.value == .usual)
    }

    /// No key is left with an empty list of waiters: after a wait runs out, one with no choice made (its notification gone),
    /// after one moves to a later ask's key, and after a later ask is kept with none waiting.
    @Test func noEmptyWaiterListIsKept() async throws {
        let c = choices()
        let first = Task { await answer(c, Self.note()) }
        try await clock.waitForAsks(1)
        clock.pass(BannerChoices.wait)
        _ = await first.value
        #expect(c.waitingKeys == 0, "after a wait ran out")
        let posted = Flag()
        posted.on = true
        let gone = Task { await answer(c, Self.note("a9"), posted: { posted.on }) }
        try await clock.waitForAsks(2)
        posted.on = false
        clock.pass(BannerChoices.wait)
        #expect(await gone.value == .remove)
        #expect(c.waitingKeys == 0, "after a wait ran out with no choice made")
        c.laterTaken(LaterChange(itemID: "batch-1", count: 2), banner: "auth:a2")
        #expect(c.waitingKeys == 0, "a later ask kept with none waiting")
        c.laterSeen(LaterChange(itemID: "batch-1", count: 3))
        let later = Task { await answer(c, Self.note(item: "batch-1", laterAsk: 3)) }
        try await clock.waitForAsks(3)
        c.laterTaken(LaterChange(itemID: "batch-1", count: 3), banner: "auth:a3")
        #expect(c.waitingKeys == 1, "moved to the ask's key")
        clock.pass(BannerChoices.wait)
        _ = await later.value
        #expect(c.waitingKeys == 0, "after a moved wait ran out")
    }

    /// A notification removed during its wait (its item read, the feed cleared) is no longer posted: none, and no choice.
    @Test func aNotificationRemovedDuringItsWaitGetsNoneAndRecordsNothing() async throws {
        let c = choices()
        let posted = Flag()
        let task = Task { await answer(c, Self.note(), posted: { posted.on }) }
        try await clock.waitForAsks(1)
        posted.on = false
        clock.pass(BannerChoices.wait)
        #expect(await task.value == .remove)
        #expect(c.choices["auth:a1"] == nil)
    }

    // MARK: - A batch's later ask

    /// A count that jumps far is one change, not one per count, and a notification within it is known as the change's.
    @Test func aCountThatJumpsFarIsOneChange() async {
        var arrivals = ApprovalArrivals()
        let item = { (n: Int) in [ArrivalFeedItem(itemID: "batch-1", kind: Self.signin, connectionID: "c1", count: n)] }
        arrivals.itemsChanged(item(2))
        let changes = arrivals.itemsChanged(item(10_000))
        #expect(changes == [LaterChange(itemID: "batch-1", counts: 3...10_000)])
        let c = choices()
        for change in changes { c.laterSeen(change) }
        c.laterTaken(changes[0], banner: nil)
        #expect(await answerNow(c, Self.note(item: "batch-1", laterAsk: 5_000)) == .usual)
        #expect(clock.asked.isEmpty, "no wait")
    }

    /// A change dropped from those waiting by the cap is not taken for an item first seen at its count: its notification does
    /// not take the first ask's choice (the in-app banner here), and gets the usual options.
    @Test func aChangeDroppedByTheCapIsNotTakenForAFirstSeenItem() async {
        let c = choices()
        c.listed([Self.auth("a1")], forgets: 0)
        c.choose("auth:a1", .inApp)
        c.laterSeen(LaterChange(itemID: "batch-0", count: 2))
        for i in 1...BannerChoices.laterLimit { c.laterSeen(LaterChange(itemID: "batch-\(i)", count: 2)) }
        #expect(await answerNow(c, Self.note(item: "batch-0", laterAsk: 2)) == .usual)
        #expect(await answerNow(c, Self.note(item: "batch-new", laterAsk: 2)) == .inApp, "an item first seen at its count")
    }

    /// The feed cleared (a lock, a hold, a wipe): the batch changes, their claims and the keys known as answered or expired go.
    /// A change seen before is then not waited for (the item is first seen at its count when it comes back), a claim made
    /// before answers nothing, and a key answered before is judged again.
    @Test func aClearedFeedForgetsTheChangesTheClaimsAndTheEndedKeys() async throws {
        let c = choices()
        c.listed([Self.auth("a1"), Self.auth("a9")], forgets: 0)
        c.listed([Self.auth("a1")], forgets: 0)
        c.choose("auth:a1", .inApp)
        c.laterSeen(LaterChange(itemID: "batch-1", count: 2))
        c.laterSeen(LaterChange(itemID: "batch-2", count: 2))
        let ran = Task { await answer(c, Self.note(item: "batch-2", laterAsk: 2)) }
        try await clock.waitForAsks(1)
        clock.pass(BannerChoices.wait)
        #expect(await ran.value == .usual, "its wait ran out: a claim")
        #expect(await answerNow(c, Self.note("a9")) == .remove, "known as answered")
        c.feedCleared()
        #expect(await answerNow(c, Self.note(item: "batch-1", laterAsk: 2)) == .inApp, "judged by its own key, with no wait")
        #expect(await answerNow(c, Self.note(item: "batch-2", laterAsk: 2)) == .inApp, "no claim left")
        let asked = clock.asked.count
        #expect(await answerNow(c, Self.note("a9")) == .usual, "judged again: it waits")
        #expect(clock.asked.count == asked + 1)
    }

    /// Past the cap of batch changes remembered, a change whose ask is still open is kept: its notification is answered by its
    /// ask's choice, with no wait.
    @Test func aLinkWhoseAskIsOpenIsKeptPastTheCap() async {
        let c = choices()
        c.laterTaken(LaterChange(itemID: "batch-0", count: 2), banner: "auth:x0")
        c.listed([Self.auth("x0")], forgets: 0)
        c.choose("auth:x0", .inApp)
        for i in 1...BannerChoices.laterLimit { c.laterTaken(LaterChange(itemID: "batch-\(i)", count: 2), banner: "auth:y\(i)") }
        #expect(await answerNow(c, Note(kind: Self.signin, ref: "f0", connectionID: "c1", itemID: "batch-0", laterAsk: 2)) == .inApp)
        #expect(clock.asked.isEmpty, "no wait")
    }

    /// A later ask whose banner ask is known as answered while another ask of its batch is open: no in-app banner comes, so
    /// the usual options with no wait, and no choice recorded for it.
    @Test func aLaterAskWhoseBannerAskIsKnownAsAnsweredGetsTheUsualOptionsWithNoWait() async {
        let c = choices()
        c.laterTaken(LaterChange(itemID: "batch-1", count: 2), banner: "auth:a2")
        c.listed([Self.auth("a2"), Self.auth("a3")], forgets: 0)
        c.listed([Self.auth("a3")], forgets: 0)
        #expect(await answerNow(c, Self.note(item: "batch-1", laterAsk: 2)) == .usual)
        #expect(clock.asked.isEmpty, "no wait")
        #expect(c.choices["auth:a2"] == nil)
    }
}
