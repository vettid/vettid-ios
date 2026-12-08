import Foundation
import VettIDData

/// The steps of a direct transfer on the new phone (VAULT-MESSAGING §6.7.1). Mirrors vettid-android `TransferInStep`.
public enum TransferInStep: Equatable, Sendable {
    case intro
    case scan
    case paste
    /// `hs.init` sent; waiting for the vault's `hs.resp`.
    case connecting
    /// The SAS is shown; waiting for the old phone's approval (`device.paired`) until 10 minutes after `hs.init`, then
    /// fetching the credential (`credential.get`, `credential.ack`, `credential.utk.get`).
    case compare
    case done
    /// `device.pair.rejected` (0.10.5): "Rejected on your phone".
    case rejected
    /// 10 minutes without approval.
    case timedOut
    /// No `hs.resp` within 60 seconds (§6.7.1 step 2, 0.10.6): the code may have been used already, or this phone could not
    /// be verified (a dropped `hs.init` is never answered). A new code is offered.
    case notAnswered
    /// The transfer's session ended during the settlement window (§11.14.10 rule 5): this phone could not tell whether
    /// the old phone approved. A new code, or a recovery.
    case stopped
}

/// The state of the transfer on the new phone. The pasted code is the member's own text and is not printed. Mirrors
/// vettid-android `TransferInUiState` (`errorShown` is not needed: an unknown vault code is already
/// ``FailureKind/vaultCode(_:)``).
public struct TransferInState: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var step: TransferInStep = .intro {
        didSet { if step != .compare { relayBusy = false; cancelNotice = nil } }
    }
    /// In ``TransferInStep/compare``: the relay holds this phone's pairing message for a quota, so the vault has not got it
    /// yet (VAULT-MESSAGING 0.88.8 §8.6). False in every other step.
    public var relayBusy = false
    /// (Release R) This phone made a phone key for the transfer: "Finish the move" follows the approval.
    public var phoneSecret = false
    public var input = ""
    /// Why the scanned or pasted text is not used: ``FailureKind/inviteInvalid`` or ``FailureKind/inviteExpired``.
    public var inputProblem: FailureKind?
    public var sas: String?
    /// 11 minutes after the `hs.init` was started (VAULT-MESSAGING §11.14.10 rule 5).
    public var deadline: Date?
    public var secondsLeft: Int64 = 0
    /// The deadline passed while the screen waited: the old phone can no longer approve, and the vault is being checked for
    /// an approval that came in time (§11.14.10 rule 5's window). The code is no longer shown.
    public var checking = false {
        didSet { if checking { relayBusy = false } }
    }
    /// From the end of the vault's 10 minutes (counted from the stored start of the `hs.init`) the transfer can no longer
    /// be abandoned (§11.14.10 rule 5): no Cancel, and leaving the screen hands the wait to the background.
    public var closing = false {
        // From minute 10 Cancel is gone: "try again" would send the member to a button that is not there.
        didSet { if closing, cancelNotice == .notReached { cancelNotice = .refused } }
    }
    public var busy = false
    /// "Cancel the move?" is asked, before minute 10 (ANDROID-PLAN 0.1.141): Cancel on the comparison, Back, or a different
    /// code while a transfer waits (``pendingCode``).
    public var confirmCancel = false
    /// A different code, scanned or pasted while a transfer to this phone waits, held behind the confirmation: used only once
    /// the waiting transfer is abandoned (ANDROID-PLAN 0.1.142). Never printed.
    public var pendingCode: String?
    /// The confirmed cancel's abandon is on its way: the screen stays, and Back and Cancel do nothing meanwhile.
    public var abandoning = false
    /// Why a confirmed cancel left the transfer waiting, shown on the comparison; cleared when the transfer ends (any step
    /// but the comparison), when the screen is left, and when the next cancel starts.
    public var cancelNotice: CancelNotice?
    public var error: FailureKind?
    public var errorCode: String?

    public init(step: TransferInStep = .intro) {
        self.step = step
    }

    public var description: String {
        "TransferInState(step: \(step), busy: \(busy), error: \(error.map { "\($0)" } ?? "nil"))"
    }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [:]) }
}

/// What the transfer screens on the new phone can ask for: ``TransferInViewModel``, or ``NoTransferInActions`` in previews
/// and the screen catalog. Mirrors vettid-android `TransferInActions`.
@MainActor
public protocol TransferInActions: AnyObject, Sendable {
    func scan()
    func paste()
    @discardableResult func back() -> Bool
    func scanned(_ text: String)
    func setInput(_ v: String)
    func submitInput()
    func cancel()
    /// "Cancel the move": abandons the waiting transfer (and then starts the different code held behind the question).
    func confirmCancel()
    /// "Keep waiting": nothing is abandoned, and a different code held behind the question is not used.
    func dismissCancel()
    func again()
    func finish()
}

/// Actions that do nothing: the screens rendered with sample states (previews, the screen catalog).
@MainActor
public final class NoTransferInActions: TransferInActions {
    public init() {}

    public func scan() {}
    public func paste() {}
    public func back() -> Bool { false }
    public func scanned(_ text: String) {}
    public func setInput(_ v: String) {}
    public func submitInput() {}
    public func cancel() {}
    public func confirmCancel() {}
    public func dismissCancel() {}
    public func again() {}
    public func finish() {}
}

/// A confirmed cancel that did not take effect (chosen; not in the spec: the owner approves the texts).
public enum CancelNotice: Equatable, Sendable {
    /// The vault refuses the abandon from minute 10 (VAULT-MESSAGING §11.14.10 rule 5).
    case refused
    /// The abandon did not reach the vault (no session, a drop that could not be saved), or the read-back after it failed.
    case notReached
}
