import Foundation
import VettIDVault

// What a call keeps for `call.update` (VAULT-MESSAGING 0.98.0 §10.10 "Changing a call").

/// What an update asks for: the media the call has if it is accepted, and whether ICE restarts.
struct UpdateChange: Equatable {
    var media: CallMediaKind
    var restart: Bool
    /// A restart that asks nothing about the media: it carries whatever the call has when it is sent (a restart queued behind a
    /// drop or a video request must not undo it). ``media`` is then only the media at the time it was wanted.
    var keepsMedia = false
    /// The member asked for it (video, or dropping it): only such a change that fails is told to the member. A restart (a change of
    /// network, one that restores a state) is not asked for, and its failure is not said (chosen; not in the spec).
    var asked = false
    /// An offer that restores the state the peer has applied: once another own offer has been answered it is redundant.
    var restoring = false

    /// This change and then [other], the newer: the newer one's media wins, unless it keeps the call's.
    func merged(with other: UpdateChange) -> UpdateChange {
        UpdateChange(
            media: other.keepsMedia ? media : other.media, restart: restart || other.restart, keepsMedia: keepsMedia && other.keepsMedia,
            asked: asked || other.asked, restoring: restoring && other.restoring
        )
    }
}

/// This device's own offer, the only one it may have open.
struct OwnUpdate {
    enum Phase {
        /// The engine is making the offer.
        case making
        /// With the vault, which has not answered yet.
        case sending
        /// The vault accepted it (`{exp, now}`); the rollback timer runs, and the peer's answer may come.
        case open
        /// The peer's answer is being applied.
        case applying
    }

    let seq: Int
    /// What the offer carries: its media is concrete.
    let change: UpdateChange
    /// What was wanted when it was sent, which a requeue sends again (a restart that keeps the call's media stays one).
    let wished: UpdateChange
    var phase = Phase.making
    /// When the offer's `exp` is over, on this device's own forward-moving clock (``CallClock/elapsedMs()``): the receipt of
    /// `{exp, now}` plus `exp` − `now`. Nil until the vault accepted the offer. Never the phone's wall clock against `exp`.
    var expiresAtMs: Int64?
}

/// The peer's offer this device is answering.
struct PeerUpdate {
    enum Phase {
        /// (C4) The offer asks for video and the member has not said: the offer is not applied yet, and the prompt counts down to
        /// `exp` minus 5 s on the vault's clock.
        case asking
        /// (C4) The member said yes and the camera permission is being asked (the countdown still runs).
        case deciding
        /// The engine is applying the offer and making the answer.
        case preparing
        /// The answer is with this device's vault. Not the local description yet.
        case awaitingVault
        /// The vault accepted the answer; the engine sets it as the local description.
        case committing
        /// No answer from the vault by `exp`: rolled back, the request sent once more with the same inner id.
        case rolledBack
    }

    let seq: Int
    /// The media this device's answer carries.
    var answerMedia: CallMediaKind
    /// The media the offer asked for.
    let offeredMedia: CallMediaKind
    /// The request's inner id, kept so that its retransmission is the same request (§8.6).
    let innerID: String
    var phase = Phase.preparing
    /// The answer's SDP, once made.
    var sdp: String?
    /// The offer's SDP while the member is asked (not applied before the answer is known).
    var offerSdp: String?
    /// The request that carries the answer, cancelled before its retransmission is sent.
    var request: Task<Void, Never>?
}

/// A peer offer set aside, with when it was received (this device's forward-moving clock, ``CallClock/elapsedMs()``).
struct SetAside {
    let update: CallUpdate
    let receivedAtMs: Int64
}

