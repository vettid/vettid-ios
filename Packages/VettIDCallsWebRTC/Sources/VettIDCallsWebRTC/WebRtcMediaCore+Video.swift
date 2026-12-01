import Foundation
import VettIDCalls
import VettIDCrypto
@preconcurrency import WebRTC

// Video of a call (VAULT-MESSAGING 0.98.0 §10.10 "Sections", "Video frames", "Nonce uniqueness of video", "Bandwidth", rules 2, 3
// and 5): the video transceiver, its codecs, its cryptors, and the checks that no video exists outside them. All on the stack's
// queue.
extension WebRtcMediaCore {
    /// The video frame cryptors' participant ids, in the same key provider as the audio's: one key per direction, apart from audio's.
    static let sendVideoId = "send-video"
    static let receiveVideoId = "receive-video"
    static let videoTrackId = "video"
    /// The video sender's bitrate cap, direct or relayed (VAULT-MESSAGING "Bandwidth"; chosen; not in the spec): 2 Mbit/s, under the
    /// relay's 3 Mbit/s with the audio, the frame encryption's overhead and the packet headers.
    static let maxVideoBitrate = 2_000_000
    /// The codecs a video section may name (CALLS-PLAN §4; "Sections"): VP8 first, then H.264 (the stack's H.264 is the hardware
    /// codec), and its repair and redundancy formats. VP9, AV1, H.265 and flexfec stay off.
    static let videoCodecs = ["vp8", "h264", "rtx", "red", "ulpfec"]

    // MARK: making the video section

    /// A video transceiver with its track, codec preferences, bitrate cap and cryptors, enabled before any SDP with a video section
    /// is applied or made (rule 2). The call's audio cryptors exist first: the key provider and the suite are theirs. [pending]:
    /// made for an update whose SDP is not settled yet, so that a rollback takes it away again.
    /// [viaAddTrack]: made as `addTrack` makes a sender, which is what lets `setRemoteDescription` give an offer's video section to this
    /// transceiver (the stack gives a section only to a transceiver made that way, as the audio's), so that the cryptors are on the
    /// transceiver that carries the offered section before the offer is applied (rule 2). Used where an offer is to be answered.
    @discardableResult
    func addVideoTransceiver(pending: Bool, viaAddTrack: Bool = false) throws -> RTCRtpTransceiver {
        guard let pc = connection, installed != nil else { throw MediaEngineError("no call to add video to") }
        let factory = WebRtcRuntime.factory()
        let video = feed.makeSource(factory)
        // A track id of its own for each sender, so that a sender made again is told apart from the one before it.
        let track = factory.videoTrack(with: video, trackId: "\(Self.videoTrackId)\(videoGeneration + 1)")
        track.isEnabled = true
        let transceiver: RTCRtpTransceiver
        if viaAddTrack {
            guard pc.add(track, streamIds: [Self.streamId]) != nil,
                  let added = pc.transceivers.first(where: { $0.mediaType == .video && $0.sender.track?.trackId == track.trackId })
            else { throw MediaEngineError("the video transceiver was refused") }
            transceiver = added
        } else {
            let negotiation = RTCRtpTransceiverInit()
            negotiation.direction = .sendRecv
            negotiation.streamIds = [Self.streamId]
            guard let made = pc.addTransceiver(with: track, init: negotiation) else {
                throw MediaEngineError("the video transceiver was refused")
            }
            transceiver = made
        }
        videoTrack = track
        try videoCodecsOnly(transceiver)
        try encryptVideo(transceiver)
        capBitrate(transceiver.sender)
        videoPending = pending
        feed.setPresent(true)
        attachRenderers()
        return transceiver
    }

    /// Offers and answers VP8, H.264, rtx, red and ulpfec alone, in that order, on [transceiver]; set before every offer and
    /// answer that has a video section.
    func videoCodecsOnly(_ transceiver: RTCRtpTransceiver) throws {
        let all = WebRtcRuntime.factory().rtpSenderCapabilities(forKind: kRTCMediaStreamTrackKindVideo).codecs
        let rank = Self.videoCodecs
        let allowed = all.filter { rank.contains($0.name.lowercased()) }
            .sorted { rank.firstIndex(of: $0.name.lowercased()) ?? 0 < rank.firstIndex(of: $1.name.lowercased()) ?? 0 }
        guard allowed.contains(where: { $0.name.lowercased() == "vp8" }) else { throw MediaEngineError("VP8 is not available") }
        // Deprecated setter, as for Opus: the read-back is the check.
        transceiver.codecPreferences = allowed
        let kept = transceiver.codecPreferences
        guard kept.count == allowed.count, kept.allSatisfy({ rank.contains($0.name.lowercased()) }) else {
            throw MediaEngineError("the video codecs could not be limited")
        }
    }

