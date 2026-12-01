import Foundation

/// Decides when the phone's camera has **failed** during a call, from what the capture session says (`AVCaptureSession`'s runtime
/// error and interruption notifications), so that the rule has no hardware in it and the tests drive it with a clock of their own.
///
/// - A runtime error is a failure at once.
/// - An interruption because another client has the camera, or because another app in the foreground has it (iPad multitasking), is
///   a failure only if it has not ended within ``grace`` (chosen; not in the spec): many of them pass by themselves (a phone call's
///   banner, Siri), and the camera comes back with the end of the interruption.
/// - An interruption because the app went to the background is not a failure, whatever the reason says: the app stops the camera
///   then, by design, and starts it again on return.
///
/// A failure is reported once for each time the camera was started (``arm()``); ``disarm()`` forgets what is pending.
final class CameraFailureWatch: @unchecked Sendable {
    /// Why capture was interrupted, as far as the rule tells them apart.
    enum Interruption: Equatable, Sendable {
        case inUseByAnotherClient
        case notAvailableWithMultipleForegroundApps
        /// The app is not in the foreground: expected.
        case notAvailableInBackground
        /// Any other reason (an audio device, system pressure, ...): not a failure of the camera.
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
    private let failed: @Sendable () -> Void
    private var armed = false
    private var pending: Cancel?

    init(schedule: @escaping Schedule, failed: @escaping @Sendable () -> Void) {
        self.schedule = schedule
        self.failed = failed
    }

    /// The camera was started: failures count from now.
    func arm() {
        let old = lock.withLock { () -> Cancel? in
            armed = true
            defer { pending = nil }
            return pending
        }
        old?()
    }

    /// The camera was stopped (by the app, or for good): nothing pending counts.
    func disarm() {
        let old = lock.withLock { () -> Cancel? in
            armed = false
            defer { pending = nil }
            return pending
        }
        old?()
    }

    func runtimeError() { fail() }

    func interrupted(_ reason: Interruption) {
        switch reason {
        case .notAvailableInBackground, .other: return
        case .inUseByAnotherClient, .notAvailableWithMultipleForegroundApps: break
        }
        let old = lock.withLock { () -> Cancel? in
            guard armed else { return nil }
            defer { pending = nil }
            return pending
        }
        old?()
        let cancel = schedule(Self.grace) { [weak self] in self?.fail() }
        let keep = lock.withLock { () -> Bool in
            guard armed else { return false }
            pending = cancel
            return true
        }
        if !keep { cancel() }
    }

    /// The interruption is over: the camera comes back by itself.
    func interruptionEnded() {
        let old = lock.withLock { () -> Cancel? in
            defer { pending = nil }
            return pending
        }
        old?()
    }

    private func fail() {
        let report = lock.withLock { () -> Bool in
            guard armed else { return false }
            armed = false
            pending = nil
            return true
        }
        if report { failed() }
    }
}

extension Duration {
    /// The span in seconds.
    var inSeconds: Double { Double(components.seconds) + Double(components.attoseconds) / 1e18 }
}
