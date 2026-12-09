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
}

/// Releases one tick per value of [stream].
private final class CountdownTicks: @unchecked Sendable {
    private var iterator: AsyncStream<Void>.Iterator

    init(_ stream: AsyncStream<Void>) { iterator = stream.makeAsyncIterator() }

    func next() async { _ = await iterator.next() }
}
