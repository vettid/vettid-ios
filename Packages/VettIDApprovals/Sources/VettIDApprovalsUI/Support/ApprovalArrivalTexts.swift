import Foundation
import VettIDApprovals
import VettIDData

/// What the in-app banner for a new time-critical request says (IOS-PLAN §4.12; ANDROID-PLAN §4 "The approvals indicator" 11,
/// `approval_arrived_*`). Free of SwiftUI, so the tests read them on any platform.
public enum ApprovalArrivalTexts {
    /// The line for [arrival]. [name]: the requesting connection's name, when it has one; a device's own name is read from the
    /// request. A name is isolated, and a missing one is said as the Approvals screen says it.
    public static func text(_ arrival: ApprovalArrival, name: String?) -> String {
        let who = AccountNames.isolateOrNull(name)
        switch arrival.kind {
        case .signin: return ApprovalsStrings.authSigninTitle(who ?? ApprovalsStrings.aConnectionInline)
        case .confirm: return ApprovalsStrings.arrivedConfirm(who ?? ApprovalsStrings.aConnection)
        case .approval:
            if case .device = arrival.entry { return ApprovalsStrings.authApprovalTitle(ApprovalTexts.deviceSentenceStart(arrival.entry)) }
            return ApprovalsStrings.authApprovalTitle(who ?? ApprovalsStrings.aConnection)
        case .session: return ApprovalsStrings.sessionTitle(ApprovalTexts.deviceSentenceStart(arrival.entry))
        }
    }

    /// The button: **View**.
    public static var view: String { ApprovalsStrings.arrivedView }
}
