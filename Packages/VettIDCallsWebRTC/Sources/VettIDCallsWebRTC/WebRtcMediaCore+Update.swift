import Foundation
import VettIDCalls
import VettIDCrypto
@preconcurrency import WebRTC

// Changing a call (VAULT-MESSAGING 0.98.0 §10.10 "Changing a call", C4): an ICE restart, adding or dropping video, as an offer or
// as the answer to the other device's offer, and the rollback of either. The call's audio cryptors, keys and suite are not
// touched: an update is an SDP exchange in a call whose keys are set. Video added brings a video transceiver with its cryptors,
// made before the SDP with its section is made or applied (rule 2); video dropped stops it (its section is `port 0`), and
// adding it again makes a new one on the same m-line, with a new mid and a new SSRC (checked). The checks that no media exists
// outside the frame encryption are those of the call's own offer and answer.
extension WebRtcMediaCore {
    /// A new local offer, the local description at once: with [iceRestart] the stack gathers again with new credentials.
    func updateOffer(media: CallMediaKind, iceRestart: Bool) async throws -> String {
        try await onQueue { core in
            try core.requireStable()
            if media == .video {
                // Video asked for: a video transceiver with its cryptors before the offer is made. In a video call (a restart) the
                // one there is kept, with its cryptors and its counter.
                if let live = core.liveVideo { try core.videoCodecsOnly(live) } else { try core.addVideoTransceiver(pending: true) }
            } else if core.liveVideo != nil {
                // Video dropped: the section of the offer is `port 0`.
                core.stopVideo()
            }
        }
        let constraints = RTCMediaConstraints(
            mandatoryConstraints: iceRestart ? [kRTCMediaConstraintsIceRestart: kRTCMediaConstraintsValueTrue] : nil,
            optionalConstraints: nil
        )
        let offer: RTCSessionDescription = try await onQueueAsync { core, done in
            guard let pc = core.connection else { throw MediaEngineError("no call") }
            pc.offer(for: constraints) { description, error in
                if let description, error == nil {
                    do { try core.noteVideoSsrcs(description.sdp) } catch {
                        done.resume(throwing: error)
                        return
                    }
                    done.resume(returning: description)
                } else {
                    done.resume(throwing: MediaEngineError("the description could not be made"))
                }
            }
        }
        try await onQueueAsync { core, done in
            guard let pc = core.connection else { throw MediaEngineError("no call") }
            pc.setLocalDescription(offer) { error in Self.finish(error, done) }
        }
        return offer.sdp
    }

    func acceptUpdateAnswer(sdp: String, media: CallMediaKind) async throws {
        try Self.requireSections(sdp, media, matching: true)
        try await setRemote(.answer, sdp: sdp)
        try await onQueue { core in
            // A video section the answer rejected is stopped by the stack: its cryptors and its camera go; one accepted is live.
            core.videoSettled()
            try core.requireAllMediaEncrypted()
        }
    }

    /// The other device's offer applied, every section but the call's own audio one stopped (answered rejected), and the answer
    /// made: **not** set as the local description (``commitUpdateAnswer()``).
    func prepareUpdateAnswer(sdp: String, answering: CallMediaKind) async throws -> String {
        // The rules hold whatever the offer's media (the call machine checks it against the signed `media` before this).
        try Self.requireSections(sdp, CallMediaKind.video)
        try await onQueue { core in
            try core.requireStable()
            if answering == .video {
                // Answering with video: the video cryptors exist before the offer's video section is applied (rule 2), on a transceiver
                // made as `addTrack` makes one, so that the offer's section takes it as the call's own answer's does. In a video call
                // (a restart) the one there is kept.
                if let live = core.liveVideo {
                    try core.videoCodecsOnly(live)
                } else {
                    try core.addVideoTransceiver(pending: true, viaAddTrack: true)
                }
            }
        }
        try await setRemote(.offer, sdp: sdp)
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        let answer: RTCSessionDescription = try await onQueueAsync { core, done in
            guard let pc = core.connection else { throw MediaEngineError("no call") }
            try core.keepOnlyTheCallsAudio()
            if answering == .video { try core.adoptOfferedVideo() }
            core.keepOnlyOwnVideo(answering: answering == .video)
            try core.requireAllMediaEncrypted()
            pc.answer(for: constraints) { description, error in
                if let description, error == nil {
                    do { try core.noteVideoSsrcs(description.sdp) } catch {
                        done.resume(throwing: error)
                        return
                    }
                    done.resume(returning: description)
                } else {
                    done.resume(throwing: MediaEngineError("the description could not be made"))
                }
            }
        }
        try await onQueue { core in core.pendingAnswer.update { if !core.closed { $0 = answer } } }
        return answer.sdp
    }

    func commitUpdateAnswer() async throws {
        try await onQueueAsync { core, done in
            guard let pc = core.connection, let answer = core.pendingAnswer.value else { throw MediaEngineError("no answer made") }
            core.pendingAnswer.update { $0 = nil }
            pc.setLocalDescription(answer) { error in Self.finish(error, done) }
        }
        // The answer is the local description: video that was answered is live now, and the camera may run.
        try await onQueue { core in core.videoSettled() }
    }

    /// The local description goes back to the last stable one: an own offer, or another device's offer applied and not answered.
    func rollbackUpdate() async throws {
        let outcome: Result<Void, any Error>
        do {
            try await onQueueAsync { core, done in
                core.pendingAnswer.update { $0 = nil }
                guard let pc = core.connection, pc.signalingState != .stable else {
                    done.resume()
                    return
                }
                pc.setLocalDescription(RTCSessionDescription(type: .rollback, sdp: "")) { error in Self.finish(error, done) }
            }
            outcome = .success(())
        } catch {
            outcome = .failure(error)
        }
        // Whether or not there was an offer to roll back: a video transceiver made for an offer that was never settled goes too.
        try? await onQueue { core in core.videoRolledBack() }
        try outcome.get()
    }

    /// "Sections" (VAULT-MESSAGING §10.10, rule 2) before the SDP reaches the stack: the second lock behind the call machine's.
    /// [matching]: the SDP must also show the media it is signed for (an answer, whose media is known; the other device's offer is
    /// held to that by the call machine, which has its signed `media`).
    private static func requireSections(_ sdp: String, _ media: CallMediaKind, matching: Bool = false) throws {
        do {
            if matching { try CallMedia.requireUpdateMedia(sdp, media: media.rawValue) } else {
                try CallMedia.requireUpdateSections(sdp, media: media.rawValue)
            }
        } catch {
            throw MediaNotEncryptedError("the update's sections")
        }
    }

    private func requireStable() throws {
        guard let pc = connection, pc.signalingState == .stable else { throw MediaEngineError("the call is not in a state to be changed") }
    }

    /// Every live section but the call's own audio one and the video ones (``keepOnlyOwnVideo(answering:)``) is stopped, so that
    /// the answer rejects it; the call's own is the one that carries the frame cryptors (``requireAllMediaEncrypted()`` is the
    /// check after).
    private func keepOnlyTheCallsAudio() throws {
        guard let pc = connection, let mine = senderId else { throw MediaEngineError("no call") }
        for transceiver in pc.transceivers where !transceiver.isStopped && transceiver.mediaType != .video {
            if transceiver.sender.senderId != mine { transceiver.stopInternal() }
        }
    }
}