    /// At most 2 Mbit/s on the sender's one encoding.
    func capBitrate(_ sender: RTCRtpSender) {
        let parameters = sender.parameters
        guard let encoding = parameters.encodings.first else { return }
        guard encoding.maxBitrateBps?.intValue != Self.maxVideoBitrate else { return }
        encoding.maxBitrateBps = NSNumber(value: Self.maxVideoBitrate)
        sender.parameters = parameters
    }

    /// The live (not stopped) video transceiver, if there is one.
    var liveVideo: RTCRtpTransceiver? { connection?.transceivers.first { $0.mediaType == .video && !$0.isStopped } }

    // MARK: the cryptors

    /// Frame cryptors on the video sender and receiver of [transceiver], enabled at once, under the participants `send-video` and
    /// `receive-video` of the call's key provider (whose keys come from ``takeKeys``). Never disabled while the section exists.
    func encryptVideo(_ transceiver: RTCRtpTransceiver) throws {
        guard let keys = provider else { throw MediaEngineError("no key provider yet") }
        videoSenderCryptor = nil
        videoReceiverCryptor = nil
        videoSenderId = transceiver.sender.senderId
        videoGeneration += 1
        let sends = videoSendState, receives = videoReceiveState, failed = everFailed, send = emit
        let changed: @Sendable (MediaDirection, CryptorState) -> Void = { direction, state in
            if direction == .send { sends.value = state } else { receives.value = state }
            if direction == .receive, state == .decryptionFailed { failed.value = true }
            send(.videoCryptor(direction, state))
        }
        let sendObserver = CryptorObserver(.send, changed: changed)
        let receiveObserver = CryptorObserver(.receive, changed: changed)
        guard let sender = RTCFrameCryptor(
            factory: WebRtcRuntime.factory(), rtpSender: transceiver.sender, participantId: Self.sendVideoId, algorithm: .aesGcm,
            keyProvider: keys
        ), let receiver = RTCFrameCryptor(
            factory: WebRtcRuntime.factory(), rtpReceiver: transceiver.receiver, participantId: Self.receiveVideoId, algorithm: .aesGcm,
            keyProvider: keys
        ) else { throw MediaEngineError("the video frame encryption could not be made") }
        sender.delegate = sendObserver
        sender.enabled = !faults.sendUnencrypted
        guard sender.enabled || faults.sendUnencrypted else { throw MediaEngineError("the video sender's frame encryption is off") }
        receiver.delegate = receiveObserver
        receiver.enabled = true
        guard receiver.enabled else { throw MediaEngineError("the video receiver's frame encryption is off") }
        videoSendObserver = sendObserver
        videoReceiveObserver = receiveObserver
        videoSenderCryptor = sender
        videoReceiverCryptor = receiver
    }

    /// On the answering side the offer's video section is matched to a transceiver by `setRemoteDescription`: it takes the one this
    /// device made (``addVideoTransceiver(pending:)``, with its cryptors), or the stack makes another. In that case the track and
    /// the cryptors move to it here, after the offer is applied and before the answer is made, so the transceiver in the answer is
    /// always one that carries cryptors. No media can flow in between: the offerer sends only once it has applied the answer, and
    /// this device's own sender has no local description until then. Nothing offered for video: the video this device made is let go.
    func adoptOfferedVideo() throws {
        guard let pc = connection else { throw MediaEngineError("no offer") }
        let mine = pc.transceivers.first { $0.sender.senderId == videoSenderId }
        let offered = pc.transceivers.first { $0.mediaType == .video && !$0.isStopped && Self.mid(of: $0) != nil }
        guard let offered else {
            stopVideo()
            throw MediaEngineError("the offer has no video")
        }
        if offered.sender.senderId == videoSenderId { return }
        videoMoved = true
        offered.sender.track = videoTrack
        var failure: NSError?
        offered.setDirection(.sendRecv, error: &failure)
        guard failure == nil else { throw MediaEngineError("the video track was refused") }
        try videoCodecsOnly(offered)
        try encryptVideo(offered)
        capBitrate(offered.sender)
        mine?.stopInternal()
        attachRenderers()
    }

    // MARK: letting video go

    /// The video transceiver is stopped (the offer that drops video has its section `port 0`) and everything of it goes: the cryptors,
    /// the track, the camera. The key provider and the audio are untouched. Irreversible, like the stack's own stop.
    func stopVideo() {
        liveVideo?.stopInternal()
        forgetVideo()
    }

    /// The cryptors, the track and the camera of a video transceiver that is gone (stopped here or by the stack).
    func forgetVideo() {
        videoSenderCryptor = nil
        videoReceiverCryptor = nil
        videoSendObserver = nil
        videoReceiveObserver = nil
        videoTrack = nil
        videoPending = false
        feed.setLive(false)
        feed.setPresent(false)
        detachRenderers()
    }

