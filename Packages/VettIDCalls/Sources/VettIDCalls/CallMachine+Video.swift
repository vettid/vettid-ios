import Foundation
import VettIDVault

// Video in a call (VAULT-MESSAGING 0.98.0 §10.10 "Changing a call", "Media in an update", "Video frames"; ANDROID-PLAN §4 "Video
// in calls (C4)"): what the member's operations do, what the call's media is, and what the screens are told. The media itself,
// the cryptors and the camera are the engine's; this decides, asks the permission through ``CallMachine/cameraAllowed`` and says
// what happened.
extension CallMachine {
    /// The longest a call that has carried video lasts, counted from its answer (VAULT-MESSAGING "Nonce uniqueness of video": a
    /// MUST, as the video timestamp wraps after about 13.25 hours).
    static let maxVideoCall: Duration = .seconds(12 * 3600)

    // swiftlint:disable:next cyclomatic_complexity
    func handleVideo(_ s: CallSession?, _ m: CallMessage) {
        switch m {
        case .appActive(let active):
            appActive = active
            s?.engine?.setAppActive(active)
            if active, let s { sayCameraStopped(s) }
        case .mediaChosen(let seq, let media, let notice): if let s, s.seq == seq { settle(s, media, notice: notice) }
        case .requestVideo: if let s { requestVideo(s) }
        case .dropVideo: if let s { dropVideo(s) }
        case .acceptVideo: if let s { acceptVideo(s) }
        case .declineVideo: if let s { declineVideo(s) }
        case .cameraAsked(let seq, let purpose, let answer): if let s, s.seq == seq { onCameraAsked(s, purpose, answer) }
        case .camera(let on): if let s { setCameraOn(s, on) }
        case .switchCamera: if let s { switchCamera(s) }
        case .clearVideoNotice:
            if let s, s.notice != nil {
                s.notice = nil
                publish(s)
            }
        default: break
        }
    }

    // MARK: the call's media

    /// The media the call has is [media] now: from the start or the answer, from an accepted update, or this device's own drop of
    /// video. Says what the screen is to say, starts or stops the camera's use, and keeps the 12 hours of a call that carried
    /// video. The member's camera switch is on again after video was dropped.
    /// [agreed]: the peer has applied it too (false only for this device's own drop of video, which is local at once and agreed
    /// when the peer has applied it: ``UpdateState/dropPending``).
    func settle(_ s: CallSession, _ media: CallMediaKind, notice: VideoNotice.Kind? = nil, agreed: Bool = true) {
        let was = s.update.media
        s.update.media = media
        if agreed {
            s.update.agreedMedia = media
            if media == .audio { s.update.dropRetries = 0 }
        }
        if let notice {
            s.noticeCount += 1
            s.notice = VideoNotice(kind: notice, id: s.noticeCount)
        }
        if media == .video {
            s.carriedVideo = true
            armLongVideo(s)
        } else if was == .video {
            s.cameraOn = true
        }
        s.engine?.setCamera(media == .video && s.cameraOn)
        publish(s)
    }

    /// The call that has carried video ends 12 hours after its answer (``maxVideoCall``), by the machine's own forward-moving
    /// clock; armed again when the answer is known (a caller's video call is settled before its answer).
    func armLongVideo(_ s: CallSession) {
        guard s.carriedVideo else { return }
        let spent = s.answeredAtMs.map { clock.elapsedMs() - $0 } ?? 0
        timer(s, .longVideo, .milliseconds(max(0, Self.maxVideoCall.wholeMilliseconds - spent)))
    }

    /// What the screen is told about a video request (an own offer that asks for video and is unanswered, or the other member's
    /// that waits for the member).
    func videoRequest(_ s: CallSession) -> VideoRequest {
        if let peer = s.update.peer, peer.phase == .asking || peer.phase == .deciding, let until = s.update.asksUntil {
            return .peerAsks(until: until)
        }
        if s.update.media == .audio, s.update.own?.change.media == .video || s.update.wanted?.media == .video { return .asking }
        return .none
    }

    /// The first `a=ice-ufrag` of [sdp], nil if it has none.
    static func ufrag(of sdp: String) -> String? {
        sdp.components(separatedBy: .newlines).first { $0.hasPrefix("a=ice-ufrag:") }.map { String($0.dropFirst("a=ice-ufrag:".count)) }
    }

