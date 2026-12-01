import Foundation
import VettIDCrypto
import VettIDVault

// Changing a call (VAULT-MESSAGING 0.98.0 §10.10 "Changing a call", C4): an ICE restart after a change of network. The
// call's media, keys and suite stay those of the call; an update is an SDP exchange and nothing more. Every timer of an update
// counts the vault's clock: `exp` − `now` from the moment `{exp, now}` or the vault's offer is received, never the phone's
// own clock against `exp`. No video is offered, and a video offer is answered as "Not now" answers it (audio, the video
// section `port 0`): the video media and its prompt are a later change.
extension CallMachine {
    /// A call that may be changed: active, in form 2, with its media.
    func canUpdate(_ s: CallSession) -> Bool {
        s.phase == .active && s.formTwo && s.callId != nil && s.supersededBy == nil && s.engine != nil
    }

    // MARK: asking for a change

    /// An ICE restart is wanted (the network changed); sent when no offer is open or held.
    func requestRestart(_ s: CallSession) {
        want(s, UpdateChange(media: s.update.media, restart: true))
    }

    func want(_ s: CallSession, _ change: UpdateChange) {
        s.update.wanted = s.update.wanted.map { $0.merged(with: change) } ?? change
        servicePending(s)
    }

    /// Sends the wanted change if nothing stands in the way: "a device never sends an offer while it holds an unanswered offer
    /// of the peer, or its own open one", nor in the 30 s after a `busy`.
    func servicePending(_ s: CallSession) {
        guard canUpdate(s), s.update.own == nil, s.update.peer == nil, !s.update.holding, let change = s.update.wanted else { return }
        s.update.wanted = nil
        sendOffer(s, change)
    }

    private func sendOffer(_ s: CallSession, _ change: UpdateChange) {
        guard let engine = s.engine else { return }
        let seq = s.update.highest + 1
        guard seq <= CallWire.maxUpdateSeq else { return updateFailed(s) }
        s.update.own = OwnUpdate(seq: seq, change: change)
        enqueueUpdate(s, fail: .offerFailed(offerSeq: seq)) { [self] in
            let sdp = try await engine.createUpdateOffer(media: change.media, iceRestart: change.restart)
            post(.update(seq: s.seq, .offerMade(offerSeq: seq, sdp: sdp)))
        }
    }

    /// Engine work for an update, in the call's lane. A failure that is the update's alone (the engine could not make or apply
    /// it) is reported as [fail]; one that is a security failure ends the call as everywhere else.
    private func enqueueUpdate(_ s: CallSession, fail: UpdateReport?, _ body: @escaping @MainActor () async throws -> Void) {
        s.enqueue { [self] in
            do {
                try await body()
            } catch is CancellationError {
                throw CancellationError()
            } catch let e as CallSecurityError {
                throw e
            } catch let e as MediaLoggingError {
                throw e
            } catch let e as MediaNotEncryptedError {
                throw e
            } catch {
                if let fail { post(.update(seq: s.seq, fail)) }
            }
        }
    }

    private func rollbackEngine(_ s: CallSession) {
        guard let engine = s.engine else { return }
        enqueueUpdate(s, fail: nil) { try await engine.rollbackUpdate() }
    }

    /// The change failed: the call goes on as it was, and the screen is told (``CallState/Live/updateFailures``).
    private func updateFailed(_ s: CallSession) {
        s.update.failures += 1
        publish(s)
        servicePending(s)
    }

    // MARK: what the vault delivers

    func onUpdate(_ s: CallSession, _ u: CallUpdate) {
        guard s.callId == u.callId, canUpdate(s) else { return }
        switch u.role {
        case .offer: onPeerOffer(s, u)
        case .answer: onPeerAnswer(s, u)
        }
    }

