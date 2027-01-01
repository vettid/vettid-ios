import Foundation
import VettIDVault

// What the vault says (VAULT-MESSAGING §10.10), and the glare of "Glare" (C2).

/// `call.end` reasons while an incoming call rings here; anything else is a missed call.
private let ringingHere: [String: CallEnd] = [CallReason.answeredElsewhere: .answeredElsewhere, CallReason.decline: .declinedHere]

/// While this device's call rings there; anything else is a failure.
private let ringingThere: [String: CallEnd] = [
    CallReason.decline: .declined,
    CallReason.busy: .busy,
    CallReason.timeout: .noAnswer,
    CallReason.unavailable: .unavailable,
    CallReason.hangup: .peerHungUp,
]

/// After the answer; anything else is the other member hanging up.
private let answeredReasons: [String: CallEnd] = [
    CallReason.unavailable: .unavailable,
    CallReason.failed: .failed,
    CallReason.answeredElsewhere: .answeredElsewhere,
]

extension CallMachine {
    // swiftlint:disable:next cyclomatic_complexity
    func onSignal(_ s: CallSession?, _ e: SignalEvent) {
        switch e {
        case .offer(let offer): onOffer(s, offer)
        case .ringing(let callId): if let s { onRinging(s, callId) }
        case .answer(let a): onAnswerEvent(s, a)
        case .answerRejected(let callId):
            if let s, s.callId == callId, s.direction == .outgoing { finish(s, .notEncrypted, CallReason.notEncrypted) }
        case .ice(let callId, let candidates): if let s { onIceEvent(s, callId, candidates) }
        case .end(let callId, let reason, let supersededBy):
            if let s {
                onEnd(s, callId: callId, reason: reason, supersededBy: supersededBy)
            } else {
                // No session: a call that ended before its offer came (VAULT-MESSAGING §8.4 gives no order); its offer coming
                // after is not rung (call ids are unique, §10.10).
                rememberEndedOther(callId)
            }
        case .update(let u): if let s { onUpdate(s, u) }
        }
    }

    private func onRinging(_ s: CallSession, _ callId: String) {
        guard s.callId == callId, s.phase == .calling else { return }
        s.phase = .ringing
        diagnostics.tapToRingingMs = clock.elapsedMs() - s.tappedAtMs
        publish(s)
    }

    private func onAnswerEvent(_ s: CallSession?, _ a: CallAnswer) {
        if let s, s.callId == a.callId, s.direction == .outgoing, s.phase == .calling || s.phase == .ringing {
            takeAnswer(s, a)
        } else {
            a.keys.wipe()
        }
    }

    /// The call's own candidates, or those of the call it lost a glare to (its offer held, or waited for), kept for that call
    /// (``CallSession/glareIce``).
    private func onIceEvent(_ s: CallSession, _ callId: String, _ candidates: [CallCandidate]) {
        if s.callId == callId {
            onIce(s, candidates)
        } else if s.glareOffer?.callId == callId || (s.glareOffer == nil && s.supersededBy == callId),
                  s.glareIce.count + candidates.count <= Self.maxPendingCandidates {
            s.glareIce += candidates
        }
    }

    func onIce(_ s: CallSession, _ all: [CallCandidate]) {
        var candidates = all
        // After a peer offer held while the call connects: the candidates of its restart (its ICE credentials) wait for it; every
        // other one, and one with no `ufrag`, goes on as usual.
        if let held = s.update.connectingUfrag, s.update.connectingOffer != nil {
            let mine = candidates.filter { $0.ufrag == held }
            if !mine.isEmpty, s.update.connectingCandidates.count + mine.count <= Self.maxPendingCandidates {
                s.update.connectingCandidates += mine
            }
            candidates = candidates.filter { $0.ufrag != held }
            if candidates.isEmpty { return }
        }
        // After a set-aside peer offer: its restart's candidates wait for it (bounded as the others are).
        if s.update.setAside != nil {
            if s.update.asideCandidates.count + candidates.count <= Self.maxPendingCandidates { s.update.asideCandidates += candidates }
            return
        }
        if let phase = s.update.peer?.phase, phase == .asking || phase == .deciding {
            if s.update.askCandidates.count + candidates.count <= Self.maxPendingCandidates { s.update.askCandidates += candidates }
            return
        }
        if s.remoteApplied, !s.update.holdsRemoteCandidates, let engine = s.engine {
            s.enqueue { try await engine.addRemoteCandidates(candidates) }
        } else if s.pendingRemote.count + candidates.count <= Self.maxPendingCandidates {
            s.pendingRemote += candidates
        }
    }

    private func onOffer(_ s: CallSession?, _ offer: CallOffer) {
        if hasEnded(offer.callId) { return } // a glare's winner, or another call, that already ended
        guard let s else {
            ring(offer)
            return
        }
        if glareWith(s, offer) {
            if s.supersededBy == offer.callId { takeGlare(s, offer) } else { s.glareOffer = offer }
        }
        // Otherwise: busy here. The vault rings every device, and this one is in another call.
    }