/// One call's update bookkeeping. Touched only by the machine's loop.
struct UpdateState {
    /// The media the call has now **as this device has it**: what it sends and shows. A drop of video is local at once (the engine
    /// has stopped the video section as it made the offer), so this can be audio while the peer still has video.
    var media = CallMediaKind.audio
    /// The media **agreed with the peer**: set when an offer or an answer has been applied by both. Different from ``media`` only
    /// while this device's drop of video is not yet applied by the peer: the drop stays pending (``dropPending``).
    var agreedMedia = CallMediaKind.audio
    /// Drops sent again after a failure that is not a refusal of the vault (the cap of ``maxDropRetries``).
    var dropRetries = 0
    /// The highest `seq` seen from either side (this device's accepted offers, the peer's offers, a `bad_request`'s `highest`).
    var highest = 0
    /// The highest `seq` of the peer's offers seen.
    var peerHighest = 0
    var own: OwnUpdate?
    var peer: PeerUpdate?
    /// Own offers rolled back while their vault's reply was still out: the reply says what it meant (`busy`: the peer's was
    /// first, retry after 30 s).
    var lostSending: [Int: UpdateChange] = [:]
    /// Own offers rolled back that the peer may yet answer (unanswered by the rollback, or sent with no reply known): an answer
    /// for one of them is met with an offer that restores the current state.
    var abandoned: [Int] = []
    /// A change to send as soon as no offer is open and none is held.
    var wanted: UpdateChange?
    /// The 30 s after a `busy` are running: nothing is sent until they are over.
    var holding = false
    /// The wait after `busy` is the callee's: it ends when a peer offer has been handled (``peerHandledSinceBusy``) or after 30 s.
    var holdsUntilPeerHandled = false
    var peerHandledSinceBusy = false
    /// A peer offer that came while the call was `connecting`, answered once it is `active`.
    var connectingOffer: SetAside?
    /// The other device's candidates of ``connectingOffer``'s ICE credentials (their `ufrag` is the one of its SDP's `a=ice-ufrag`),
    /// bounded as the others are; given to the engine right after that offer's prepare when it is answered, dropped when it is let
    /// go. Every other candidate, the initial connection's included, goes to the engine at once.
    var connectingCandidates: [CallCandidate] = []
    var connectingUfrag: String?
    /// The latest peer offer received while an earlier one was still being answered, kept to be answered as soon as that exchange
    /// ends (chosen; not in the spec). Whatever becomes of the own offer, it is answered while its window is open; only a newer peer
    /// offer, or its own `exp` passing, takes it away.
    var setAside: SetAside?
    /// Stale-seq catch-ups for the change in hand, at most 16: the spec's window of seqs above the highest (chosen; not in the
    /// spec). Stale offers are not rate-capped, so this bounds a vault that keeps answering `bad_request`.
    var catchUps = 0
    /// The other device's candidates that came after ``setAside``'s offer, for it.
    var asideCandidates: [CallCandidate] = []
    /// (C4) The other device's candidates that came while its video offer waits for the member (not applied yet, so the engine still
    /// has the old credentials and would drop them): given to the engine right after the offer is applied.
    var askCandidates: [CallCandidate] = []
    /// The seqs the running rollback timer and answer wait are for: a timer already queued for another offer does nothing.
    var rollbackFor: Int?
    var answerWaitFor: Int?
    /// Changes that failed, all of them, and those the member asked for (``CallState/Live/updateFailures`` counts the latter).
    var failures = 0
    var memberFailures = 0
    /// (C4) When the prompt for the other member's video offer ends, on this machine's own clock (shown by the screen).
    var asksUntil: Date?

    /// How many rolled-back offers are remembered (chosen; not in the spec).
    static let maxAbandoned = 4
    /// How often a drop of video that failed (no reply, an offer the engine or the peer could not apply) is sent again by itself.
    static let maxDropRetries = 2

    /// This device has dropped video and the peer has not applied it.
    var dropPending: Bool { agreedMedia == .video && media == .audio }
    /// Whether the drop that is pending was the member's (**Voice only**) and not the follow-up of an answer that was lost: a drop sent
    /// again keeps it, so only the member's own failed drop is told to them.
    var dropAsked = false
    static let maxCatchUps = 16

    /// New local candidates wait while the own offer is not yet accepted by the vault (its `{exp, now}` releases them), and while
    /// this device's answer is not yet the local description: a candidate of the restart must not reach the peer before its offer or
    /// answer has (chosen; not in the spec).
    var holdsLocalCandidates: Bool {
        if let own, own.phase == .making || own.phase == .sending { return true }
        guard let peer else { return false }
        return peer.phase != .rolledBack
    }

    /// The other device's candidates wait while the own offer is unanswered, and are added once its answer is applied; they are
    /// dropped when the offer is rolled back (chosen; not in the spec).
    var holdsRemoteCandidates: Bool { own != nil && peer == nil && setAside == nil }
}

/// What a task of a call's update reports back to the machine's loop.
enum UpdateReport: Sendable {
    case offerMade(offerSeq: Int, sdp: String)
    case offerFailed(offerSeq: Int)
    case offerReply(offerSeq: Int, Result<CallUpdateReply, any Error>)
    case answerApplied(offerSeq: Int, media: CallMediaKind)
    case applyFailed(offerSeq: Int)
    case answerPrepared(peerSeq: Int, sdp: String)
    case prepareFailed(peerSeq: Int)
    case answerReply(peerSeq: Int, Result<CallUpdateReply, any Error>)
    case answerCommitted(peerSeq: Int)
    case commitFailed(peerSeq: Int)
}

extension SetAside {
    /// The `a=ice-ufrag` of the offer's SDP (the first one), nil if it has none.
    var ufrag: String? {
        for line in update.sdp.components(separatedBy: .newlines) where line.hasPrefix("a=ice-ufrag:") {
            return String(line.dropFirst("a=ice-ufrag:".count))
        }
        return nil
    }
}

extension CallCandidate {
    /// The `ufrag` a candidate line carries (`... generation 0 ufrag abcd network-id 1`), nil if it carries none.
    var ufrag: String? {
        let parts = candidate.split(separator: " ")
        guard let i = parts.firstIndex(of: "ufrag"), i + 1 < parts.count else { return nil }
        return String(parts[i + 1])
    }
}