    private func onPeerOffer(_ s: CallSession, _ u: CallUpdate) {
        // One offer of the peer at a time, with a `seq` above all its offers seen. (While its own offer is open the caller's may
        // equal or be below the own `seq`: no check against it.)
        guard let exp = u.exp, let now = u.now, s.update.peer == nil, u.seq > s.update.peerHighest else { return }
        if let own = s.update.own {
            // The caller's offer wins. As the caller, an offer of the peer while this device's own is accepted and open is a
            // glare the vault drops: it does not reach here, and is not answered if it does.
            if s.direction == .outgoing, own.phase == .open { return }
            if own.phase != .applying { supersede(s, own) }
        }
        s.update.peerHighest = u.seq
        s.update.highest = max(s.update.highest, u.seq)
        // (This PR has no video media: a video offer is answered audio, the video section rejected, as "Not now" would.)
        let peer = PeerUpdate(seq: u.seq, answerMedia: .audio, innerID: Ulid.new(clock.now()))
        s.update.peer = peer
        // The wait for this device's vault counts from here, on the vault's clock.
        timer(s, .updateAnswerWait, .rounded(seconds: max(0, exp.timeIntervalSince(now))))
        guard let engine = s.engine else { return }
        enqueueUpdate(s, fail: .prepareFailed(peerSeq: u.seq)) { [self] in
            let sdp = try await engine.prepareUpdateAnswer(sdp: u.sdp, answering: peer.answerMedia)
            post(.update(seq: s.seq, .answerPrepared(peerSeq: u.seq, sdp: sdp)))
        }
    }

    /// Own offer rolled back for the peer's (the glare, or the peer's offer that the vault accepted first). Its change is sent
    /// again after the peer's is answered: at once when the vault has it as accepted or it was never sent, and when its reply
    /// says so (``onOfferReply``) while that is still out.
    private func supersede(_ s: CallSession, _ own: OwnUpdate) {
        cancelTimer(s, .updateRollback)
        s.update.own = nil
        if own.phase == .sending {
            s.update.lostSending[own.seq] = own.change
        } else {
            s.update.wanted = s.update.wanted.map { $0.merged(with: own.change) } ?? own.change
        }
        rollbackEngine(s)
    }

    private func onPeerAnswer(_ s: CallSession, _ u: CallUpdate) {
        if let own = s.update.own, own.seq == u.seq, own.phase == .open || own.phase == .sending {
            // A video answer to an audio offer is not used: the call stays as it was.
            guard !(own.change.media == .audio && u.media == CallWire.mediaVideo),
                  let answered = CallMediaKind(rawValue: u.media), let engine = s.engine else {
                cancelTimer(s, .updateRollback)
                s.update.own = nil
                rollbackEngine(s)
                return updateFailed(s)
            }
            cancelTimer(s, .updateRollback)
            s.update.own?.phase = .applying
            enqueueUpdate(s, fail: .applyFailed(offerSeq: u.seq)) { [self] in
                try await engine.acceptUpdateAnswer(sdp: u.sdp, media: answered)
                post(.update(seq: s.seq, .answerApplied(offerSeq: u.seq, media: answered)))
            }
        } else if s.update.own?.seq != u.seq, let i = s.update.abandoned.firstIndex(of: u.seq) {
            // An answer for an offer already rolled back: the peer applied it, so a fresh offer restores the current state.
            s.update.abandoned.remove(at: i)
            requestRestart(s)
        }
    }

    // MARK: what this call's tasks report

    // swiftlint:disable:next cyclomatic_complexity
    func onUpdateReport(_ s: CallSession, _ r: UpdateReport) {
        switch r {
        case .offerMade(let seq, let sdp): onOfferMade(s, seq, sdp)
        case .offerFailed(let seq):
            guard s.update.own?.seq == seq else { return }
            s.update.own = nil
            rollbackEngine(s)
            updateFailed(s)
        case .offerReply(let seq, let result): onOfferReply(s, seq, result)
        case .answerApplied(let seq, let media):
            guard s.update.own?.seq == seq else { return }
            s.update.own = nil
            s.update.media = media
            s.update.caughtUp = false
            publish(s)
            servicePending(s)
        case .applyFailed(let seq):
            guard s.update.own?.seq == seq else { return }
            s.update.own = nil
            rollbackEngine(s)
            updateFailed(s)
        case .answerPrepared(let seq, let sdp): onAnswerPrepared(s, seq, sdp)
        case .prepareFailed(let seq):
            guard s.update.peer?.seq == seq else { return }
            dropPeer(s)
        case .answerReply(let seq, let result): onAnswerReply(s, seq, result)
        case .answerCommitted(let seq):
            guard let peer = s.update.peer, peer.seq == seq else { return }
            s.update.peer = nil
            s.update.media = peer.answerMedia
            s.iceMessages = 0
            publish(s)
            servicePending(s)
        case .commitFailed(let seq):
            // The vault accepted the answer, so the peer has applied the offer: this device could not, and the call is put right
            // by an offer that restores its current state.
            guard s.update.peer?.seq == seq else { return }
            s.update.peer = nil
            rollbackEngine(s)
            requestRestart(s)
        }
    }