    /// The vault's `call.end` for the call here, for its held glare offer, or for neither: a call ended before its offer came
    /// (VAULT-MESSAGING §8.4 gives no order, and §10.10 "Glare" names either order of a glare's end and its winner's offer) is
    /// remembered, so that its late offer is neither answered nor rung.
    private func onEnd(_ s: CallSession, callId: String, reason: String, supersededBy: String?) {
        if s.glareOffer?.callId == callId {
            // The connection's held offer ended (its caller hung up): it is no longer one to ring or answer, and an offer for
            // it delivered again is not either.
            s.glareOffer = nil
            rememberEnded(callId)
        } else if let by = s.supersededBy, by == callId {
            // The winner itself ended before its offer reached this device: there is nothing to answer, and the vault ended
            // this device's own call already. A late offer for it is not answered or rung.
            rememberEnded(callId)
            finish(s, .missed, nil)
        } else if s.callId == callId, s.supersededBy == nil {
            // (While a lost glare waits for its winner, X's own end came already: a second one changes nothing.)
            if superseded(s, reason: reason, by: supersededBy) {
                if let held = s.glareOffer, held.callId == supersededBy, clock.now() < held.exp {
                    takeGlare(s, held)
                } else {
                    lostGlare(s, supersededBy)
                }
            } else {
                finish(s, ended(s, reason), nil)
            }
        } else if s.callId != callId {
            // While the call has no id (the early events full), its own end may be among these: remembering it is harmless,
            // since no offer for this device's own call comes here.
            rememberEndedOther(callId)
        }
    }

    /// (0.97.0 §10.10 "Placing a call") The vault's own end for the call whose `call.start` is still out, known by the id
    /// the start named before it went: the call ends now, as the vault says, and nothing is sent for it. Not only once the
    /// start returns. A glare's end (one naming its winner) is held for the start's answer as before (``CallSession/early``):
    /// what it means depends on the offers held with it.
    func endsPendingStart(_ s: CallSession, _ e: SignalEvent) -> Bool {
        guard case .end(let id, let reason, let by) = e, by == nil, s.callId == nil, s.supersededBy == nil,
              let starting = s.startingCallId, id == starting else { return false }
        s.startingCallId = nil
        finish(s, ended(s, reason), nil)
        return true
    }

    func rememberEndedOther(_ callId: String) {
        endedOthers.removeAll { $0 == callId }
        endedOthers.append(callId)
        if endedOthers.count > Self.maxEndedOthers { endedOthers.removeFirst() }
    }

    /// Whether the call [callId] is known to have ended here (``endedWinners``, ``endedOthers``).
    func hasEnded(_ callId: String) -> Bool { endedWinners.contains(callId) || endedOthers.contains(callId) }

    func rememberEnded(_ callId: String) {
        guard !endedWinners.contains(callId) else { return }
        endedWinners.append(callId)
        if endedWinners.count > Self.maxEndedWinners { endedWinners.removeFirst() }
    }

    /// [offer] is the connection's own call while this device's outgoing call to it still rings: a glare, perhaps.
    private func glareWith(_ s: CallSession, _ offer: CallOffer) -> Bool {
        s.direction == .outgoing && s.connectionId == offer.connectionId && offer.callId != s.callId
            && (s.supersededBy == nil || s.supersededBy == offer.callId)
            && (s.phase == .starting || s.phase == .calling || s.phase == .ringing)
    }

    /// The vault ended this device's ringing outgoing call because the connection's own call won a glare.
    private func superseded(_ s: CallSession, reason: String, by: String?) -> Bool {
        // Both vaults let the lower call id win (its 26 ASCII bytes): a winner that is not lower is no glare's.
        guard let by, let own = s.callId, Array(by.utf8).lexicographicallyPrecedes(Array(own.utf8)) else { return false }
        return reason == CallReason.busy && s.direction == .outgoing && (s.phase == .calling || s.phase == .ringing)
            && s.supersededBy == nil
    }

    /// The winner's offer is not here yet: this call's media goes (the microphone is let go), its screen stays, and the offer
    /// is answered when it comes. Nothing is sent: the vault already ended this call.
    private func lostGlare(_ s: CallSession, _ by: String?) {
        // The winner has ended already (its end came before the glare's): nothing to answer or wait for, as on the lost path
        // (``settleLost``).
        if let by, hasEnded(by) {
            // Kept among the winners, where other calls' ends cannot push it out.
            rememberEnded(by)
            return finish(s, .missed, nil)
        }
        s.supersededBy = by
        s.glareOffer = nil
        cancelTimer(s, .gather)
        cancelTimer(s, .iceFlush)
        s.canSendIce = false
        s.pendingLocal.removeAll()
        s.pendingRemote.removeAll()
        // The lost call's queued engine work is dropped, not run on a closed engine.
        s.dropLane()
        s.engine?.close()
        s.engine = nil
    }

