import Foundation
import os

/// Waits until [done], for up to 10 s of real time, and returns whether it came: a missed condition fails the test that
/// checks it rather than hanging the run.
@MainActor
@discardableResult
func waitUntil(_ done: () -> Bool) async -> Bool {
    let end = ContinuousClock.now + .seconds(10)
    while !done(), ContinuousClock.now < end { await Task.yield() }
    return done()
}

/// Thrown by a test clock's wait for sleeps to be asked when they did not come in 10 s of real time: [what] names the asks
/// awaited and the count that came.
struct ClockAsksMissed: Error, CustomStringConvertible {
    let what: String
    var description: String { "the clock's asks did not come: \(what)" }
}

/// Sleepers parked on continuations, each resumed once: by the test (``resume(where:)``) or by its cancellation, which
/// throws `CancellationError`. A sleeper is never resumed by polling, so one left parked at a test's end costs nothing; it is
/// cancelled when the set goes.
final class Parked<Tag: Sendable>: @unchecked Sendable {
    private struct State {
        var next = 0
        /// Begun, by id: the tag, and the continuation once it is stored.
        var sleepers: [Int: (tag: Tag, continuation: CheckedContinuation<Void, Error>?)] = [:]
        /// Resumed or cancelled before the continuation was stored.
        var resumedEarly: Set<Int> = []
        var cancelledEarly: Set<Int> = []
        /// Opened for good: every sleeper, begun or to come, is resumed.
        var open = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    /// Parks until resumed, with [tag]; returns at once once the set is opened for good. [begun] runs under the set's lock
    /// as the sleeper is registered, so that whatever it records is never seen before a ``resume(where:)`` would find it.
    func park(_ tag: Tag, begun: @Sendable () -> Void = {}) async throws {
        let id = state.withLock { s -> Int? in
            begun()
            guard !s.open else { return nil }
            s.next += 1
            s.sleepers[s.next] = (tag, nil)
            return s.next
        }
        guard let id else { return }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                let early = state.withLock { s -> Result<Void, Error>? in
                    if s.cancelledEarly.remove(id) != nil { return .failure(CancellationError()) }
                    if s.resumedEarly.remove(id) != nil { return .success(()) }
                    s.sleepers[id]?.continuation = c
                    return nil
                }
                if let early { c.resume(with: early) }
            }
        } onCancel: {
            let c = state.withLock { s -> CheckedContinuation<Void, Error>? in
                guard let sleeper = s.sleepers.removeValue(forKey: id) else { return nil }
                if sleeper.continuation == nil { s.cancelledEarly.insert(id) }
                return sleeper.continuation
            }
            c?.resume(throwing: CancellationError())
        }
    }

    /// Resumes every sleeper begun so far whose tag matches.
    func resume(where matches: @Sendable (Tag) -> Bool) {
        let ready = state.withLock { s -> [CheckedContinuation<Void, Error>] in
            var ready: [CheckedContinuation<Void, Error>] = []
            for (id, sleeper) in s.sleepers where matches(sleeper.tag) {
                s.sleepers[id] = nil
                if let c = sleeper.continuation { ready.append(c) } else { s.resumedEarly.insert(id) }
            }
            return ready
        }
        for c in ready { c.resume() }
    }

    /// Resumes every sleeper, and every one to come.
    func openForGood() {
        state.withLock { $0.open = true }
        resume { _ in true }
    }

    deinit {
        let left = state.withLock { s in s.sleepers.values.compactMap(\.continuation) }
        for c in left { c.resume(throwing: CancellationError()) }
    }
}

/// A gate that sleepers wait at until it is opened, without polling.
final class TestGate: @unchecked Sendable {
    private let parked = Parked<Void>()

    /// Returns once ``open()`` was called, or throws when cancelled.
    func wait() async throws { try await parked.park(()) }

    func open() { parked.openForGood() }
}
