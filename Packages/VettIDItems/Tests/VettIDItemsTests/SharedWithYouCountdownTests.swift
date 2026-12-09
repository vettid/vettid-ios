import Foundation
import Testing
import VettIDData
import VettIDDataTesting
@testable import VettIDItems

/// A `rate_limited` refusal's "Try again in …" (0.23.0 §10.12 `retry_after`) counts down to its deadline on a monotonic
/// clock, one tick at a time, as the other waits do.
extension SharingViewModelsTests {
    /// Each tick comes five minutes of that clock late: the wait shows five minutes less each time, and once the deadline
    /// passes the refusal stays without its "Try again in …".
    @Test func aRateLimitedWaitCountsDownToItsDeadline() async {
        sharing.received = [
            GrantView(grantID: "g6", connectionID: "c1", direction: .received, itemRef: "x2", name: "Card", category: "insurance"),
        ]
        (sharing.refusals["g6"], sharing.retryAfter["g6"]) = ("rate_limited", 720)
        let gate = AsyncStream<Void>.makeStream()
        let ticks = CountdownTicks(gate.stream)
        let wait = FakeWaitClock()
        let vm = SharedWithYouViewModel(
            connectionID: "c1", sharing: sharing, items: items, connections: social, now: { wait.now() },
            tick: { await ticks.next(); wait.advance(seconds: 300) }
        )
        await vm.settle()
        vm.fetch("g6")
        await vm.settle()
        let text = { vm.state.retrySeconds["g6"].map { ItemsText.retry(seconds: $0) } }
        #expect(vm.state.retrySeconds["g6"] == 720 && text() == "Try again in 12 minutes.")
        gate.continuation.yield()
        #expect(await eventually(within: .seconds(3)) { vm.state.retrySeconds["g6"] == 420 })
        #expect(text() == "Try again in 7 minutes.")
        gate.continuation.yield()
        #expect(await eventually(within: .seconds(3)) { vm.state.retrySeconds["g6"] == 120 })
        #expect(text() == "Try again in 2 minutes.")
        gate.continuation.yield()
        #expect(await eventually(within: .seconds(3)) { vm.state.retrySeconds["g6"] == nil })
        #expect(vm.state.retryAt["g6"] == nil && vm.state.refused["g6"] == "rate_limited")
        gate.continuation.finish()
    }

    /// One ticker for every grant: a grant refused while another's countdown runs is counted from its own deadline. A tick
    /// that comes before any of the clock passed takes nothing from it, and it ends at its deadline, not a second early.
    @Test func aGrantJoiningARunningCountdownKeepsItsOwnDeadline() async {
        sharing.received = ["g6", "g7"].map {
            GrantView(grantID: $0, connectionID: "c1", direction: .received, itemRef: "x\($0)", name: "Card", category: "insurance")
        }
        (sharing.refusals["g6"], sharing.retryAfter["g6"]) = ("rate_limited", 720)
        (sharing.refusals["g7"], sharing.retryAfter["g7"]) = ("rate_limited", 61)
        let gate = AsyncStream<Void>.makeStream()
        let ticks = CountdownTicks(gate.stream)
        let wait = FakeWaitClock()
        let step = CountdownStep()
        let vm = SharedWithYouViewModel(
            connectionID: "c1", sharing: sharing, items: items, connections: social, now: { wait.now() },
            tick: { await ticks.next(); wait.advance(seconds: step.seconds) }
        )
        await vm.settle()
        vm.fetch("g6")
        await vm.settle()
        step.seconds = 300
        gate.continuation.yield()
        #expect(await eventually(within: .seconds(3)) { vm.state.retrySeconds["g6"] == 420 })
        // g7 joins the running ticker; the next tick comes before the clock moved.
        vm.fetch("g7")
        await vm.settle()
        #expect(vm.state.retrySeconds["g7"] == 61)
        step.seconds = 0
        gate.continuation.yield()
        // The third request for a tick comes only once the second tick was applied.
        #expect(await eventually(within: .seconds(3)) { ticks.requests == 3 })
        #expect(vm.state.retrySeconds["g7"].map { ItemsText.retry(seconds: $0) } == "Try again in 2 minutes.", "not a second taken")
        // 60 s later one second is left; at 61 s the wait is over, and g6's goes on.
        step.seconds = 60
        gate.continuation.yield()
        #expect(await eventually(within: .seconds(3)) { vm.state.retrySeconds["g7"] == 1 })
        #expect(vm.state.retrySeconds["g7"].map { ItemsText.retry(seconds: $0) } == "Try again in 1 minute.")
        #expect(vm.state.retryAt["g7"]?.remaining(now: wait.now()) == 1)
        step.seconds = 1
        gate.continuation.yield()
        #expect(await eventually(within: .seconds(3)) { vm.state.retrySeconds["g7"] == nil })
        #expect(vm.state.retrySeconds["g6"] != nil)
        gate.continuation.finish()
    }

