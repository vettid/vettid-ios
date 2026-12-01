import Foundation
import VettIDCrypto
import VettIDVault

// Changing a call (VAULT-MESSAGING 0.98.0 §10.10 "Changing a call", C4): an ICE restart after a change of network. The
// call's media, keys and suite stay those of the call; an update is an SDP exchange and nothing more. Every timer of an update
// counts the vault's clock: `exp` − `now` from the moment `{exp, now}` or the vault's offer is received, never the phone's
// own clock against `exp`. Video (C4 part 3): an offer for video is sent when the member asks (``CallMachine/requestVideo()``);
// the other member's is put to the member first (``PeerUpdate/Phase/asking``) and answered `audio` at `exp` − 5 s.
extension CallMachine {
    /// A call that may be changed: active, in form 2, with its media.
    func canUpdate(_ s: CallSession) -> Bool {
        s.phase == .active && s.formTwo && s.callId != nil && s.supersededBy == nil && s.engine != nil
    }

    // MARK: asking for a change

    /// An ICE restart is wanted (the network changed); sent when no offer is open or held.
    func requestRestart(_ s: CallSession) {
        want(s, UpdateChange(media: s.update.media, restart: true, keepsMedia: true))
    }

    func want(_ s: CallSession, _ change: UpdateChange) {
        s.update.wanted = s.update.wanted.map { $0.merged(with: change) } ?? change
        servicePending(s)
    }

    /// Sends the wanted change if nothing stands in the way: "a device never sends an offer while it holds an unanswered offer
    /// of the peer, or its own open one", nor in the 30 s after a `busy`.
    func servicePending(_ s: CallSession) {
        // The peer offer set aside is answered as soon as the exchange that held it is over.
        if canUpdate(s), let aside = s.update.setAside, s.update.peer == nil || s.update.peer?.phase == .rolledBack {
            s.update.setAside = nil
            let late = s.update.asideCandidates
            s.update.asideCandidates.removeAll()
            let waited = clock.elapsedMs() - aside.receivedAtMs
            // Answered while its window is open, whatever became of the own offer meanwhile; only an offer whose `exp` (the
            // vault's clock, from receipt) has passed is let go.
            if let exp = aside.update.exp, let now = aside.update.now, exp.timeIntervalSince(now) * 1000 > Double(waited) {
                beginPeerAnswer(s, aside.update, waitedMs: waited)
                // Behind the member's prompt the offer is not applied yet: its candidates wait for it.
                if let phase = s.update.peer?.phase, phase == .asking || phase == .deciding {
                    s.update.askCandidates += late
                } else if !late.isEmpty, let engine = s.engine {
                    s.enqueue { try await engine.addRemoteCandidates(late) }
                }
                return
            }
        }
        guard canUpdate(s), s.update.own == nil, s.update.peer == nil, !s.update.holding, let change = s.update.wanted else { return }
        s.update.wanted = nil
        // A change the call already has (a lost video offer that the peer's video offer then settled) is not sent again.
        // Skipped only when the call already has the change on both sides: against the media agreed with the peer, a drop is sent
        // until the peer has applied it, and against this device's own, a video request after a drop is sent as an offer that adds
        // video again.
        guard change.restart || change.media != s.update.agreedMedia || change.media != s.update.media else { return publish(s) }
        sendOffer(s, change)
    }

    private func sendOffer(_ s: CallSession, _ wanted: UpdateChange) {
        guard let engine = s.engine else { return }
        let seq = s.update.highest + 1
        guard seq <= CallWire.maxUpdateSeq else { return updateFailed(s, wanted) }
        // A restart that keeps the media carries the call's media now.
        let change = UpdateChange(media: wanted.keepsMedia ? s.update.media : wanted.media, restart: wanted.restart)
        s.update.own = OwnUpdate(seq: seq, change: change, wished: wanted)
        // Dropping video: the engine stops its video section as it makes the offer (the offer's section is `port 0`), so from here
        // this device sends and shows no video whatever becomes of the offer: the media is audio here, but still video as agreed
        // with the peer until it has applied the drop (chosen; not in the spec).
        if change.media == .audio, s.update.media == .video { settle(s, .audio, agreed: false) } else { publish(s) }
        enqueueUpdate(s, fail: .offerFailed(offerSeq: seq)) { [self] in
            let sdp = try await engine.createUpdateOffer(media: change.media, iceRestart: change.restart)
            post(.update(seq: s.seq, .offerMade(offerSeq: seq, sdp: sdp)))
        }
    }

