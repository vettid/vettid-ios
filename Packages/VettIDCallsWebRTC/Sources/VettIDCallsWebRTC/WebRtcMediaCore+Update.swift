import Foundation
import VettIDCalls
import VettIDCrypto
@preconcurrency import WebRTC

// Changing a call (VAULT-MESSAGING 0.98.0 §10.10 "Changing a call", C4): an ICE restart, as an offer or as the answer to the other
// device's offer, and the rollback of either. The call's cryptors, keys and suite are not touched: an update is an SDP exchange
// in a call whose keys are set. The checks that no media exists outside the frame encryption are those of the call's own
// offer and answer. This build has audio alone (Opus): video is a later change, and a video section of the other device's
// offer is answered rejected (`port 0`).
extension WebRtcMediaCore {
    /// A new local offer, the local description at once: with [iceRestart] the stack gathers again with new credentials.
    func updateOffer(media: CallMediaKind, iceRestart: Bool) async throws -> String {
        guard media == .audio else { throw MediaEngineError("video is not in this build") }
        try await onQueue { core in try core.requireStable() }
        let constraints = RTCMediaConstraints(
            mandatoryConstraints: iceRestart ? [kRTCMediaConstraintsIceRestart: kRTCMediaConstraintsValueTrue] : nil,
            optionalConstraints: nil
        )
        let offer: RTCSessionDescription = try await onQueueAsync { core, done in
            guard let pc = core.connection else { throw MediaEngineError("no call") }
            pc.offer(for: constraints) { description, error in
                if let description, error == nil {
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
        try Self.requireSections(sdp, media)
        try await setRemote(.answer, sdp: sdp)
        try await onQueue { core in try core.requireAllMediaEncrypted() }
    }

    /// The other device's offer applied, every section but the call's own audio one stopped (answered rejected), and the answer
    /// made: **not** set as the local description (``commitUpdateAnswer()``).
    func prepareUpdateAnswer(sdp: String, answering: CallMediaKind) async throws -> String {
        guard answering == .audio else { throw MediaEngineError("video is not in this build") }
        // The rules hold whatever the offer's media (the call machine checks it against the signed `media` before this).
        try Self.requireSections(sdp, CallMediaKind.video)
        try await onQueue { core in try core.requireStable() }
        try await setRemote(.offer, sdp: sdp)
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        let answer: RTCSessionDescription = try await onQueueAsync { core, done in
            guard let pc = core.connection else { throw MediaEngineError("no call") }
            try core.keepOnlyTheCallsAudio()
            try core.requireAllMediaEncrypted()
            pc.answer(for: constraints) { description, error in
                if let description, error == nil {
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
    }

    /// The local description goes back to the last stable one: an own offer, or another device's offer applied and not answered.
    func rollbackUpdate() async throws {
        try await onQueueAsync { core, done in
            core.pendingAnswer.update { $0 = nil }
            guard let pc = core.connection, pc.signalingState != .stable else {
                done.resume()
                return
            }
            pc.setLocalDescription(RTCSessionDescription(type: .rollback, sdp: "")) { error in Self.finish(error, done) }
        }
    }

    /// "Sections" (VAULT-MESSAGING §10.10, rule 2) before the SDP reaches the stack: the second lock behind the call machine's.
    private static func requireSections(_ sdp: String, _ media: CallMediaKind) throws {
        do { try CallMedia.requireUpdateSections(sdp, media: media.rawValue) } catch {
            throw MediaNotEncryptedError("the update's sections")
        }
    }

    private func requireStable() throws {
        guard let pc = connection, pc.signalingState == .stable else { throw MediaEngineError("the call is not in a state to be changed") }
    }

    /// Every live section but the call's own audio one is stopped, so that the answer rejects it; the call's own is the one
    /// that carries the frame cryptors (``requireAllMediaEncrypted()`` is the check after).
    private func keepOnlyTheCallsAudio() throws {
        guard let pc = connection, let mine = senderId else { throw MediaEngineError("no call") }
        for transceiver in pc.transceivers where !transceiver.isStopped && transceiver.sender.senderId != mine {
            transceiver.stopInternal()
        }
    }
}