    private func dropPeer(_ s: CallSession) {
        cancelTimer(s, .updateAnswerWait)
        s.update.peer = nil
        rollbackEngine(s)
        servicePending(s)
    }

    private func onOfferMade(_ s: CallSession, _ seq: Int, _ sdp: String) {
        guard var own = s.update.own, own.seq == seq, own.phase == .making, let callId = s.callId else { return }
        own.phase = .sending
        s.update.own = own
        let media = own.change.media.rawValue
        s.launch { [self] in
            let result: Result<CallUpdateReply, any Error>
            do {
                result = .success(try await signalling.update(callId: callId, seq: seq, role: .offer, media: media, sdp: sdp, innerID: nil))
            } catch {
                result = .failure(error)
            }
            post(.update(seq: s.seq, .offerReply(offerSeq: seq, result)))
        }
    }

    private func onOfferReply(_ s: CallSession, _ seq: Int, _ result: Result<CallUpdateReply, any Error>) {
        if let change = s.update.lostSending.removeValue(forKey: seq) {
            lostOfferReplied(s, seq, change, result)
            return
        }
        guard let own = s.update.own, own.seq == seq, own.phase != .applying else { return }
        switch result {
        case .success(let reply):
            s.update.highest = max(s.update.highest, seq)
            guard let exp = reply.exp, let now = reply.now else {
                s.update.own = nil
                rollbackEngine(s)
                return updateFailed(s)
            }
            // The rollback counts from now, on the vault's clock: `exp` − `now` + 5 s.
            if own.phase == .sending { s.update.own?.phase = .open }
            s.iceMessages = 0
            timer(s, .updateRollback, .rounded(seconds: max(0, exp.timeIntervalSince(now))) + timings.updateGrace)
        case .failure(let error):
            s.update.own = nil
            rollbackEngine(s)
            ownOfferRefused(s, own, error)
        }
    }

    /// The reply for an own offer rolled back meanwhile (the peer's was answered instead).
    private func lostOfferReplied(_ s: CallSession, _ seq: Int, _ change: UpdateChange, _ result: Result<CallUpdateReply, any Error>) {
        switch result {
        case .success:
            s.update.highest = max(s.update.highest, seq)
            s.update.abandoned.append(seq)
            if s.update.abandoned.count > UpdateState.maxAbandoned { s.update.abandoned.removeFirst() }
            want(s, change)
        case .failure(let error):
            if let refused = error as? CallUpdateRefused, case .busy = refused {
                holdThenSend(s, change)
            } else if let refused = error as? CallUpdateRefused, case .badRequest(let highest) = refused {
                catchUp(s, highest)
                want(s, change)
            } else {
                servicePending(s)
            }
        }
    }

    private func ownOfferRefused(_ s: CallSession, _ own: OwnUpdate, _ error: any Error) {
        guard let refused = error as? CallUpdateRefused else {
            // No answer to the request (a timeout, a lost reply): the vault may have it. Its `seq` counts, and an answer that
            // still comes is met with an offer that restores the state.
            s.update.highest = max(s.update.highest, own.seq)
            s.update.abandoned.append(own.seq)
            if s.update.abandoned.count > UpdateState.maxAbandoned { s.update.abandoned.removeFirst() }
            return updateFailed(s)
        }
        switch refused {
        case .busy:
            // The peer's offer was accepted first: it is answered, and this one is sent again after 30 s.
            holdThenSend(s, own.change)
        case .badRequest(let highest):
            // A stale `seq`: caught up from the vault's highest, and the change sent once more with the next one.
            catchUp(s, highest)
            if highest != nil, !s.update.caughtUp {
                s.update.caughtUp = true
                want(s, own.change)
            } else {
                updateFailed(s)
            }
        case .notFound, .limit, .unsupportedType, .formOneCall:
            // Not worked around: no retry of a cap or of a vault that does not do updates.
            updateFailed(s)
        }
    }

