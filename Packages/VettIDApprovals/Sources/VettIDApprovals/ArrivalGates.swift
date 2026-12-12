import Foundation

/// Where the banner may show (ANDROID-PLAN §4 "The approvals indicator" 7 and 8), pure: the screen is another than Approvals or a
/// request, nothing covers or replaces it (a full-screen flow, a call, a sheet, the app lock, the daily check) and the vault is
/// not held or due.
public struct ArrivalGates: Equatable, Sendable {
    public var active = true
    public var inFront = true
    public var held = false
    public var locked = false
    public var onApprovals = false
    public var requestOrFlow = false
    public var call = false
    public var sheet = false

    public init() {}

    public var mayShow: Bool { active && inFront && !held && !locked && !onApprovals && !requestOrFlow && !call && !sheet }

    /// Whether the scene not being active is the only gate that says no.
    public var onlyInactive: Bool {
        var g = self
        g.active = true
        return !active && g.mayShow
    }
}
