import Foundation
import VettIDVault

// The vault's instants (RFC 3339) as the owner check reads and writes them.
extension OwnerCheckManager {
    /// An RFC 3339 instant of the vault (with or without fractional seconds); nil when absent or unreadable.
    public nonisolated static func instant(_ s: String?) -> Date? {
        guard let s else { return nil }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: s)
    }

    nonisolated static func format(_ d: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.string(from: d)
    }

    /// A hold-off's end as sent: at most 30 days ahead at the vault (§3.6.7), less a small margin for the clocks of the
    /// phone and the enclave, in whole seconds.
    func clampHoldOff(_ until: Date) -> Date {
        let max = now().addingTimeInterval(OwnerCheckView.maxHoldOff - Self.holdOffMargin)
        let t = until > max ? max : until
        return Date(timeIntervalSince1970: t.timeIntervalSince1970.rounded(.down))
    }

    static func counts(_ h: HeldCounts?) -> WaitingCounts? {
        h.map { WaitingCounts(messages: $0.messages ?? 0, requests: $0.requests ?? 0, calls: $0.calls ?? 0, other: $0.other ?? 0) }
    }
}
