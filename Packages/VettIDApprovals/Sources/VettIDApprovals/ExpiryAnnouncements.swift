import Foundation
import VettIDData

/// One thing VoiceOver is told about the soonest time-critical request: [name] expires in [seconds] (``mark`` is what the
/// caller remembers so it is not said again).
public struct ExpiryAnnouncement: Equatable, Sendable {
    public var key: String
    public var threshold: Int
    public var name: String
    public var seconds: Int64

    public var mark: ExpiryAnnouncements.Mark { .init(key: key, threshold: threshold) }
}

/// The VoiceOver expiry announcements of the approvals indicator (IOS-PLAN §4.12 "VoiceOver", §14
/// `approval_expires_announce`; ANDROID-PLAN §4 "The approvals indicator" 5, 7, 11), pure: for the **soonest** time-critical
/// entry that has a deadline only, at most once per entry at 2 minutes and once at 1 minute left. An entry that arrives
/// already under a threshold is announced once, at arrival, at the lowest threshold it is under, never at both.
public enum ExpiryAnnouncements {
    /// The 2-minute and the 1-minute thresholds, in seconds, highest first.
    public static let thresholds: [Int] = [120, 60]
    /// The 1-minute threshold, as a time interval (the last change point before an entry's deadline).
    public static let lastMinute: TimeInterval = 60

    /// An entry's key and a threshold already announced for it.
    public struct Mark: Hashable, Sendable {
        public var key: String
        public var threshold: Int

        public init(key: String, threshold: Int) {
            self.key = key
            self.threshold = threshold
        }
    }

    /// What to announce at [now], or nil: the soonest open, time-critical entry with a deadline, if it is within 2 minutes
    /// of it, its threshold (the lowest it is within) is not in [announced], and it has a name ([connectionName] as for
    /// ``OpenApprovalRules/of(_:now:connectionName:)``). A threshold already passed does not hide the lower one later.
    public static func next(
        _ list: [PendingApproval], now: Date, announced: Set<Mark>, connectionName: (String) -> String? = { _ in nil }
    ) -> ExpiryAnnouncement? {
        let critical = list.filter { OpenApprovalRules.counts($0, now: now) && OpenApprovalRules.timeCritical($0, now: now) }
        guard let soonest = critical.filter({ $0.exp != nil }).min(by: { ($0.exp ?? .distantFuture) < ($1.exp ?? .distantFuture) }),
              let exp = soonest.exp else { return nil }
        let left = exp.timeIntervalSince(now)
        guard left > 0, let threshold = thresholds.last(where: { left <= TimeInterval($0) }) else { return nil }
        guard !announced.contains(Mark(key: soonest.key, threshold: threshold)),
              let name = OpenApprovalRules.label(soonest, connectionName) else { return nil }
        return ExpiryAnnouncement(key: soonest.key, threshold: threshold, name: name, seconds: Int64(left.rounded(.up)))
    }

    /// Whether the announcement may be spoken now: only while the approvals indicator is on the screen in front (so not
    /// while the vault is held, the check is due, the app is locked or there is nothing open), and nothing covers the app,
    /// the in-app call window is not over it, and the app is in front.
    public static func mayAnnounce(indicatorShown: Bool, locked: Bool, covered: Bool, callScreenShown: Bool, inBackground: Bool) -> Bool {
        indicatorShown && !locked && !covered && !callScreenShown && !inBackground
    }
}
