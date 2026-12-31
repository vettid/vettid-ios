import Foundation
import Observation
import VettIDVault

/// What the shell observes of the move to another phone (VAULT-MESSAGING §6.7.1, §11.14.10). Observable on its own, so
/// that the manager's forwarding properties are tracked through it.
@MainActor
@Observable
final class MoveFlags {
    /// The bookkeeping of a transfer, in memory only (not observed), and the runner of "Finish the move" made at its first
    /// use.
    @ObservationIgnored let book = MoveBook()
    @ObservationIgnored var runner: FinishMoveRunner?
    var changeCheck: ChangeCheck?
    var relayRefused = false // (0.84.0) the latest `vault.status` had `relay: "refused"`
    var keysNotice: VaultKeysNotice? // (§3.4.1 rule C) the vault's keys: a conflict, or new keys that cannot be confirmed
    var rotateOffered = false // (release R) ``LocalAccount/rotateOffer``
    var movedIn = false
    var finishMovePending = false
    var transferKeptSince: Date?
    var keptCheckPending = false
    var movedBack = false
    var movedAway = false
    var transferEnd: TransferEnd?
    var finishMoveHold: FailureKind?
}

/// How the end of a transfer to this phone was settled (``VaultManager/settleTransfer(_:collect:guid:)``).
enum TransferSettled {
    /// The move is paired and the credential taken over; the member's `user_guid` if the vault sent one.
    case completed(guid: String?)
    /// Nothing was approved: the handshake, the attested key and the epoch-1 secret are dropped.
    case dropped
    /// Paired, but the take-over did not complete: nothing is dropped; the next start does it again.
    case failed(any Error)
}

/// How a transfer ended without completing, and the stored start it had (the one a background wait is started for).
struct EndedTransfer: Equatable {
    let end: TransferEnd
    let start: Int64
}

