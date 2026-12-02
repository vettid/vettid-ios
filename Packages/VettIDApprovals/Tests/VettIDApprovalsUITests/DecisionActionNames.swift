#if os(iOS)
import Foundation
@testable import VettIDApprovalsUI

/// Every `DecisionActions` field is either guarded while a swapped-in screen settles or left open on purpose: a new field
/// belongs to neither until it is named here, and the test that reads the fields fails until it is.
enum DecisionActionNames {
    /// The decisions (and the controls that shape one): refused while settling (``ApprovalDetailRoute/guarded(_:by:)``).
    static let guarded: Set<String> = [
        "onApprove", "onDeny", "onAskBlock", "onBlock", "onAskMute", "onMute", "onToggleShareItem", "onToggleGrant", "onAnswerGrant",
        "onGrantUses", "onGrantExpiresIn", "onAskEndAccess", "onEndAccess", "onRetryDocument", "onRetryItems", "onRetryCwd",
        "onChooseSeconds",
    ]

    /// Not decisions: Back and the screen's own closing, a result's Finish, the typing of the password, the dismissals of a
    /// failure and of the end-access question, and the screen's upkeep.
    static let exempt: Set<String> = [
        "onBack", "onDone", "onFinish", "onPassword", "onDismissEndAccess", "onDismissEndFailure", "onForgetSecrets",
        "onDocumentShownWhole",
    ]

    /// The stored properties of `DecisionActions`, by name.
    static var fields: Set<String> { Set(Mirror(reflecting: DecisionActions()).children.compactMap(\.label)) }
}
#endif
