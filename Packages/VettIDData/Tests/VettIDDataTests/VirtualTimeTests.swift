import Foundation
import Testing
import VettIDDataTesting

/// The virtual time's own contract: `advance` returns when every task it woke has parked on the clock again or finished, not
/// after a count of turns.
@MainActor
@Suite struct VirtualTimeTests {
    final class Steps: @unchecked Sendable { var done = 0 }

    /// A task woken by the clock takes 300 turns before it sleeps again: a count of 200 turns returns before its step is done.
    @Test func advanceWaitsForAWokenTaskToSleepAgain() async {
        let clock = VirtualTime()
        let sleep = clock.sleep
        let steps = Steps()
        let task = Task { @MainActor in
            while !Task.isCancelled {
                try? await sleep(.seconds(1))
                for _ in 0..<300 { await Task.yield() }
                steps.done += 1
            }
        }
        await clock.runCurrent()
        await clock.advance(seconds: 1)
        #expect(steps.done == 1, "the step the wake started was finished when advance returned")
        await clock.advance(seconds: 3)
        #expect(steps.done == 4)
        task.cancel()
    }

    /// A task that ends after its wake does not hold `advance` up.
    @Test func advanceDoesNotWaitForAFinishedTask() async {
        let clock = VirtualTime()
        let sleep = clock.sleep
        let steps = Steps()
        _ = Task { @MainActor in
            try? await sleep(.seconds(1))
            steps.done += 1
        }
        await clock.runCurrent()
        await clock.advance(seconds: 2)
        #expect(steps.done == 1)
    }
}