/// The bookkeeping of a transfer, in memory only.
@MainActor
final class MoveBook {
    /// The transfer this (old) phone opened last, to cancel it when a new one is asked for.
    var openTransferID: String?
    /// The one task that settles the end of a transfer to this phone (a take-over, or a drop): every caller joins it.
    var settling: Task<TransferSettled, Never>?
    /// How the last settlement (or rejection) ended without completing, until a background wait tells it or a new transfer
    /// starts: for a wait that begins after the end (``VaultManager/waitForTransferInBackground(quiet:)``).
    var lastEnd: EndedTransfer?
    /// The window of collects before the drop that the settlement is running, to cut it short.
    var settleWindow: Task<VaultManager.WindowEnd, Never>?
    /// The wait of a transfer found waiting at a start (before its deadline), and whether the start was looked at.
    var transferWaiter: Task<Void, Never>?
    var transferResumed = false
    /// The times the app went to the background (``VaultManager/onBackground(budget:began:)``), and the times every device was
    /// forgotten (a wipe, a sign-out): what the settlement window watches, as a background ends the session too.
    var backgrounds = 0
    var sessionEnds = 0
    /// The session a transfer to this phone is waited for and settled through (``VaultManager/awaitTransferIn()``): a
    /// background ends the manager's session, and the foreground takes this one back rather than load a second device from
    /// the same stored state (one device, one writer, per transfer).
    var transferSession: VaultSession?
    /// The screen's ``VaultManager/awaitTransferIn()`` calls under way, from their first line: nothing else starts a
    /// background wait meanwhile (``VaultManager/watchWaitingTransfer(_:)``).
    var screenWaits = 0
    /// (§6.7.1) This process told the member that the move stopped on this phone (``VaultManager/transferInWaiting()``):
    /// not told again, even when its drop could not be saved.
    var stopTold = false
    /// A background wait asked for while the screen's ran (its `quiet`), started when that ends
    /// (``VaultManager/waitForTransferInBackground(quiet:)``).
    var backgroundAfterScreen: Bool?
    /// A new move forgets the kept end and the start a deferred wait was asked for.
    func forgetKeptEnd() {
        lastEnd = nil
        backgroundAfterScreenStart = nil
    }
    /// A wipe or a sign-out forgets all of it: the kept end and the deferred background wait with its start, so that none
    /// starts on a phone that was erased (no session, no keys).
    func forgetWaits() {
        forgetKeptEnd()
        backgroundAfterScreen = nil
        backgroundAfterScreenEnds = nil
    }
    /// The transfer's start that wait was asked for (its end is told for that start, even once the start is cleared).
    var backgroundAfterScreenStart: Int64?
    /// ``sessionEnds`` when that wait was deferred: if it moved since (a wipe, a sign-out), the wait does not start.
    var backgroundAfterScreenEnds: Int?
    /// The ``VaultManager/awaitTransferIn()`` calls under way (the screen's, the background's).
    var waitingIn = 0
    /// The ``VaultManager/transferIn(code:)`` calls under way: a start's resume waits for none to run (its start may be
    /// written before its handshake is saved).
    var startingIn = 0
    /// The ``VaultManager/redeemSetupCode(_:)`` calls under way, from their start to their record's write: a scan waits for
    /// none (``VaultManager/transferIn(code:)`` refuses meanwhile), since a redeem forgets the stored device and keys and
    /// binds the app key to the code's vault.
    var redeeming = 0
    /// The times a settlement window began to wait for the collector's round at its end (what a test awaits).
    var collectorRounds = 0
    /// The last collects of settlement windows that went out (a window cut during its last collect makes another).
    var finalCollects = 0
    /// When the last collect of a settlement window went out (uptime; what a test reads).
    var windowCollectSent: TimeInterval?
    /// How many collects of settlement windows ended, once what their end noted (a cut) was noted (what a test reads).
    var windowCollectsEnded = 0
    /// The last pause a settlement window asked for between its collects (seconds; what a test reads).
    var windowPauseSeconds: TimeInterval?
    /// The ticks of settlement windows' heartbeats (what a test that moves the clock awaits).
    var windowBeats = 0
    /// How many day-7 checks ended (any result): what a test awaits instead of a fixed time.
    var keptChecksFinished = 0
    /// The timer to the end of a kept transfer, and whether its end is being decided now.
    var keptTimer: Task<Void, Never>?
    var keptEnding = false
    /// The pending lock found at the start was taken up (once, after the first-run cleanup and the record).
    var lockResumed = false
    /// The earlier identity's unlock is being tried now (``VaultManager/pairEarlierIdentity(pin:skipping:)``): not a trial to settle.
    var trialDepth = 0
    /// Identities are being switched for the rule now (a status read of the rule waits).
    var ruleSwitching = 0
    /// The kept transfer of the record was looked at (once per process, at the start; then at each return to the foreground).
    var keptResumed = false
    /// Bumped by every move to the foreground and to the background: a check that saw it change was interrupted.
    var lifecycle = 0
    /// The wipe that runs now is an old phone's at the end of a kept transfer (it says so on the welcome screen).
    var wipeMovedAway = false
    /// The one re-read after a status found the relay refused (``VaultManager/noteRelay(status:)``), and whether it was made
    /// for this unlock.
    var relayRecheck: Task<Void, Never>?
    var relayRechecked = false
    /// The status reads begun (``VaultManager/beginStatusRead()``), the newest one applied to the notice, and the count of
    /// clears (a lock, a sign-out, a wipe) a read must not span.
    var statusSeq = 0
    var relayAppliedSeq = 0
    var relayEpoch = 0
    /// The ids of the active `identity.rotation_failed` feed items already acted on.
    var rotationFailedSeen = Set<String>()
    /// (IOS-PLAN 0.1.40 §4.9) The PIN the recovered phone's unlock just used, kept in memory only while the pairing runs on the
    /// screen in front, for the lost-ok unlock that may be sent again; forgotten when the app leaves the foreground (§6.3).
    var pairingPin: String?
}

extension VaultManager {
    /// (Release R, ANDROID-PLAN "Transfer") The offer to rotate the vault's keys after a PIN or password change.
    public internal(set) var rotateOffered: Bool {
        get { moveFlags.rotateOffered }
        set { moveFlags.rotateOffered = newValue }
    }

    /// (VAULT-MESSAGING §11.14.9 "A lost answer") Where the decision of a change whose answer was lost stands. Every change
    /// of it moves ``finishMoveHold`` too (it is the hold's text: checking, or unreachable).
    public internal(set) var changeCheck: ChangeCheck? {
        get { moveFlags.changeCheck }
        set {
            moveFlags.changeCheck = newValue
            refreshFinishMoveHold()
        }
    }