    // MARK: asking for video, and dropping it

    private func requestVideo(_ s: CallSession) {
        guard canUpdate(s), s.update.media == .audio, videoRequest(s) == .none, s.update.peer == nil else { return }
        askCamera(s, .request)
    }

    private func dropVideo(_ s: CallSession) {
        guard canUpdate(s), s.update.media == .video else { return }
        s.update.dropAsked = true
        want(s, UpdateChange(media: .audio, restart: false, asked: true))
    }

    /// The camera permission is asked in a task of the call, and its answer comes back through the queue.
    private func askCamera(_ s: CallSession, _ purpose: CameraPurpose) {
        let seq = s.seq
        let task = s.launch { [self] in
            let answer = await askCamera()
            // A question cancelled (the call ended, the offer was answered by the time-out or Not now) is no answer.
            if !Task.isCancelled { post(.cameraAsked(seq: seq, purpose, answer)) }
        }
        if case .accept = purpose { s.cameraAsking = task }
    }

    /// A refusal says so and leaves voice; our own screen only closed (a swipe down, **Not now**) changes nothing and says nothing: the
    /// other member's question stands, with its countdown, as it was.
    private func onCameraAsked(_ s: CallSession, _ purpose: CameraPurpose, _ answer: CameraAnswer) {
        switch purpose {
        case .request:
            guard canUpdate(s), s.update.media == .audio, s.update.peer == nil else { return }
            switch answer {
            case .allowed: want(s, UpdateChange(media: .video, restart: false, asked: true))
            case .refused: say(s, .cameraNotAllowed)
            case .dismissed: break
            }
        case .answer: onAnswerAsked(s, answer)
        case .accept(let peerSeq):
            // The countdown, or the member's "Not now", may have answered already: then nothing of this counts.
            guard var peer = s.update.peer, peer.seq == peerSeq, peer.phase == .deciding else { return }
            if answer == .dismissed {
                peer.phase = .asking
                s.update.peer = peer
                s.cameraAsking = nil
                publish(s)
                return
            }
            if answer == .refused { say(s, .cameraNotAllowed) }
            answerPeer(s, peer, answer == .allowed ? .video : .audio)
        }
    }

    /// **Answer with video**'s question is answered; only closed, the call stays as it was: ringing, unanswered.
    private func onAnswerAsked(_ s: CallSession, _ answer: CameraAnswer) {
        s.answerAsking = nil
        guard s.phase == .incoming else { return }
        switch answer {
        case .allowed: answerIncoming(s, video: true)
        case .refused: answerIncoming(s, video: false, notice: .cameraNotAllowed)
        case .dismissed: break
        }
    }

    func say(_ s: CallSession, _ kind: VideoNotice.Kind) {
        s.noticeCount += 1
        s.notice = VideoNotice(kind: kind, id: s.noticeCount)
        publish(s)
    }

    // MARK: the other member's video offer

    private func acceptVideo(_ s: CallSession) {
        guard var peer = s.update.peer, peer.phase == .asking else { return }
        peer.phase = .deciding
        s.update.peer = peer
        askCamera(s, .accept(peerSeq: peer.seq))
    }

    private func declineVideo(_ s: CallSession) {
        guard let peer = s.update.peer, peer.phase == .asking || peer.phase == .deciding else { return }
        answerPeer(s, peer, .audio)
    }

    /// The prompt's time is over (`exp` − 5 s on the vault's clock, the permission dialog counted in): the answer is `audio`.
    func onAskOver(_ s: CallSession) {
        guard let peer = s.update.peer, peer.phase == .asking || peer.phase == .deciding else { return }
        answerPeer(s, peer, .audio)
    }

    /// The member's decision is made: the offer is applied and answered with [media].
    func answerPeer(_ s: CallSession, _ held: PeerUpdate, _ media: CallMediaKind) {
        guard var peer = s.update.peer, peer.seq == held.seq, let sdp = peer.offerSdp else { return }
        cancelTimer(s, .videoAsk)
        // The question about the camera that may be up goes with the decision (its screen ends, nothing is asked of the system).
        s.cameraAsking?.cancel()
        s.cameraAsking = nil
        s.update.asksUntil = nil
        peer.answerMedia = media
        peer.phase = .preparing
        peer.offerSdp = nil
        s.update.peer = peer
        publish(s)
        prepareAnswer(s, peer, sdp: sdp)
        // The restart's candidates that came during the prompt follow the offer into the engine (answered audio, it is applied all
        // the same).
        let held = s.update.askCandidates
        s.update.askCandidates.removeAll()
        if !held.isEmpty, let engine = s.engine { s.enqueue { try await engine.addRemoteCandidates(held) } }
    }

