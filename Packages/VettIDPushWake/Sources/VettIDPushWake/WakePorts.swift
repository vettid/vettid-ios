import Foundation
import VettIDPushSnapshot

/// The system's notification center, as the wake uses it (`UNUserNotificationCenter` in the extension; a fake in tests).
public protocol WakeNotificationCenter: Sendable {
    /// The identifiers of the delivered notifications that carry names or message text (``PushPayload/namesKey``).
    func deliveredWithNames() async -> [String]
    func removeDelivered(_ identifiers: [String])
    /// Submits [notification] to be added next to the wake's own, by its identifier (one of the same identifier is replaced), and
    /// returns at once, without waiting for the system. [completion] is called once, from any thread, possibly before this returns,
    /// with whether the center took it. The caller submits inside a coordinated section (IOS-PLAN §6.9: what may carry names is
    /// handed over inside the file coordination) and waits for the completion outside it.
    func submit(_ notification: WakeNotification, completion: @escaping @Sendable (Bool) -> Void)
}

/// The clocks the cover is judged by (IOS-PLAN §6.6, §6.9): the wall clock for an expiry, and the system's continuous clock with
/// the boot it belongs to for the cover's time.
public protocol WakeClock: Sendable {
    func now() -> Date
    /// The boot session; empty when it cannot be read.
    func boot() -> String
    func continuous() -> Double
}

public struct SystemWakeClock: WakeClock {
    public init() {}
    public func now() -> Date { Date() }
    public func boot() -> String { PushClock.boot() }
    public func continuous() -> Double { PushClock.now() }
}

/// The one hand-over of the wake's content to the system. The first caller wins: a timeout's fallback and the finished work
/// race for it, and only one of them hands over.
public protocol WakeHandOver: Sendable {
    /// Hands [notification] over; nil hands over the wake's own content (the payload's fallback, "New activity in VettID").
    /// Returns whether this call was the one that handed over.
    func handOver(_ notification: WakeNotification?) -> Bool
    /// Whether something was handed over already (the deadline's fallback included).
    var isDone: Bool { get }
}