    /// "Finish the move" (VAULT-MESSAGING §11.14.10 step 4): once asked for, it completes (``FinishMoveRunner``).
    var finishMoveRunner: FinishMoveRunner {
        if let r = moveFlags.runner { return r }
        let r = makeFinishMoveRunner()
        moveFlags.runner = r
        return r
    }

    /// This phone received its vault by a direct transfer and has not left onboarding yet (``LocalAccount/movedIn``).
    public internal(set) var movedIn: Bool {
        get { moveFlags.movedIn }
        set { moveFlags.movedIn = newValue }
    }

    /// This new phone has not yet finished the move (``LocalAccount/finishMovePending``).
    public internal(set) var finishMovePending: Bool {
        get { moveFlags.finishMovePending }
        set { moveFlags.finishMovePending = newValue }
    }

    /// When this old phone approved a transfer it still keeps the keys for; nil otherwise (``checkKeptTransfer()``).
    public internal(set) var transferKeptSince: Date? {
        get { moveFlags.transferKeptSince }
        set { moveFlags.transferKeptSince = newValue }
    }

    /// The 7 days of a kept transfer are over and the vault has not given a definite answer yet (owner decision,
    /// 2026-10-23): this phone keeps its keys and checks again at each start and foreground. The shell shows a plain notice.
    public internal(set) var keptCheckPending: Bool {
        get { moveFlags.keptCheckPending }
        set { moveFlags.keptCheckPending = newValue }
    }

    /// This old phone opened the vault with its own keys after approving a transfer: it is the vault's phone again.
    public internal(set) var movedBack: Bool {
        get { moveFlags.movedBack }
        set { moveFlags.movedBack = newValue }
    }

    /// This old phone removed its keys at the end of a kept transfer (``LocalWipe/movedAway``).
    public internal(set) var movedAway: Bool {
        get { moveFlags.movedAway }
        set { moveFlags.movedAway = newValue }
    }

    /// A move waited for in the background ended without completing (``TransferEndNotice/transferEnd``).
    public internal(set) var transferEnd: TransferEnd? {
        get { moveFlags.transferEnd }
        set { moveFlags.transferEnd = newValue }
    }

    public func acknowledgeTransferEnd() { transferEnd = nil }

    /// (VAULT-MESSAGING 0.45.0 §11.14.9 step 2) Why "Finish the move" is held: a PIN or password change is being decided
    /// or the PIN is uncertain (the gate's failure kind); nil when the move can be finished. Observable: updated wherever a
    /// change starts or ends, or the PIN becomes uncertain or settles (``refreshFinishMoveHold()``).
    public internal(set) var finishMoveHold: FailureKind? {
        get { moveFlags.finishMoveHold }
        set { moveFlags.finishMoveHold = newValue }
    }

    var openTransferID: String? {
        get { moveFlags.book.openTransferID }
        set { moveFlags.book.openTransferID = newValue }
    }

    var keptTimer: Task<Void, Never>? {
        get { moveFlags.book.keptTimer }
        set { moveFlags.book.keptTimer = newValue }
    }

    var keptEnding: Bool {
        get { moveFlags.book.keptEnding }
        set { moveFlags.book.keptEnding = newValue }
    }

    var wipeMovedAway: Bool {
        get { moveFlags.book.wipeMovedAway }
        set { moveFlags.book.wipeMovedAway = newValue }
    }

    /// The account record changed: what it says of the move and of the rotate offer reaches the observed properties.
    func recordChanged(_ a: LocalAccount) {
        if rotateOffered != a.rotateOffer { rotateOffered = a.rotateOffer }
        if movedIn != a.movedIn { movedIn = a.movedIn }
        if finishMovePending != a.finishMovePending { finishMovePending = a.finishMovePending }
    }

    /// At the start (once, after the first-run cleanup): the wipe's notice is read, and the 7 days of a kept transfer
    /// (release R, §11.14.10) are checked.
    func resumeMoveState() {
        guard !moveFlags.book.keptResumed else { return }
        moveFlags.book.keptResumed = true
        movedAway = wiper?.movedAway ?? false
        settleTrial()
        resumeKeptTransfer()
    }

    func makeFinishMoveRunner() -> FinishMoveRunner {
        let ref = ManagerRef()
        ref.manager = self
        return Self.finishMoveRunner(ref, hold: config.finishMoveHold, sleep: config.lockTiming.sleep)
    }
}