    /// The reference to [object] is let go on the main thread, where a view may be deallocated.
    static func releaseOnMain(_ object: AnyObject?) {
        guard let object else { return }
        nonisolated(unsafe) let held = object
        DispatchQueue.main.async { withExtendedLifetime(held) {} }
    }

    /// Both renderers are taken off their tracks (the stack's adapter holds a renderer while it is added) and let go.
    func detachRenderers() {
        if let (track, renderer) = attachedLocal { track.remove(renderer) }
        if let (track, renderer) = attachedRemote { track.remove(renderer) }
        attachedLocal = nil
        attachedRemote = nil
    }

    /// After an SDP exchange settled: whether there is video now. The camera may run only with a live video section, and what the
    /// stack stopped by itself (a rejected section) is let go; a section kept gets its bitrate cap again.
    func videoSettled() {
        videoPending = false
        if let live = liveVideo {
            capBitrate(live.sender)
            feed.setLive(true)
            attachRenderers()
        } else if videoSenderId != nil, videoTrack != nil {
            forgetVideo()
        }
    }

    /// A rollback takes away a video transceiver that was made for the update (the offer that asked for video, or the offer
    /// answered with video): kept, a later offer would have a video section with media "audio".
    func videoRolledBack() {
        if videoPending { stopVideo() }
    }

    // MARK: the checks

    /// One video sender's SSRCs are the ones of its section in the SDP [sdp] as the stack wrote it: a new sender's must differ from
    /// every one video was sent under before in this call (VAULT-MESSAGING "Nonce uniqueness of video"). The same sender continuing
    /// on the reused section is fine, with its cryptor and its counter kept.
    func noteVideoSsrcs(_ sdp: String) throws {
        guard videoSenderId != nil else { return }
        // Test builds only (``MediaFaults/reuseVideoSsrc``): this device says a new sender sends under the first one's SSRCs.
        let found = faults.reuseVideoSsrc && ssrcGeneration != nil && ssrcGeneration != videoGeneration
            ? videoSsrcsEver : Self.videoSsrcs(in: sdp)
        guard !found.isEmpty else { return }
        if ssrcGeneration != videoGeneration {
            guard videoSsrcsEver.isDisjoint(with: found) else { throw MediaNotEncryptedError("a new video sender under an earlier SSRC") }
            ssrcGeneration = videoGeneration
        }
        videoSsrcsEver.formUnion(found)
    }

    /// The SSRCs announced in the video section of [sdp] (empty for none, or a section that is rejected).
    static func videoSsrcs(in sdp: String) -> Set<UInt32> {
        var inVideo = false
        var open = false
        var found = Set<UInt32>()
        for line in sdp.split(whereSeparator: \.isNewline) {
            if line.hasPrefix("m=") {
                inVideo = line.hasPrefix("m=video ")
                open = inVideo && !line.hasPrefix("m=video 0 ")
            } else if inVideo, open, line.hasPrefix("a=ssrc:") {
                let token = line.dropFirst("a=ssrc:".count).prefix { $0 != " " }
                if let ssrc = UInt32(token) { found.insert(ssrc) }
            }
        }
        return found
    }

    /// The video transceivers the stack made for the other side's offer (not ours) are stopped, so that the answer rejects them
    /// (`port 0`), and ours too when the answer carries no video: the video media the call has is what is answered.
    func keepOnlyOwnVideo(answering video: Bool) {
        guard let pc = connection else { return }
        for transceiver in pc.transceivers where transceiver.mediaType == .video && !transceiver.isStopped {
            if !video || transceiver.sender.senderId != videoSenderId { transceiver.stopInternal() }
        }
        if !video, videoSenderId != nil { forgetVideo() }
    }

    // MARK: pictures

    /// This device's picture and the other device's are drawn on the surfaces the screens gave (``WebRtcMediaEngine/setVideoSurface``),
    /// as soon as there is video to draw and again to each new video section.
    func attachRenderers() {
        if let (track, renderer) = attachedLocal, track !== videoTrack || renderer !== localRenderer {
            track.remove(renderer)
            attachedLocal = nil
        }
        if let (track, renderer) = attachedRemote, track !== remoteVideoTrack || renderer !== remoteRenderer {
            track.remove(renderer)
            attachedRemote = nil
        }
        if attachedLocal == nil, let track = videoTrack, let renderer = localRenderer {
            track.add(renderer)
            attachedLocal = (track, renderer)
        }
        if attachedRemote == nil, let track = remoteVideoTrack, let renderer = remoteRenderer {
            track.add(renderer)
            attachedRemote = (track, renderer)
        }
    }

    private var remoteVideoTrack: RTCVideoTrack? { liveVideo?.receiver.track as? RTCVideoTrack }
}
