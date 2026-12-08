import Foundation
import VettIDData

/// What the app's shell shows of the daily owner check (§3.6.5) at one moment: re-read as time passes, so that the deadline
/// gates on its own. Mirrors vettid-android `OwnerCheckGateState`.
public struct OwnerCheckGate: Equatable, Sendable {
    /// Past the deadline: the check comes before any other use of the app (never over an action in progress).
    public var gated: Bool
    /// Within the hour before the deadline: the early warning, with "check now".
    public var warning: Bool
    /// The hold is off (§3.6.7): the persistent indicator, with its end date if any.
    public var holdOff: Bool
    public var deadline: Date?
    public var holdOffUntil: Date?
    /// Unread `owner_check.*` feed items (the feed comes with I2.3).
    public var notices: [OwnerCheckNotice]
    /// (Release R, §11.14.5) The vault could not record that the member was here: the presence notice.
    public var presenceUnrecorded: Bool
    /// (STAGING-TIME-SCALE §5.2) The vault's time scale now, for the presence notice's quiet period and the note.
    public var timeScale: UInt64 = 1

    public init(
        gated: Bool,
        warning: Bool,
        holdOff: Bool,
        deadline: Date? = nil,
        holdOffUntil: Date? = nil,
        notices: [OwnerCheckNotice] = [],
        presenceUnrecorded: Bool = false
    ) {
        self.gated = gated
        self.warning = warning
        self.holdOff = holdOff
        self.deadline = deadline
        self.holdOffUntil = holdOffUntil
        self.notices = notices
        self.presenceUnrecorded = presenceUnrecorded
    }

    public static func of(
        _ v: OwnerCheckView?,
        now: Date,
        notices: [OwnerCheckNotice] = [],
        presenceUnrecorded: Bool = false,
        timeScale: UInt64 = 1
    ) -> OwnerCheckGate {
        var g = OwnerCheckGate(
            gated: v?.gated(now) == true, warning: v?.warning(now) == true, holdOff: v?.holdOff(now) == true,
            deadline: v?.deadline, holdOffUntil: v?.holdOffUntil, notices: notices, presenceUnrecorded: presenceUnrecorded
        )
        g.timeScale = timeScale
        return g
    }

    /// The presence notice's quiet period (§11.14.5) at the vault's time scale on a scaled vault ("3 hours" on staging);
    /// nil in real time, where the notice says the approved "three days" (the owner's decision of 2026-10-19).
    public var scaledQuietText: String? { TimeScales.scaledText(TimeScales.recoveryQuiet, by: timeScale) }

    /// How long before the deadline the early warning starts (§3.6.5, S2) on a scaled vault ("150 seconds" on staging);
    /// nil in real time, where the warning says the approved "within the hour".
    public var scaledWarningText: String? { TimeScales.scaledText(TimeScales.ownerCheckWarning, by: timeScale) }

    /// "Staging: 1 day = 1 hour" on a staging vault; nil otherwise.
    public var stagingNote: String? { TimeScales.stagingNote(timeScale) }

    /// The early warning shows: within the hour before the deadline, not past it.
    public var warningShown: Bool { warning && !gated }

    /// Whether the shell's owner-check banners show anything (vettid-android `bannerShown`).
    public var bannerShown: Bool { !notices.isEmpty || warningShown || holdOff || presenceUnrecorded }
}
