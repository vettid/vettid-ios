import Foundation
import Observation

/// Pairing an agent or a desktop (ANDROID-PLAN 0.1.53 AA2), as the screens use it. Every failure is a ``FailureKind`` in the
/// state. Mirrors vettid-android `PairingRepository`.
@MainActor
public protocol PairingRepository: AnyObject, Observable, Sendable {
    var state: PairingState { get }

    /// Step 1: `device.pair.create{role, form: "code"}` (VAULT-MESSAGING §6.7.2; a vault that answers with a link, or with
    /// `claim_unavailable`, gets the link screen at once); also "New code". A pairing already shown or compared for the same role is kept; one
    /// held for the other role is rejected and replaced in this call, and a create of the other role still in flight is
    /// superseded (its answer is dropped and rejected). [owner] is the screen that asks: it owns the pairing from here on, also one
    /// it finds already shown and keeps (ownership is taken before anything else, by design: the screen that now shows the pairing
    /// is the one that must end it). A requirement without a default, so that no implementation can drop it.
    ///
    /// [form] is what is asked for: a code, or a link (New code on the link screen, and Try again after a failed link, ask for the form
    /// shown; a screen asks for a code when it opens).
    func start(_ role: PairRole, owner: Int, form: PairForm) async

    /// **Show a link instead** (ANDROID-PLAN 0.1.143 §4 "Pair an agent (AA2)"): for the code the screen of [owner] shows, `device.pair.reject`
    /// of it, then `device.pair.create{role}` without `form`; the stage becomes the link's code. Only for a code pairing, not busy,
    /// owned by [owner]; anything else does nothing. Required, so that no implementation can drop it.
    /// Whether it was taken (false: there was no such code to replace, nothing was done).
    @discardableResult
    func showLink(owner: Int) async -> Bool

    /// The screen of [owner] takes over what is held (a feed item's screen shows the comparison of the one before it). Required, as
    /// ``start(_:owner:)`` is: only the owner's leave and acknowledge act.
    func claim(owner: Int)

    /// Step 3: `device.pair.approve`, with the first access length in seconds (nil: no access yet); never any grants. Only for the
    /// comparison of [pairingID]: one that is no longer the one held (the screen's sheet was for an older one) is not approved.
    func approve(pairingID: String, sessionSeconds: Int?) async

    /// "They don't match": `device.pair.reject` of the comparison of [pairingID] (the one the screen shows; another is not rejected);
    /// the stage becomes ``PairingStage/rejected(told:)``.
    func reject(pairingID: String) async

    /// The screen of [owner] left (Back, Cancel, or the screen released) without an answer: a pairing not approved is rejected, and
    /// nothing is held. Only while that screen still owns the pairing: a newer screen takes it over (``start(_:owner:)``,
    /// ``claim(owner:)``), so a late leave of an old screen never reaches it, and a pairing is ended by its owner only. The owner
    /// alone decides, whatever [token] the screen last saw (``PairingState/token``; nil: it left before its first state): a token
    /// gone stale in a timing gap must not skip the leave and strand the code.
    func leave(token: Int?, owner: Int)

    /// What a screen reads at its start: a final stage or a failure of the one before is cleared (the screen is about to ask for its
    /// own). Not a comparison's failure (a refused approval kept for another try): only its owner clears that, with
    /// ``acknowledge(token:owner:)`` (the screen itself, once its start has made it the owner). An expired code is left alone: ``start(_:owner:)`` rejects it.
    func acknowledge()

    /// A final stage was read (rejected, paired, ended, expired) by the screen of [owner]: back to nothing held, but only for the
    /// pairing of [token] that it owns.
    func acknowledge(token: Int, owner: Int)
}

extension PairingRepository {
    /// A screen's opening: a code.
    public func start(_ role: PairRole, owner: Int) async { await start(role, owner: owner, form: .code) }
}
