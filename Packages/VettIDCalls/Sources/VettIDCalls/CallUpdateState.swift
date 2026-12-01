import Foundation
import VettIDVault

// What a call keeps for `call.update` (VAULT-MESSAGING 0.98.0 §10.10 "Changing a call").

/// What an update asks for: the media the call has if it is accepted, and whether ICE restarts.
struct UpdateChange: Equatable {
    var media: CallMediaKind
    var restart: Bool

    func merged(with other: UpdateChange) -> UpdateChange {
        UpdateChange(media: other.media, restart: restart || other.restart)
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
    let change: UpdateChange
    var phase = Phase.making
    /// When the offer's `exp` is over, on this device's own forward-moving clock (``CallClock/elapsedMs()``): the receipt of
    /// `{exp, now}` plus `exp` − `now`. Nil until the vault accepted the offer. Never the phone's wall clock against `exp`.
    var expiresAtMs: Int64?
}

/// The peer's offer this device is answering.
struct PeerUpdate {
    enum Phase {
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
    let answerMedia: CallMediaKind
    /// The request's inner id, kept so that its retransmission is the same request (§8.6).
    let innerID: String
    var phase = Phase.preparing
    var sdp: String?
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
    /// The media the call has now.
    var media = CallMediaKind.audio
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
    /// The seqs the running rollback timer and answer wait are for: a timer already queued for another offer does nothing.
    var rollbackFor: Int?
    var answerWaitFor: Int?
    /// Changes that failed (``CallState/Live/updateFailures``).
    var failures = 0

    /// How many rolled-back offers are remembered (chosen; not in the spec).
    static let maxAbandoned = 4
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
