import Foundation

/// Decides when the phone's camera has **failed** during a call, from what the capture session says (`AVCaptureSession`'s runtime
/// error and interruption notifications), so that the rule has no hardware in it and the tests drive it with a clock of their own.
///
/// - A runtime error is a failure at once, except that the media services being reset (``Interruption/mediaServicesWereReset``: the
///   stack's capturer recovers from it by itself) is treated as an interruption (chosen; not in the spec).
/// - An interruption because another client has the camera, because another app in the foreground has it (iPad multitasking), or
///   because the system under pressure has taken it, is
///   a failure only if it has not ended within ``grace`` (chosen; not in the spec): many of them pass by themselves (a phone call's
///   banner, Siri), and the camera comes back with the end of the interruption.
/// - An interruption because the app went to the background is not a failure, whatever the reason says: the app stops the camera
///   then, by design, and starts it again on return.
///
/// A failure is reported once for each time the camera was started (``arm(token:sessionInterrupted:)``), with the token of that start,
/// so that a report that is handled late can be told from one of the start that is running now; ``disarm()`` forgets what is pending.
final class CameraFailureWatch: @unchecked Sendable {
    /// Why capture was interrupted, as far as the rule tells them apart.
    enum Interruption: Equatable, Sendable {
        case inUseByAnotherClient
        case notAvailableWithMultipleForegroundApps
        /// The system is under pressure and has taken the camera: it does not end on its own (chosen; not in the spec).
        case systemPressure
        /// The media services were reset (a runtime error that the capturer recovers from by itself).
        case mediaServicesWereReset
        /// The app is not in the foreground: expected.
        case notAvailableInBackground
        /// Any other reason (an audio device, ...): not a failure of the camera.
        case other
    }

    /// Cancels what ``Schedule`` scheduled.
    typealias Cancel = @Sendable () -> Void
    /// Runs the closure after the given time; the returned closure cancels it.
    typealias Schedule = @Sendable (Duration, @escaping @Sendable () -> Void) -> Cancel

    /// How long an interruption may last before it is a failure. 3 s (chosen; not in the spec).
    static let grace: Duration = .seconds(3)

    private let lock = NSLock()
    private let schedule: Schedule
    private let failed: @Sendable (_ token: Int) -> Void
    private var armed = false
    private var token = 0
    private var pending: Cancel?
    /// A runtime error that came before the camera's start was armed: it is reported at the arm, after the start is told.
    private var early = false

    init(schedule: @escaping Schedule, failed: @escaping @Sendable (_ token: Int) -> Void) {
        self.schedule = schedule
        self.failed = failed
    }

    /// The camera was started (or switched, on the running session): failures count from now, as those of [token]. A session that is
    /// interrupted already starts its grace at once; one that is interrupted still after a switch keeps the grace it had running.
    /// [started]: run once the watch is on [token] and before an immediate report (an error that came before the arm): the start is
    /// told to its listener first, so that a report for it finds it known.
    func arm(token: Int, sessionInterrupted: Bool = false, started: () -> Void = {}) {
        let (old, report) = lock.withLock { () -> (Cancel?, Bool) in
            armed = true
            self.token = token
            // The start is told inside the lock (it only queues the completion), so a runtime error racing the arm is queued after it
            // and is never dropped as stale.
            started()
            if early {
                early = false
                armed = false
                return (takePending(), true)
            }
            guard sessionInterrupted else { return (takePending(), false) }
            if pending == nil { pending = schedule(Self.grace) { [weak self] in self?.fail() } }
            return (nil, false)
        }
        old?()
        if report { failed(token) }
    }

    /// The camera was stopped (by the app, or for good): nothing pending counts.
    func disarm() {
        let old = lock.withLock { () -> Cancel? in
            armed = false
            early = false
            return takePending()
        }
        old?()
    }

    func runtimeError() {
        // Before the start is armed it is remembered, not lost; after a stop it is forgotten with the stop (``disarm()``).
        let wasArmed = lock.withLock { () -> Bool in
            if !armed { early = true }
            return armed
        }
        if wasArmed { fail() }
    }

    func interrupted(_ reason: Interruption) {
        switch reason {
        case .notAvailableInBackground, .other: return
        case .inUseByAnotherClient, .notAvailableWithMultipleForegroundApps, .mediaServicesWereReset, .systemPressure: break
        }
        let old = lock.withLock { () -> Cancel? in
            guard armed else { return nil }
            let old = takePending()
            pending = schedule(Self.grace) { [weak self] in self?.fail() }
            return old
        }
        old?()
    }

    /// The interruption is over: the camera comes back by itself.
    func interruptionEnded() {
        let old = lock.withLock { takePending() }
        old?()
    }

    /// Under the lock.
    private func takePending() -> Cancel? {
        defer { pending = nil }
        return pending
    }

    private func fail() {
        let reported = lock.withLock { () -> Int? in
            guard armed else { return nil }
            armed = false
            pending = nil
            return token
        }
        if let reported { failed(reported) }
    }
}

extension Duration {
    /// The span in seconds.
    var inSeconds: Double { Double(components.seconds) + Double(components.attoseconds) / 1e18 }
}
