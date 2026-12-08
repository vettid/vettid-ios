import Foundation

/// A wait that ends when the test says so (virtual time): nothing sleeps.
final class ManualWait: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var asked: [Duration] = []

    func sleep(_ d: Duration) async {
        await withCheckedContinuation { c in
            lock.lock()
            asked.append(d)
            waiting.append(c)
            lock.unlock()
        }
    }

    /// Ends every wait begun so far.
    func advance() {
        lock.lock()
        let all = waiting
        waiting = []
        lock.unlock()
        all.forEach { $0.resume() }
    }

    /// Ends the oldest wait only.
    func advanceOldest() {
        lock.lock()
        let first = waiting.isEmpty ? nil : waiting.removeFirst()
        lock.unlock()
        first?.resume()
    }

    var started: Int { lock.withLock { asked.count } }
    var durations: [Duration] { lock.withLock { asked } }
}