    /// The screen is drawn again only when the words change: ticks inside one minute's words leave the state as it is.
    @Test func aTickThatKeepsTheWordsWritesNothing() async {
        sharing.received = [
            GrantView(grantID: "g6", connectionID: "c1", direction: .received, itemRef: "x2", name: "Card", category: "insurance"),
        ]
        (sharing.refusals["g6"], sharing.retryAfter["g6"]) = ("rate_limited", 720)
        let gate = AsyncStream<Void>.makeStream()
        let ticks = CountdownTicks(gate.stream)
        let wait = FakeWaitClock()
        let vm = SharedWithYouViewModel(
            connectionID: "c1", sharing: sharing, items: items, connections: social, now: { wait.now() },
            tick: { await ticks.next(); wait.advance(seconds: 30) }
        )
        await vm.settle()
        vm.fetch("g6")
        await vm.settle()
        let before = vm.state
        gate.continuation.yield()
        // The second request for a tick comes only once the first tick was applied.
        #expect(await eventually(within: .seconds(3)) { ticks.requests == 2 })
        #expect(vm.state == before, "690 s still reads 12 minutes")
        gate.continuation.yield()
        #expect(await eventually(within: .seconds(3)) { vm.state.retrySeconds["g6"] == 660 }, "11 minutes")
        gate.continuation.finish()
    }

    /// A tick that fails ends its ticker, and the next refusal's wait starts another that counts down.
    @Test func aFailedTickLetsTheNextWaitCountDown() async {
        sharing.received = ["g6", "g7"].map {
            GrantView(grantID: $0, connectionID: "c1", direction: .received, itemRef: "x\($0)", name: "Card", category: "insurance")
        }
        (sharing.refusals["g6"], sharing.retryAfter["g6"]) = ("rate_limited", 720)
        (sharing.refusals["g7"], sharing.retryAfter["g7"]) = ("rate_limited", 720)
        let gate = AsyncStream<Void>.makeStream()
        let ticks = CountdownTicks(gate.stream)
        let wait = FakeWaitClock()
        let step = CountdownStep()
        step.failures = 1
        let vm = SharedWithYouViewModel(
            connectionID: "c1", sharing: sharing, items: items, connections: social, now: { wait.now() },
            tick: {
                await ticks.next()
                try step.fail()
                wait.advance(seconds: 300)
            }
        )
        await vm.settle()
        vm.fetch("g6")
        await vm.settle()
        #expect(await eventually(within: .seconds(3)) { ticks.requests == 1 && vm.ticking })
        gate.continuation.yield()
        // The failed tick ends its ticker: the handle is cleared, and nothing was taken.
        #expect(await eventually(within: .seconds(3)) { step.failures == 0 && !vm.ticking })
        #expect(vm.state.retrySeconds["g6"] == 720, "the failed tick took nothing")
        // The next refusal starts a new ticker: its first request for a tick.
        vm.fetch("g7")
        await vm.settle()
        #expect(await eventually(within: .seconds(3)) { ticks.requests == 2 })
        gate.continuation.yield()
        #expect(await eventually(within: .seconds(3)) { vm.state.retrySeconds["g7"] == 420 })
        gate.continuation.finish()
    }
}

/// The clock's move on each tick, and the ticks still to fail.
private final class CountdownStep: @unchecked Sendable {
    private let lock = NSLock()
    private var secondsValue: Int64 = 0
    private var failuresValue = 0

    var seconds: Int64 {
        get { lock.withLock { secondsValue } }
        set { lock.withLock { secondsValue = newValue } }
    }

    var failures: Int {
        get { lock.withLock { failuresValue } }
        set { lock.withLock { failuresValue = newValue } }
    }

    /// Throws while ticks are still to fail.
    func fail() throws {
        let failing: Bool = lock.withLock {
            guard failuresValue > 0 else { return false }
            failuresValue -= 1
            return true
        }
        if failing { throw URLError(.timedOut) }
    }
}

/// Releases one tick per value of [stream], and counts the requests for a tick: the ticker asks for tick n + 1 only after
/// it applied tick n.
private final class CountdownTicks: @unchecked Sendable {
    private let lock = NSLock()
    private var iterator: AsyncStream<Void>.Iterator
    private var requestsValue = 0

    init(_ stream: AsyncStream<Void>) { iterator = stream.makeAsyncIterator() }

    /// The requests for a tick so far.
    var requests: Int { lock.withLock { requestsValue } }

    func next() async {
        lock.withLock { requestsValue += 1 }
        _ = await iterator.next()
    }
}
