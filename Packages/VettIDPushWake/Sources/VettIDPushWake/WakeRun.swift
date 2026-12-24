import Foundation

/// One wake's run: the work, and the deadline that hands the wake's own content over whatever the work does. The deadline is a
/// dispatch timer, not a task: it needs no thread of Swift's cooperative pool, which blocking work (a coordination, the keychain, a
/// read that never answers) can occupy. The hand-over of the deadline and of an expiry takes no coordination, keychain or network:
/// it is the first-caller-wins ``WakeHandOver`` and nothing else.
public final class WakeRun: @unchecked Sendable {
    private let out: any WakeHandOver
    private let budget: TimeInterval
    private let lock = NSLock()
    private var timer: DispatchSourceTimer?
    private var work: Task<Void, Never>?
    private var expired = false

    /// [budget]: seconds the work gets before the wake's own content is handed over.
    public init(out: any WakeHandOver, budget: TimeInterval) {
        self.out = out
        self.budget = budget
    }

    /// Arms the deadline first, then starts [work]; the work ends the deadline when it returns.
    public func start(_ work: @escaping @Sendable () async -> Void) {
        let source = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInitiated))
        source.schedule(deadline: .now() + budget)
        // Strong: the deadline must fire even if nothing else holds the run (it ends with the work or the process).
        source.setEventHandler { self.expire() }
        lock.withLock { timer = source }
        source.resume()
        let task = Task.detached {
            await work()
            self.finish()
        }
        // An expiry that came before the task was kept still stops it.
        let late = lock.withLock { () -> Bool in
            self.work = task
            return expired
        }
        if late { task.cancel() }
    }

    /// The deadline passed, or the system is about to end the extension: the wake's own content now (a hand-over already made stands),
    /// and the work is told to stop (it is cancelled: ``WakeProcessor`` then reads nothing more for showing, adds nothing and records
    /// nothing).
    public func expire() {
        _ = out.handOver(nil)
        let task = lock.withLock { () -> Task<Void, Never>? in
            expired = true
            return work
        }
        task?.cancel()
    }

    private func finish() {
        let source = lock.withLock { () -> DispatchSourceTimer? in
            defer { timer = nil }
            return timer
        }
        source?.cancel()
    }
}
