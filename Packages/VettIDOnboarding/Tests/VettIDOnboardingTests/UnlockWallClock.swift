import Foundation
@testable import VettIDOnboarding

/// A virtual wall clock for the unlock screen's re-judging, anchored long before the real clock (2000-01-01): a path that
/// read the real clock finds every deadline passed and fails at once, instead of waiting for a time that never comes.
/// Time moves only by ``advance(_:_:)`` (the waits end as it passes them) and ``sleepThrough(_:)`` (the clock moves, the
/// waits do not: deep sleep). Mirrors vettid-android's test clock.
@MainActor
final class UnlockWallClock: @unchecked Sendable {
    static let start = Date(timeIntervalSince1970: 946_684_800)

    private(set) var t = UnlockWallClock.start
    /// The lengths the waits were asked for, in order.
    private(set) var delays: [Duration] = []
    private var waiters: [Int: (wake: Date, c: CheckedContinuation<Void, any Error>)] = [:]
    private var next = 0

    nonisolated var now: @Sendable () -> Date { { [self] in MainActor.assumeIsolated { t } } }

    nonisolated var sleep: @Sendable (Duration) async throws -> Void {
        { @MainActor [self] d in try await wait(d) }
    }

    /// Waits currently pending.
    var waiting: Int { waiters.count }

    private func wait(_ d: Duration) async throws {
        delays.append(d)
        let id = next
        next += 1
        let seconds = Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
        let wake = t.addingTimeInterval(seconds)
        try await withTaskCancellationHandler(
            operation: { @MainActor in
                try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, any Error>) in
                    if Task.isCancelled {
                        c.resume(throwing: CancellationError())
                    } else {
                        self.waiters[id] = (wake, c)
                    }
                }
            },
            onCancel: {
                Task { @MainActor in self.cancelWait(id) }
            }
        )
    }

    private func cancelWait(_ id: Int) {
        waiters.removeValue(forKey: id)?.c.resume(throwing: CancellationError())
    }

    /// [seconds] pass: each wait that ends within them is resumed in its turn, with what it starts settled.
    func advance(_ seconds: Double, _ vm: UnlockViewModel) async {
        let target = t.addingTimeInterval(seconds)
        while true {
            await vm.settle()
            guard let (id, w) = waiters.filter({ $0.value.wake <= target }).min(by: { $0.value.wake < $1.value.wake }) else { break }
            t = max(t, w.wake)
            waiters.removeValue(forKey: id)
            w.c.resume()
        }
        t = max(t, target)
        await vm.settle()
    }

    /// The wall clock moves on with no wait ending (deep sleep).
    func sleepThrough(_ seconds: Double) { t = t.addingTimeInterval(seconds) }
}