    func prepareAnswer(_ s: CallSession, _ peer: PeerUpdate, sdp: String) {
        guard let engine = s.engine else { return }
        let seq = peer.seq
        let answering = peer.answerMedia
        enqueueUpdate(s, fail: .prepareFailed(peerSeq: seq)) { [self] in
            let answer = try await engine.prepareUpdateAnswer(sdp: sdp, answering: answering)
            post(.update(seq: s.seq, .answerPrepared(peerSeq: seq, sdp: answer)))
        }
    }

    // MARK: the camera

    private func setCameraOn(_ s: CallSession, _ on: Bool) {
        s.cameraOn = on
        s.engine?.setCamera(on && s.update.media == .video)
        publish(s)
    }

    private func switchCamera(_ s: CallSession) {
        guard cameras().canSwitch else { return }
        s.camera = s.camera.other
        s.engine?.setCameraPosition(s.camera)
        publish(s)
    }

    /// The camera question of **Answer with video**, asked by the controller before it answers through CallKit.
    package func askCameraForAnswer() async -> CameraAnswer { await askCamera() }

    /// What the engine says of the phone's camera: the one in use, or that it failed.
    func onCameraEvent(_ s: CallSession, _ e: MediaEvent) {
        switch e {
        case .camera(let position): onCamera(s, position)
        case .cameraFailed: onCameraFailed(s)
        default: break
        }
    }

    /// What the member says to the camera: there is one, and the member allows it (the permission is asked only when there is one).
    func askCamera() async -> CameraAnswer {
        guard cameras().hasCamera else { return .refused }
        if let cameraAsk { return await cameraAsk() }
        return await cameraAllowed() ? .allowed : .refused
    }

    /// The engine says the phone's camera failed and has stopped it (a capture error, or an interruption that did not end on its own).
    /// The camera is off here too, as the member's own switch turns it off (no update: the call's media is video all the same, with
    /// black frames), so that the screen and the engine agree. The screen says so once, for this call only: at once while the app is in
    /// front, and when the app is back if the failure landed in the background (the camera that the app stops there is no failure).
    func onCameraFailed(_ s: CallSession) {
        guard s.update.media == .video, s.cameraOn else { return }
        s.cameraOn = false
        s.engine?.setCamera(false)
        if appActive {
            say(s, .cameraStopped)
        } else {
            // Landing as the app leaves the foreground: nothing fails silently, so the line is said when the app is back.
            cameraStoppedPending = s.seq
            publish(s)
        }
    }

    /// The line of a failure that landed in the background, when the app is back: only for the call it belongs to, and only if the
    /// camera is still off (the member may have turned it on).
    private func sayCameraStopped(_ s: CallSession) {
        guard cameraStoppedPending == s.seq else { return }
        cameraStoppedPending = nil
        if s.update.media == .video, !s.cameraOn { say(s, .cameraStopped) }
    }

    /// The engine says which camera it is using (a rear camera the phone does not have leaves the front one).
    func onCamera(_ s: CallSession, _ position: CameraPosition) {
        guard s.camera != position else { return }
        s.camera = position
        publish(s)
    }

    /// The engine rolled back an answer that it had made (the vault refused it, nothing came by `exp`, the engine could not set it).
    /// An answer of `audio` stopped this device's video section for good (the engine cannot take that back), so a video call is a
    /// voice call here from now on, and the drop is sent as an offer, as this device's own drop is (chosen; not in the spec).
    func answerLost(_ s: CallSession, _ peer: PeerUpdate) {
        guard peer.answerMedia == .audio, peer.phase != .asking, peer.phase != .deciding, s.update.media == .video else { return }
        settle(s, .audio, agreed: false)
        // Not the member's change (they answered the question): a failure of this drop is not said to them, nor of its retries.
        s.update.dropAsked = false
        s.update.wanted = s.update.wanted.map { $0.merged(with: UpdateChange(media: .audio, restart: false, asked: false)) }
            ?? UpdateChange(media: .audio, restart: false, asked: false)
    }
}
