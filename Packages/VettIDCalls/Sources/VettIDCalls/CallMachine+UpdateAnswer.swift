import Foundation
import VettIDCrypto
import VettIDVault

// Changing a call (VAULT-MESSAGING 0.98.0 §10.10 "Changing a call", C4): this device's answer to the peer's offer.
extension CallMachine {
    // MARK: answering the peer's offer

    func onAnswerPrepared(_ s: CallSession, _ seq: Int, _ sdp: String) {
        guard var peer = s.update.peer, peer.seq == seq, peer.phase == .preparing else { return }
        guard (try? CallMedia.requireUpdateMedia(sdp, media: peer.answerMedia.rawValue)) != nil else { return dropPeer(s) }
        peer.phase = .awaitingVault
        peer.sdp = sdp
        s.update.peer = peer
        sendAnswer(s, peer)
    }

    /// Sends the answer. A request that is already out under the same inner id is cancelled first, and awaited: a request in
    /// flight shares its id with a retransmission, which would otherwise take its place and be sent as copies of it.
    func sendAnswer(_ s: CallSession, _ peer: PeerUpdate) {
        guard let callId = s.callId, let sdp = peer.sdp else { return }
        let seq = peer.seq
        let media = peer.answerMedia.rawValue
        let id = peer.innerID
        let previous = peer.request
        previous?.cancel()
        let task = s.launch { [self] in
            await previous?.value
            guard !Task.isCancelled else { return }
            let result: Result<CallUpdateReply, any Error>
            do {
                result = .success(try await signalling.update(callId: callId, seq: seq, role: .answer, media: media, sdp: sdp, innerID: id))
            } catch {
                result = .failure(error)
            }
            // Cancelled for its retransmission: what it saw is not the reply.
            guard !Task.isCancelled else { return }
            post(.update(seq: s.seq, .answerReply(peerSeq: seq, result)))
        }
        s.update.peer?.request = task
    }

    func onAnswerReply(_ s: CallSession, _ seq: Int, _ result: Result<CallUpdateReply, any Error>) {
        guard var peer = s.update.peer, peer.seq == seq else { return }
        if securityFailure(s, result) { return }
        switch (result, peer.phase) {
        case (.success, .awaitingVault):
            // Accepted: only now is the answer the local description.
            cancelTimer(s, .updateAnswerWait)
            peer.phase = .committing
            s.update.peer = peer
            guard let engine = s.engine else { return }
            enqueueUpdate(s, fail: .commitFailed(peerSeq: seq)) { [self] in
                try await engine.commitUpdateAnswer()
                post(.update(seq: s.seq, .answerCommitted(peerSeq: seq)))
            }
        case (.success, .rolledBack):
            // Accepted after all, though this device rolled back: the peer has applied the offer, so an offer that restores the
            // current state goes out.
            s.update.peer = nil
            s.iceMessages = 0
            requestRestart(s, restoring: true)
        case (.failure(let error), .awaitingVault):
            // A refusal: rolled back, the call as it was. Anything else (no reply) waits for `exp`.
            if error is CallUpdateRefused { dropPeer(s) }
        case (.failure, .rolledBack):
            s.update.peer = nil
            servicePending(s)
        case (_, .preparing), (_, .committing), (_, .asking), (_, .deciding):
            break
        }
    }

    /// No response from this device's vault by `exp` (its clock, from the offer's receipt): rolled back, then the request is
    /// sent once more with the same inner id, which gets the same answer.
    func onAnswerWaitOver(_ s: CallSession) {
        guard var peer = s.update.peer, s.update.answerWaitFor == peer.seq else { return }
        switch peer.phase {
        case .awaitingVault:
            peer.phase = .rolledBack
            s.update.peer = peer
            answerLost(s, peer)
            rollbackEngine(s)
            scheduleFlush(s, timings.iceBatch)
            sendAnswer(s, peer)
            servicePending(s)
        case .preparing, .asking, .deciding:
            // The engine is still on it (or the member was never asked in time): it is let go as soon as it returns.
            dropPeer(s)
        case .committing, .rolledBack:
            break
        }
    }

    func onRollbackOver(_ s: CallSession) {
        guard let own = s.update.own, s.update.rollbackFor == own.seq, own.phase == .open || own.phase == .sending else { return }
        // Unanswered by `exp` + 5 s: rolled back and the call goes on. An answer that still comes is met with a restoring offer.
        // A request whose reply is still out may have been accepted: its seq counts, so that the next change is not sent under it
        // (a reply is matched to an offer by its seq alone).
        s.update.highest = max(s.update.highest, own.seq)
        abandon(s, own.seq)
        ownOfferOver(s)
        updateFailed(s, own.wished, retryDrop: true)
    }

    func onRetryOver(_ s: CallSession) {
        s.update.holding = false
        s.update.holdsUntilPeerHandled = false
        servicePending(s)
    }
}
