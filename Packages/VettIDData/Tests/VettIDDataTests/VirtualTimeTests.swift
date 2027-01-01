import Foundation
import Testing
import VettIDDataTesting

/// The virtual time's own contract: `advance` returns when every task it woke has slept on the clock again (a condition, however
/// many turns that takes); a task that ends, or waits on something else, gives no sign, and is given a fixed number of quiet
/// turns instead.
@MainActor
@Suite struct VirtualTimeTests {
    final class Steps: @unchecked Sendable { var done = 0 }

    /// A task woken by the clock takes 500 turns before it sleeps again: a count of 200 turns returns before its step is done.
    @Test func advanceWaitsForAWokenTaskToSleepAgain() async {
        let clock = VirtualTime()
        let sleep = clock.sleep
        let steps = Steps()
        let task = Task { @MainActor in
            while !Task.isCancelled {
                try? await sleep(.seconds(1))
                for _ in 0..<500 { await Task.yield() }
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

    /// Guards that the fake does not hang on a task that ends after its wake (it never sleeps again, so waiting for that sleep
    /// alone would wait for ever). It passes without the repair too.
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

    /// A ticker that starts late (500 turns before its first sleep) is not there when `advance` looks for a sleeper: it finds
    /// none and moves straight to the target, so the ticker's first tick reads a stale time. Waiting until it sleeps first
    /// makes every tick land on its second.
    @Test func aTickerThatStartsLateIsWokenOnceItSleeps() async {
        let clock = VirtualTime()
        let sleep = clock.sleep
        let now = clock.now
        let t0 = now()
        let seen = Steps()
        let task = Task { @MainActor in
            for _ in 0..<500 { await Task.yield() }
            while !Task.isCancelled {
                try? await sleep(.seconds(1))
                seen.done = Int(now().timeIntervalSince(t0))
            }
        }
        await clock.untilSleeping()
        await clock.advance(seconds: 5)
        #expect(seen.done == 5, "the last tick read the time it was woken at")
        task.cancel()
    }
}