    private func catchUp(_ s: CallSession, _ highest: Int?) {
        if let highest { s.update.highest = max(highest, s.update.peerHighest) }
    }

    private func holdThenSend(_ s: CallSession, _ change: UpdateChange) {
        s.update.wanted = s.update.wanted.map { $0.merged(with: change) } ?? change
        s.update.holding = true
        timer(s, .updateRetry, timings.updateBusyRetry)
    }

    // MARK: answering the peer's offer

    private func onAnswerPrepared(_ s: CallSession, _ seq: Int, _ sdp: String) {
        guard var peer = s.update.peer, peer.seq == seq, peer.phase == .preparing else { return }
        peer.phase = .awaitingVault
        peer.sdp = sdp
        s.update.peer = peer
        sendAnswer(s, peer)
    }

    private func sendAnswer(_ s: CallSession, _ peer: PeerUpdate) {
        guard let callId = s.callId, let sdp = peer.sdp else { return }
        let seq = peer.seq
        let media = peer.answerMedia.rawValue
        let id = peer.innerID
        s.launch { [self] in
            let result: Result<CallUpdateReply, any Error>
            do {
                result = .success(try await signalling.update(callId: callId, seq: seq, role: .answer, media: media, sdp: sdp, innerID: id))
            } catch {
                result = .failure(error)
            }
            post(.update(seq: s.seq, .answerReply(peerSeq: seq, result)))
        }
    }

    private func onAnswerReply(_ s: CallSession, _ seq: Int, _ result: Result<CallUpdateReply, any Error>) {
        guard var peer = s.update.peer, peer.seq == seq else { return }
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
            requestRestart(s)
        case (.failure(let error), .awaitingVault):
            // A refusal: rolled back, the call as it was. Anything else (no reply) waits for `exp`.
            if error is CallUpdateRefused { dropPeer(s) }
        case (.failure, .rolledBack):
            s.update.peer = nil
            servicePending(s)
        case (_, .preparing), (_, .committing):
            break
        }
    }

    /// No response from this device's vault by `exp` (its clock, from the offer's receipt): rolled back, then the request is
    /// sent once more with the same inner id, which gets the same answer.
    func onAnswerWaitOver(_ s: CallSession) {
        guard var peer = s.update.peer else { return }
        switch peer.phase {
        case .awaitingVault:
            peer.phase = .rolledBack
            s.update.peer = peer
            rollbackEngine(s)
            sendAnswer(s, peer)
        case .preparing:
            // The engine is still on it: it is let go as soon as it returns.
            dropPeer(s)
        case .committing, .rolledBack:
            break
        }
    }

    func onRollbackOver(_ s: CallSession) {
        guard let own = s.update.own, own.phase == .open || own.phase == .sending else { return }
        // Unanswered by `exp` + 5 s: rolled back and the call goes on. An answer that still comes is met with a restoring offer.
        s.update.own = nil
        s.update.abandoned.append(own.seq)
        if s.update.abandoned.count > UpdateState.maxAbandoned { s.update.abandoned.removeFirst() }
        rollbackEngine(s)
        updateFailed(s)
    }

    func onRetryOver(_ s: CallSession) {
        s.update.holding = false
        servicePending(s)
    }

    // MARK: the network

    /// The phone's default network is [path]: a real change of it (not the first reading, not the same path again) in an active
    /// form 2 call starts the 2 s with no further change before the ICE restart.
    func onNetwork(_ path: NetworkPath) {
        let previous = lastPath
        lastPath = path
        guard let previous, previous != path, let s = session, canUpdate(s) else { return }
        timer(s, .networkSettle, timings.networkSettle)
    }

    func onNetworkSettled(_ s: CallSession) {
        // Offline now: nothing can be sent, and the path coming back is a change of its own.
        guard canUpdate(s), lastPath?.satisfied != false else { return }
        requestRestart(s)
    }
}