    /// (D21 a) The member asked for this call seconds ago: the winning call [offer] from the same connection is answered here
    /// without asking, as soon as this device's own lost call is let go (nothing is sent for it). Calls are audio only
    /// (C1-C3), so the answer never carries more media than the lost call did (VAULT-MESSAGING 0.88.14). A video offer does not
    /// reach the machine at all (`callIncoming` refuses anything but one audio section), so a video winner is not answered:
    /// the lost call shows busy at its ring timer.
    private func takeGlare(_ s: CallSession, _ offer: CallOffer) {
        let ice = s.glareIce
        // (VAULT-MESSAGING §10.10 "Media in an update" and "Glare") Never more media than the lost call had: video only when the
        // lost call was a video call and so is the winner. The camera permission is asked as for any answer with video.
        let video = s.update.media == .video && offer.media == .video
        release(s)
        let y = incoming(offer)
        // The winner's candidates that came while this device's lost call was the session: waiting with the offer when it is
        // answered, as a ringing call's own are.
        if !ice.isEmpty { onIce(y, ice) }
        answerOrAsk(y, video: video)
    }

    func ring(_ offer: CallOffer) {
        let s = incoming(offer)
        publish(s)
        s.launch { [signalling] in try? await signalling.ringing(callId: offer.callId) }
        // The caller's `call.end{timeout}` normally ends the ringing; this is for a caller that has gone.
        let ringMs = (offer.ringFor + timings.incomingGrace).wholeMilliseconds
        let lo = timings.incomingGrace.wholeMilliseconds
        let hi = timings.maxIncomingRing.wholeMilliseconds
        timer(s, .ringIn, .milliseconds(min(max(ringMs, lo), hi)))
    }

    private func incoming(_ offer: CallOffer) -> CallSession {
        let s = newSession(offer.connectionId, .incoming)
        s.callId = offer.callId
        s.offer = offer
        s.phase = .incoming
        // What rings is the media asked for: "is video calling". Settled when the call is answered.
        s.update.media = offer.media
        return s
    }

    private func takeAnswer(_ s: CallSession, _ a: CallAnswer) {
        guard let engine = s.engine else {
            a.keys.wipe()
            return
        }
        cancelTimer(s, .ringOut)
        // Answered: an offer from the connection now is no glare, and is not rung after this call either.
        s.glareOffer = nil
        s.phase = .connecting
        s.answeredAtMs = clock.elapsedMs()
        s.keysSet = true
        s.remoteUfrag = Self.ufrag(of: a.sdp)
        s.keys = a.keys
        // The answer says whether the callee took the video: without it this is a voice call (no notice: the member asked for
        // video and gets a voice call, as for a refused camera).
        settle(s, s.update.media == .video ? a.media : .audio)
        if s.update.media == .audio, s.carriedVideo {
            // Offered video, answered without: no frame of video was ever sent, so there are no 12 hours of video to keep.
            s.carriedVideo = false
            cancelTimer(s, .longVideo)
        }
        // The keys first, then the answer: no frame is ever sent or played without them.
        s.enqueue { [self] in
            try await give(a.keys, to: engine)
            try await engine.acceptAnswer(sdp: a.sdp)
        }
        applyRemote(s)
        timer(s, .connect, timings.connect)
        startDiagnostics(s)
        publish(s)
    }

    /// What the other side's (or this member's other device's) `call.end` means here. (VAULT-MESSAGING 0.100.26) The peer's
    /// `not_encrypted` is "couldn't be encrypted" in any phase; `failed` never is, while the call waits for its first decrypted
    /// frame too (this device's own 20 s rule says that). (0.100.27) While this device rings, a `not_encrypted` can come only
    /// from this member's other device, whose Answer failed (the vault drops the peer's): this one stops ringing with "no longer
    /// available", not "answered elsewhere" (nobody did) and not "couldn't be encrypted" (nothing of this device's failed).
    /// If two of the member's devices answer at once, the sibling's failed Answer can reach this one while it is still preparing
    /// its own answer; this one then shows "couldn't be encrypted" (its member did tap Answer; keying on whether keys were set
    /// could hide a real failure).
    private func ended(_ s: CallSession, _ reason: String) -> CallEnd {
        if reason == CallReason.notEncrypted { return s.phase == .incoming ? .unavailable : .notEncrypted }
        switch s.phase {
        case .incoming: return ringingHere[reason] ?? .missed
        case .starting, .calling, .ringing: return ringingThere[reason] ?? .failed
        case .connecting, .active: return answeredReasons[reason] ?? .peerHungUp
        }
    }
}
