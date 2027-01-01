import Foundation

/// TEST ONLY. Virtual time for a view model's countdowns and timeouts (kotlinx-coroutines-test's scheduler): every wait of
/// the code under test goes through ``sleep``, and only ``advance(seconds:)`` moves time, waking the sleepers in order and
/// letting what each one starts run. ``now`` follows the same time.
@MainActor
public final class VirtualTime {
    private struct Sleeper {
        let id: Int
        let at: Int64
        /// The task that sleeps, to tell when a woken one sleeps again.
        let task: Int
        let c: CheckedContinuation<Void, any Error>
    }

    private final class Time: @unchecked Sendable {
        private let lock = NSLock()
        private var ms: Int64 = 0

        var value: Int64 {
            get { lock.withLock { ms } }
            set { lock.withLock { ms = newValue } }
        }
    }

    private let time = Time()
    private let t0: Date
    private var sleepers: [Sleeper] = []
    private var nextID = 0

    public init(t0: Date = Date(timeIntervalSince1970: 1_791_000_000)) {
        self.t0 = t0
    }

    /// Milliseconds since the clock began.
    public var nowMs: Int64 { time.value }

    /// How many sleeps are registered now and due within [ms] of the current time (a cancelled one counts until its removal
    /// runs). A test that must advance time only once the code under test is waiting on a short sleep, such as a poll, waits for
    /// this instead of guessing how many yields that takes; the window keeps out the long timers that are registered meanwhile.
    public func sleepers(dueWithinMs ms: Int64) -> Int {
        let limit = time.value + ms
        return sleepers.count { $0.at <= limit }
    }

    /// Returns once a sleep due within [ms] is registered, however many turns that takes: a task that starts late (a hop before
    /// its first sleep) has not slept yet when `advance` would look for it, and `advance` then finds nothing to wake. It never
    /// times out: code under test that never sleeps hangs here, visibly.
    public func untilSleeping(dueWithinMs ms: Int64 = 1_000) async {
        while sleepers(dueWithinMs: ms) == 0 { await Task.yield() }
    }

    /// The date at the virtual time (what a view model's `now` returns).
    public var now: @Sendable () -> Date {
        { [time, t0] in t0.addingTimeInterval(Double(time.value) / 1000) }
    }

    /// The wait a view model sleeps with.
    public var sleep: @Sendable (Duration) async throws -> Void {
        // Isolated to the main actor, as the clock: a woken sleeper resumes there, in order, without a hop through the thread
        // pool that a busy machine could make late.
        { @MainActor [weak self] d in
            guard let self else { return }
            try await self.wait(d)
        }
    }

    /// A second's tick, for the view models that count down with ``sleep``.
    public var tick: @Sendable () async throws -> Void {
        { @MainActor [weak self] in
            guard let self else { return }
            try await self.wait(.seconds(1))
        }
    }

    private func wait(_ d: Duration) async throws {
        let parts = d.components
        let ms = parts.seconds * 1000 + parts.attoseconds / 1_000_000_000_000_000
        guard ms > 0 else {
            await Task.yield()
            return
        }
        nextID += 1
        let id = nextID
        let task = Self.currentTask()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled {
                    c.resume(throwing: CancellationError())
                } else {
                    sleepers.append(Sleeper(id: id, at: time.value + ms, task: task, c: c))
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancel(id) }
        }
    }

    private func cancel(_ id: Int) {
        guard let i = sleepers.firstIndex(where: { $0.id == id }) else { return }
        sleepers.remove(at: i).c.resume(throwing: CancellationError())
    }

    private static func currentTask() -> Int {
        withUnsafeCurrentTask { $0.map { $0.hashValue } ?? 0 }
    }

    /// How many turns a woken task may take without sleeping again before it is taken as finished, or parked on something
    /// other than this clock (a gate): the one place a count stands in for a condition, for a task that gives no sign.
    private static let quietTurns = 2_000

    /// Lets the task [sleeper] woke run until it sleeps on this clock again (a condition: however many turns that takes), or,
    /// when it never does, until it has been quiet for ``quietTurns`` turns.
    private func settle(after sleeper: Sleeper) async {
        var turns = 0
        while turns < Self.quietTurns, !sleepers.contains(where: { $0.task == sleeper.task }) {
            await Task.yield()
            turns += 1
        }
    }

    /// Runs what is ready now (kotlinx `runCurrent`).
    public func runCurrent() async {
        for _ in 0..<200 { await Task.yield() }
    }

    /// Moves time on by [ms], waking each sleeper due by then in order and letting what it starts run.
    public func advance(ms: Int64) async {
        let target = time.value + ms
        await runCurrent()
        while let next = sleepers.filter({ $0.at <= target }).min(by: { ($0.at, $0.id) < ($1.at, $1.id) }) {
            sleepers.removeAll { $0.id == next.id }
            time.value = next.at
            next.c.resume()
            await settle(after: next)
            await runCurrent()
        }
        time.value = target
        await runCurrent()
    }

    public func advance(seconds: Int64) async { await advance(ms: seconds * 1000) }
}
