import Foundation

/// TEST ONLY: a monotonic clock the test moves, for a wait's countdown (``WaitDeadline``): ``now()`` is its instant, and
/// ``advance(seconds:)`` moves it and counts the move.
public final class FakeWaitClock: @unchecked Sendable {
    private let lock = NSLock()
    private var instant = ContinuousClock.now
    private var moves = 0

    public init() {}

    public func now() -> ContinuousClock.Instant { lock.withLock { instant } }

    /// How many times ``advance(seconds:)`` was called.
    public var advances: Int { lock.withLock { moves } }

    public func advance(seconds: Int64) {
        lock.withLock {
            instant = instant.advanced(by: .seconds(seconds))
            moves += 1
        }
    }
}