    /// Engine work for an update, in the call's lane. A failure that is the update's alone (the engine could not make or apply
    /// it) rolls the engine back inside the same lane item, so that work queued behind it finds it stable, and is reported as
    /// [fail]; a security failure ends the call as everywhere else.
    func enqueueUpdate(
        _ s: CallSession, fail: UpdateReport, _ body: @escaping @MainActor () async throws -> Void
    ) {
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
                if let engine = s.engine {
                    do { try await engine.rollbackUpdate() } catch { post(.failed(seq: s.seq, .failed)) }
                }
                post(.update(seq: s.seq, fail))
            }
        }
    }

    /// The local description goes back (an own offer rolled back, or a peer's offer applied and not answered). A rollback that
    /// fails leaves the engine in a state no update can follow: the call ends as failed.
    private func rollbackEngine(_ s: CallSession) {
        guard let engine = s.engine else { return }
        s.enqueue { [self] in
            do {
                try await engine.rollbackUpdate()
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                post(.failed(seq: s.seq, .failed))
            }
        }
    }

    /// An own offer is over without an answer in use.
    /// The candidates held for it are dropped, because they belong to credentials that no longer exist (chosen; not in the spec).
    /// What waited for its answer goes too.
    /// Candidates can also be lost when an answer cannot be applied, and when the peer's restart candidates reach the answering
    /// side before the peer's offer has been applied; the two-phone test should watch for this.
    private func ownOfferOver(_ s: CallSession) {
        s.update.own = nil
        s.update.rollbackFor = nil
        cancelTimer(s, .updateRollback)
        s.pendingRemote.removeAll()
        s.pendingLocal.removeAll()
        rollbackEngine(s)
    }

    /// The change failed: the call goes on as it was, and the screen is told of the member's own (``CallState/Live/updateFailures``).
    /// The final failure of a drop (the retries spent, or a refusal of the vault) is counted here like any other, so the screen says
    /// "Couldn't change the call. It's still going."; the drop stays pending (``UpdateState/dropPending``), so the next restart or
    /// update carries audio, and until then the peer can stay in video (chosen; not in the spec).
    ///
    /// [retryDrop]: a failure that says nothing against sending again (not a refusal of the vault): a drop of video the peer has
    /// not applied is sent once more, up to ``UpdateState/maxDropRetries`` times. Any later offer carries the media this device
    /// has (audio), so the drop is also what the next restart says.
    private func updateFailed(_ s: CallSession, _ wished: UpdateChange?, retryDrop: Bool = false) {
        s.update.catchUps = 0
        let retrying = retryDrop && s.update.dropPending && s.update.wanted == nil && s.update.dropRetries < UpdateState.maxDropRetries
        if retrying {
            s.update.dropRetries += 1
            s.update.wanted = UpdateChange(media: .audio, restart: false)
        }
        // Only the member's own change that failed for good is said (once): not the restart after a change of network, which stays
        // silent (the call goes on), and not a drop that is being sent again (chosen; not in the spec).
        if !retrying, wished?.keepsMedia == false { s.update.failures += 1 }
        publish(s)
        scheduleFlush(s, timings.iceBatch)
        servicePending(s)
    }

    /// A change that was in hand before and is wanted again: the newer wish (if any) keeps its say.
    func requeue(_ s: CallSession, _ older: UpdateChange) {
        s.update.wanted = s.update.wanted.map { older.merged(with: $0) } ?? older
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
        // The seq must be above all the peer's offers seen. (While its own offer is open the caller's may equal or be below the
        // own `seq`: no check against it.) The vault recorded the seq of any offer it forwarded, so it counts even for one that is
        // then refused.
        guard u.exp != nil, u.now != nil, u.seq > s.update.peerHighest else { return }
        s.update.peerHighest = u.seq
        s.update.highest = max(s.update.highest, u.seq)
        // While an earlier one is being answered (not yet rolled back) the offer is set aside, the latest only, and answered when
        // that ends (chosen; not in the spec). An earlier one whose answer was rolled back and is only awaited again gives way to
        // it at once: the engine is stable, and the older answer's late reply changes nothing (chosen; not in the spec).
        if let held = s.update.peer, held.phase != .rolledBack {
            s.update.setAside = SetAside(update: u, receivedAtMs: clock.elapsedMs())
            s.update.asideCandidates.removeAll()
            return
        }
        beginPeerAnswer(s, u, waitedMs: 0)
    }

    /// Answers the peer offer [u], received [waitedMs] ago (set aside meanwhile): the wait for this device's vault is `exp` − `now`
    /// of the offer from its receipt, on the vault's clock.
    private func beginPeerAnswer(_ s: CallSession, _ u: CallUpdate, waitedMs: Int64) {
        guard let exp = u.exp, let now = u.now else { return }
        if s.update.peer != nil {
            cancelTimer(s, .updateAnswerWait)
            s.update.peer = nil
        }
        var lostOwn: OwnUpdate?
        if let own = s.update.own {
            // The caller's offer wins, and a peer offer that reaches this device was accepted by its vault, which drops a glare
            // itself: so the own offer is rolled back and its seq is remembered as abandoned, whatever its `exp`, and the peer's
            // is answered (§10.10 "What a device does"). An offer being applied is left to finish.
            if own.phase != .applying {
                lostOwn = own
                supersede(s, own, pastExp: own.phase == .open)
            }
        }
        let lostVideo = lostOwn?.change.media == .video
        // "Sections" (rule 2): refused before any of it reaches the media stack, and the SDP must show the signed media. An offer
        // that fails is not answered, and the offerer ends it at `exp` + 5 s.
        guard (try? CallMedia.requireUpdateMedia(u.sdp, media: u.media)) != nil else { return servicePending(s) }
        let offered = CallMediaKind(rawValue: u.media) ?? .audio
        var peer = PeerUpdate(seq: u.seq, answerMedia: .audio, offeredMedia: offered, innerID: Ulid.new(clock.now()))
        s.update.peer = peer
        s.update.answerWaitFor = u.seq
        let untilExp = max(0, exp.timeIntervalSince(now) - Double(waitedMs) / 1000)
        timer(s, .updateAnswerWait, .rounded(seconds: untilExp))
        // (VAULT-MESSAGING "Media in an update") Video is never turned on without the member: a video offer to a voice call is put
        // to the member, who has until `exp` − 5 s (the permission dialog counted in), then it is answered `audio`. Not asked: a
        // video offer in a video call (an ICE restart), an offer for audio (dropping video needs no consent, and is answered at
        // once), and (the glare exception of "Glare inside a call") the callee's own lost offer was video and so is the caller's.
        // While this device's own drop of video is unconfirmed the peer's video offer is answered `audio` and not put to the member,
        // who has just chosen voice only (chosen; not in the spec).
        let glareVideo = s.direction == .incoming && lostVideo && offered == .video
        if offered == .video, s.update.media == .audio, !glareVideo, !s.update.dropPending {
            peer.phase = .asking
            peer.offerSdp = u.sdp
            s.update.peer = peer
            let askFor = max(0, untilExp - timings.updateGrace.inSeconds)
            s.update.asksUntil = clock.now().addingTimeInterval(askFor)
            timer(s, .videoAsk, .rounded(seconds: askFor))
            publish(s)
            return
        }
        peer.answerMedia = offered == .video && s.update.media == .video || glareVideo ? .video : .audio
        s.update.peer = peer
        prepareAnswer(s, peer, sdp: u.sdp)
    }

    /// Own offer rolled back for the peer's (the glare, or the peer's offer that the vault accepted first, or one that came after
    /// the own offer's `exp`). Its change is sent again after the peer's is answered: at once when the vault has it as accepted
    /// or it was never sent, and when its reply says so (``onOfferReply``) while that is still out. An offer past its `exp` may
    /// still be answered, so its seq is remembered as abandoned.
    private func supersede(_ s: CallSession, _ own: OwnUpdate, pastExp: Bool) {
        if own.phase == .sending {
            s.update.lostSending[own.seq] = own.wished
        } else {
            requeue(s, own.wished)
        }
        if pastExp { abandon(s, own.seq) }
        ownOfferOver(s)
    }

    private func abandon(_ s: CallSession, _ seq: Int) {
        s.update.abandoned.append(seq)
        if s.update.abandoned.count > UpdateState.maxAbandoned { s.update.abandoned.removeFirst() }
    }

    private func onPeerAnswer(_ s: CallSession, _ u: CallUpdate) {
        if let own = s.update.own, own.seq == u.seq, own.phase == .open || own.phase == .sending {
            // A video answer to an audio offer is not used, and an answer whose SDP is more than "Sections" allows is refused
            // before the stack sees it: the call stays as it was.
            guard !(own.change.media == .audio && u.media == CallWire.mediaVideo),
                  (try? CallMedia.requireUpdateMedia(u.sdp, media: u.media)) != nil,
                  let answered = CallMediaKind(rawValue: u.media), let engine = s.engine else {
                ownOfferOver(s)
                updateFailed(s, own.wished)
                // The peer has applied its side of the answer: an offer that restores the current state follows.
                return requestRestart(s)
            }
            cancelTimer(s, .updateRollback)
            s.update.own?.phase = .applying
            // The restart's candidates held for the offer's acceptance go too: the answer may come before the vault's reply.
            scheduleFlush(s, timings.iceBatch)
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

    /// A `call.update` that this device's signalling refused as a security failure (no verified record of the call's connection)
    /// is not a lost reply: the call ends as the engine's own security failures do.
    private func securityFailure(_ s: CallSession, _ result: Result<CallUpdateReply, any Error>) -> Bool {
        guard case .failure(let error) = result, error is CallSecurityError else { return false }
        finish(s, .notEncrypted, CallReason.failed)
        return true
    }

    // swiftlint:disable:next cyclomatic_complexity
    func onUpdateReport(_ s: CallSession, _ r: UpdateReport) {
        switch r {
        case .offerMade(let seq, let sdp): onOfferMade(s, seq, sdp)
        case .offerFailed(let seq):
            guard let own = s.update.own, own.seq == seq else { return }
            s.update.own = nil
            s.pendingRemote.removeAll()
            updateFailed(s, own.wished, retryDrop: true)
        case .offerReply(let seq, let result): onOfferReply(s, seq, result)
        case .answerApplied(let seq, let media):
            guard let own = s.update.own, own.seq == seq else { return }
            s.update.own = nil
            s.update.highest = max(s.update.highest, seq)
            s.iceMessages = 0
            // The camera starts only now, when the answer has video; a video offer answered without it is "kept the call voice
            // only".
            settle(s, media, notice: own.change.media == .video && media == .audio ? .keptVoiceOnly : nil)
            // The other device's candidates that waited for the answer go to the stack now.
            releaseRemoteCandidates(s)
            scheduleFlush(s, timings.iceBatch)
            servicePending(s)
        case .applyFailed(let seq):
            // The lane rolled the engine back before this.
            guard let own = s.update.own, own.seq == seq else { return }
            s.update.own = nil
            s.update.rollbackFor = nil
            s.pendingRemote.removeAll()
            updateFailed(s, own.wished, retryDrop: true)
            // The peer applied the answer this device could not: an offer that restores the current state follows.
            requestRestart(s)
        case .answerPrepared(let seq, let sdp): onAnswerPrepared(s, seq, sdp)
        case .prepareFailed(let seq):
            guard let peer = s.update.peer, peer.seq == seq else { return }
            cancelTimer(s, .updateAnswerWait)
            answerLost(s, peer)
            s.update.peer = nil
            scheduleFlush(s, timings.iceBatch)
            servicePending(s)
        case .answerReply(let seq, let result): onAnswerReply(s, seq, result)
        case .answerCommitted(let seq):
            guard let peer = s.update.peer, peer.seq == seq else { return }
            s.update.peer = nil
            s.iceMessages = 0
            // The other member dropped video: "{First} switched to a voice call."
            settle(s, peer.answerMedia, notice: peer.offeredMedia == .audio && s.update.media == .video ? .switchedToVoice : nil)
            // The restart's candidates, gathered from the local description on, go only now (the peer has applied the offer's
            // answer's vault side first).
            scheduleFlush(s, timings.iceBatch)
            servicePending(s)
        case .commitFailed(let seq):
            // The vault accepted the answer, so the peer has applied the offer: this device could not (the lane rolled the engine
            // back), and the call is put right by an offer that restores its current state (chosen; not in the spec).
            guard let peer = s.update.peer, peer.seq == seq else { return }
            answerLost(s, peer)
            s.update.peer = nil
            requestRestart(s)
        }
    }

    private func releaseRemoteCandidates(_ s: CallSession) {
        guard !s.pendingRemote.isEmpty, s.remoteApplied, let engine = s.engine else { return }
        let waiting = s.pendingRemote
        s.pendingRemote.removeAll()
        s.enqueue { try await engine.addRemoteCandidates(waiting) }
    }

    private func dropPeer(_ s: CallSession) {
        cancelTimer(s, .updateAnswerWait)
        cancelTimer(s, .videoAsk)
        s.update.asksUntil = nil
        s.update.askCandidates.removeAll()
        if let peer = s.update.peer { answerLost(s, peer) }
        s.update.peer = nil
        publish(s)
        rollbackEngine(s)
        scheduleFlush(s, timings.iceBatch)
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
        let known = s.update.own?.seq == seq || s.update.lostSending[seq] != nil
        if known, securityFailure(s, result) { return }
        if let change = s.update.lostSending.removeValue(forKey: seq) {
            lostOfferReplied(s, seq, change, result)
            return
        }
        guard let own = s.update.own, own.seq == seq, own.phase != .applying else { return }
        switch result {
        case .success(let reply):
            s.update.highest = max(s.update.highest, seq)
            s.update.catchUps = 0
            guard let exp = reply.exp, let now = reply.now else {
                ownOfferOver(s)
                return updateFailed(s, own.wished)
            }
            // The rollback counts from now, on the vault's clock: `exp` − `now` + 5 s.
            let untilExp = Duration.rounded(seconds: max(0, exp.timeIntervalSince(now)))
            if own.phase == .sending { s.update.own?.phase = .open }
            s.update.own?.expiresAtMs = clock.elapsedMs() + untilExp.wholeMilliseconds
            s.iceMessages = 0
            s.update.rollbackFor = seq
            timer(s, .updateRollback, untilExp + timings.updateGrace)
            // The restart's candidates wait no longer.
            scheduleFlush(s, timings.iceBatch)
        case .failure(let error):
            ownOfferOver(s)
            ownOfferRefused(s, own, error)
        }
    }

    /// The reply for an own offer rolled back meanwhile (the peer's was answered instead). That a late reply decides what becomes of
    /// the change of a rolled-back offer is chosen; not in the spec.
    private func lostOfferReplied(_ s: CallSession, _ seq: Int, _ change: UpdateChange, _ result: Result<CallUpdateReply, any Error>) {
        switch result {
        case .success:
            s.update.highest = max(s.update.highest, seq)
            abandon(s, seq)
            requeue(s, change)
            servicePending(s)
        case .failure(let error):
            if let refused = error as? CallUpdateRefused, case .busy = refused {
                busyThenSend(s, change)
            } else if let refused = error as? CallUpdateRefused, case .badRequest(let highest) = refused {
                catchUp(s, highest)
                requeue(s, change)
                servicePending(s)
            } else {
                guard error is CallUpdateRefused else {
                    // No reply: the change is not dropped with the offer. If the vault did accept it, the stale seq of this one
                    // is caught up from its `bad_request{highest}`.
                    requeue(s, change)
                    return servicePending(s)
                }
                // A cap, an unknown call or a vault without updates: the change fails, and no request is spent against the cap.
                updateFailed(s, change)
            }
        }
    }

    private func ownOfferRefused(_ s: CallSession, _ own: OwnUpdate, _ error: any Error) {
        guard let refused = error as? CallUpdateRefused else {
            // No reply to the request (a timeout, a lost reply): the vault may have it. Treated as an offer that may be answered:
            // its `seq` counts, an answer that still comes is met with an offer that restores the state, and the change fails
            // (chosen; not in the spec).
            s.update.highest = max(s.update.highest, own.seq)
            abandon(s, own.seq)
            return updateFailed(s, own.wished, retryDrop: true)
        }
        switch refused {
        case .busy:
            // The peer's offer was accepted first: it is answered first.
            busyThenSend(s, own.wished)
        case .badRequest(let highest):
            // A stale `seq`: caught up from the vault's highest, and the change sent again while that raises the seq, which the
            // vault's cap bounds; a `bad_request` without `highest`, or one that does not raise it, is a failure (chosen; not in
            // the spec).
            catchUp(s, highest)
            if highest != nil, s.update.highest + 1 > own.seq, s.update.catchUps < UpdateState.maxCatchUps {
                s.update.catchUps += 1
                requeue(s, own.wished)
                servicePending(s)
            } else {
                updateFailed(s, own.wished)
            }
        case .notFound, .limit, .unsupportedType, .formOneCall:
            // Not worked around: no retry of a cap or of a vault that does not do updates.
            updateFailed(s, own.wished)
        }
    }

    private func catchUp(_ s: CallSession, _ highest: Int?) {
        if let highest { s.update.highest = max(highest, s.update.peerHighest) }
    }

    /// `busy` for an own offer: the peer's was accepted first, and is answered first. The caller sends its own again after 30 s
    /// (§10.10 "Glare inside a call"); the spec gives the callee no wait, so it sends again as soon as nothing is open.
    private func busyThenSend(_ s: CallSession, _ change: UpdateChange) {
        requeue(s, change)
        guard s.direction == .outgoing else { return servicePending(s) }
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
            requestRestart(s)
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
        abandon(s, own.seq)
        ownOfferOver(s)
        updateFailed(s, own.wished, retryDrop: true)
    }

    func onRetryOver(_ s: CallSession) {
        s.update.holding = false
        servicePending(s)
    }

    // MARK: the network

    /// The phone's default network is [path]: a real change of it (not the first reading, not the same path again) in an active
    /// form 2 call starts the 2 s with no further change before the ICE restart. What a change is (status, interface type, the
    /// primary interface, the gateways) is chosen; not in the spec.
    func onNetwork(_ path: NetworkPath) {
        let previous = lastPath
        lastPath = path
        guard let previous, previous != path, let s = session, canUpdate(s) else { return }
        timer(s, .networkSettle, timings.networkSettle)
    }

    func onNetworkSettled(_ s: CallSession) {
        // Offline now: nothing can be sent, and the path coming back is a change of its own (chosen; not in the spec).
        guard canUpdate(s), lastPath?.satisfied != false else { return }
        requestRestart(s)
    }
}
