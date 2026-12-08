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

    func answer(_ c: BannerChoices, _ n: Note, posted: @escaping () -> Bool = { true }) async -> BannerChoices.Answer {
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
    @Test func theDeadlineIsFixedWhenTheWaitIsRegistered() async {
        let base = ContinuousClock.now
        let instant = OSAllocatedUnfairLock(initialState: base)
        let deadlines = OSAllocatedUnfairLock(initialState: [ContinuousClock.Instant]())
        let release = OSAllocatedUnfairLock(initialState: false)
        let c = BannerChoices(now: { Self.t }, instant: { instant.withLock { $0 } }, sleepUntil: { d in
            deadlines.withLock { $0.append(d) }
            while !release.withLock({ $0 }) {
                try Task.checkCancellation()
                await Task.yield()
            }
        })
        c.gatesOpen = true
        let task = Task { await answer(c, Self.note()) }
        while c.waitingKeys == 0 { await Task.yield() }
        instant.withLock { $0 = base.advanced(by: .seconds(5)) }
        for _ in 0..<2_000 where deadlines.withLock({ $0.isEmpty }) { await Task.yield() }
        #expect(deadlines.withLock { $0 } == [base.advanced(by: BannerChoices.wait)])
        release.withLock { $0 = true }
        #expect(await task.value == .usual)
    }

    /// A call cancelled during its wait ends at once and records nothing: no choice for its key (its entry, when it comes, is
    /// judged as new), and nothing left waiting.
    @Test func aCancelledWaitRecordsNothing() async {
        let c = choices()
        let task = Task { await answer(c, Self.note()) }
        await clock.waitForAsks(1)
        task.cancel()
        await settle()
        clock.pass(BannerChoices.wait)
        _ = await task.value
        await settle()
        #expect(c.choices["auth:a1"] == nil)
        #expect(c.waitingKeys == 0)
    }

    /// No key is left with an empty list of waiters: after a wait runs out, one with no choice made (its notification gone),
    /// after one moves to a later ask's key, and after a later ask is kept with none waiting.
    @Test func noEmptyWaiterListIsKept() async {
        let c = choices()
        let first = Task { await answer(c, Self.note()) }
        await clock.waitForAsks(1)
        clock.pass(BannerChoices.wait)
        _ = await first.value
        #expect(c.waitingKeys == 0, "after a wait ran out")
        let gone = Task { await answer(c, Self.note("a9"), posted: { false }) }
        await clock.waitForAsks(2)
        clock.pass(BannerChoices.wait)
        #expect(await gone.value == .remove)
        #expect(c.waitingKeys == 0, "after a wait ran out with no choice made")
        c.laterAsk(itemID: "batch-1", count: 2, key: "auth:a2")
        #expect(c.waitingKeys == 0, "a later ask kept with none waiting")
        c.laterSeen(LaterChange(itemID: "batch-1", count: 3))
        let later = Task { await answer(c, Self.note(item: "batch-1", laterAsk: 3)) }
        await clock.waitForAsks(3)
        c.laterAsk(itemID: "batch-1", count: 3, key: "auth:a3")
        #expect(c.waitingKeys == 1, "moved to the ask's key")
        clock.pass(BannerChoices.wait)
        _ = await later.value
        #expect(c.waitingKeys == 0, "after a moved wait ran out")
    }

    /// A notification removed during its wait (its item read, the feed cleared) is no longer posted: none, and no choice.
    @Test func aNotificationRemovedDuringItsWaitGetsNoneAndRecordsNothing() async {
        let c = choices()
        let posted = Flag()
        let task = Task { await answer(c, Self.note(), posted: { posted.on }) }
        await clock.waitForAsks(1)
        posted.on = false
        clock.pass(BannerChoices.wait)
        #expect(await task.value == .remove)
        #expect(c.choices["auth:a1"] == nil)
    }

    // MARK: - A batch's later ask

    /// Past the cap of batch changes remembered, a change whose ask is still open is kept: its notification is answered by its
    /// ask's choice, with no wait.
    @Test func aLinkWhoseAskIsOpenIsKeptPastTheCap() async {
        let c = choices()
        c.laterAsk(itemID: "batch-0", count: 2, key: "auth:x0")
        c.listed([Self.auth("x0")], forgets: 0)
        c.choose("auth:x0", .inApp)
        for i in 1...BannerChoices.laterLimit { c.laterAsk(itemID: "batch-\(i)", count: 2, key: "auth:y\(i)") }
        #expect(await answerNow(c, Note(kind: Self.signin, ref: "f0", connectionID: "c1", itemID: "batch-0", laterAsk: 2)) == .inApp)
        #expect(clock.asked.isEmpty, "no wait")
    }

    /// A later ask known as answered while another ask of its batch is open: the usual options with no wait, and no choice
    /// recorded for it.
    @Test func aLaterAskKnownAsAnsweredGetsTheUsualOptionsWithNoWait() async {
        let c = choices()
        c.laterAsk(itemID: "batch-1", count: 2, key: "auth:a2")
        c.listed([Self.auth("a2"), Self.auth("a3")], forgets: 0)
        c.listed([Self.auth("a3")], forgets: 0)
        #expect(await answerNow(c, Self.note(item: "batch-1", laterAsk: 2)) == .usual)
        #expect(clock.asked.isEmpty, "no wait")
        #expect(c.choices["auth:a2"] == nil)
    }
}
