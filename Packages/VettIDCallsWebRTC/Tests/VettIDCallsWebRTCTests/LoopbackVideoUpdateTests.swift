import Foundation
import Testing
import VettIDCalls
import VettIDCrypto
@preconcurrency import WebRTC
@testable import VettIDCallsWebRTC

/// (C4, VAULT-MESSAGING 0.98.0 §10.10 "Media in an update", "Sections", "Nonce uniqueness of video") Video added to a voice call by
/// `call.update`, dropped, and added again; and the rollback of an update that asked for it.
@Suite(.serialized) @MainActor
struct LoopbackVideoUpdateTests {
    private func connected() async throws -> LoopbackCall {
        let call = try LoopbackCall()
        try await call.connect(suiteA: .aes128Gcm, suiteB: .aes128Gcm, kCaller: randomKey(), kCallee: randomKey())
        let flowing = await call.wait {
            guard let a = await call.a.diagnostics(), let b = await call.b.diagnostics() else { return false }
            return a.packetsReceived > 20 && b.packetsReceived > 20
        }
        #expect(flowing)
        return call
    }

    /// One whole update: [from] offers [media], [to] answers [answering], both applied.
    private func exchange(
        _ from: WebRtcMediaEngine, _ to: WebRtcMediaEngine, media: CallMediaKind, answering: CallMediaKind, restart: Bool = false
    ) async throws -> (offer: String, answer: String) {
        let offer = try await from.createUpdateOffer(media: media, iceRestart: restart)
        let answer = try await to.prepareUpdateAnswer(sdp: offer, answering: answering)
        try await to.commitUpdateAnswer()
        try await from.acceptUpdateAnswer(sdp: answer, media: answering)
        for engine in [from, to] {
            let state = try await engine.core.onQueue { core in core.connection?.signalingState }
            #expect(state == .stable)
        }
        return (offer, answer)
    }

    static func firstLines(_ sdp: String) -> String {
        sdp.components(separatedBy: "\r\n").filter { $0.hasPrefix("m=") || $0.hasPrefix("a=mid") || $0.hasPrefix("a=ssrc-group") }
            .joined(separator: " | ")
    }

    private func liveVideoCount(_ engine: WebRtcMediaEngine) async throws -> Int {
        try await engine.core.onQueue { core in
            (core.connection?.transceivers ?? []).filter { $0.mediaType == .video && !$0.isStopped }.count
        }
    }

    private func videoFlowing(_ call: LoopbackCall, since: (Int64, Int64) = (0, 0)) async -> Bool {
        await call.wait {
            guard let a = await call.a.diagnostics(), let b = await call.b.diagnostics() else { return false }
            return a.videoPacketsReceived > since.0 + 10 && b.videoPacketsReceived > since.1 + 10
        }
    }

    /// "Turn on video" in a call, and again after video was dropped: the offer's video section takes the transceiver made for it on the
    /// answering side, as the call's own answer's does, so its cryptors are in place before the offer is applied and nothing moves after.
    @Test func theAnsweringSideOfAnUpdateTakesTheTransceiverMadeForTheOffersVideoSection() async throws {
        let call = try await connected()
        defer { call.close() }
        func moved(_ engine: WebRtcMediaEngine) async throws -> Bool { try await engine.core.onQueue { $0.videoMoved } }
        _ = try await exchange(call.a, call.b, media: .video, answering: .video)
        #expect(try await !moved(call.b), "video turned on in a voice call")
        _ = try await exchange(call.a, call.b, media: .audio, answering: .audio)
        _ = try await exchange(call.a, call.b, media: .video, answering: .video)
        #expect(try await !moved(call.b), "video turned on again after it was dropped (the section the stack recycles)")
        _ = try await exchange(call.b, call.a, media: .audio, answering: .audio)
        _ = try await exchange(call.b, call.a, media: .video, answering: .video)
        #expect(try await !moved(call.a), "the other way round")
        #expect(await videoFlowing(call))
    }

    // swiftlint:disable:next function_body_length
    @Test func videoAddedDroppedAndAddedAgainTakesTheSameSlotWithANewMidAndSsrcAndTheAudioNeverStops() async throws {
        let call = try await connected()
        defer { call.close() }
        let seenA = FrameSink(), seenB = FrameSink()
        call.a.setVideoSurface(seenA, side: .remote)
        call.b.setVideoSurface(seenB, side: .remote)

        // Added: the offer has the video section second, with the allowed codecs, and passes "Sections" for video.
        let first = try await exchange(call.a, call.b, media: .video, answering: .video)
        for sdp in [first.offer, first.answer] {
            let sections = LoopbackVideoTests.sections(sdp)
            #expect(sections.map(\.kind) == ["audio", "video"] && sections[1].port != "0")
            try CallMedia.requireUpdateSections(sdp, media: "video")
            let names = LoopbackVideoTests.codecs(LoopbackVideoTests.videoBlock(sdp))
            #expect(Set(names).isSubset(of: ["vp8", "h264", "rtx", "red", "ulpfec"]) && names.first == "vp8")
        }
        let firstMid = LoopbackVideoTests.sections(first.offer)[1].mid
        let firstSsrcs = WebRtcMediaCore.videoSsrcs(in: first.offer)
        #expect(!firstSsrcs.isEmpty)
        call.a.setCamera(true)
        call.b.setCamera(true)
        #expect(await videoFlowing(call))
        #expect(await call.wait { seenA.lastLuma > 150 && seenB.lastLuma > 150 }, "\(seenA.lastLuma) \(seenB.lastLuma)")
        for engine in [call.a, call.b] {
            let reading = try #require(await engine.diagnostics())
            #expect(reading.videoSendCryptor == .ok && reading.videoReceiveCryptor == .ok && reading.inboundVideoStreams == 1)
        }

        // Dropped: the offer's video section is `port 0`, and the answer's. Everything of the video goes; the audio does not.
        let drop = try await exchange(call.a, call.b, media: .audio, answering: .audio)
        for sdp in [drop.offer, drop.answer] {
            let sections = LoopbackVideoTests.sections(sdp)
            #expect(sections.map(\.kind) == ["audio", "video"] && sections[1].port == "0", "\(sections)")
            try CallMedia.requireUpdateSections(sdp, media: "audio")
        }
        for engine in [call.a, call.b] {
            #expect(try await liveVideoCount(engine) == 0)
            let gone = try await engine.core.onQueue {
                $0.videoSenderCryptor == nil && $0.videoReceiverCryptor == nil && $0.videoTrack == nil
            }
            #expect(gone)
        }
        #expect(await call.wait { !call.cameraA.running && !call.cameraB.running }, "both cameras are off")
        let audio = try #require(await call.b.diagnostics()).packetsReceived
        let still = await call.wait { (await call.b.diagnostics())?.packetsReceived ?? 0 > audio + 20 }
        #expect(still, "the audio goes on")
        // An ICE restart of the voice call keeps the rejected section rejected.
        let restart = try await exchange(call.b, call.a, media: .audio, answering: .audio, restart: true)
        #expect(LoopbackVideoTests.sections(restart.offer).last?.port == "0")
        // Opus alone in a callee's own offer, and only allowed codecs in the rejected section the stack made again.
        try CallMedia.requireUpdateSections(restart.offer, media: "audio")

        // Added again: the same position (second), a new mid, a new SSRC, new cryptors on a new sender.
        let again = try await exchange(call.a, call.b, media: .video, answering: .video)
        let sections = LoopbackVideoTests.sections(again.offer)
        #expect(sections.map(\.kind) == ["audio", "video"] && sections[1].port != "0")
        #expect(sections[1].mid != firstMid, "a new mid: \(firstMid) then \(sections[1].mid)")
        let newSsrcs = WebRtcMediaCore.videoSsrcs(in: again.offer)
        #expect(!newSsrcs.isEmpty && newSsrcs.isDisjoint(with: firstSsrcs), "\(firstSsrcs) then \(newSsrcs)")
        try CallMedia.requireUpdateSections(again.offer, media: "video")
        // The 2 Mbit/s cap is on the sender made again, on both sides, as after the first negotiation.
        for engine in [call.a, call.b] {
            let limit = try await engine.core.onQueue { core in
                core.liveVideo?.sender.parameters.encodings.map { $0.maxBitrateBps?.intValue }
            }
            #expect(limit == [2_000_000])
        }
        call.a.setCamera(true)
        call.b.setCamera(true)
        let readA = try #require(await call.a.diagnostics()).videoPacketsReceived
        let readB = try #require(await call.b.diagnostics()).videoPacketsReceived
        #expect(await videoFlowing(call, since: (readA, readB)))
        #expect(await call.wait { seenA.lastLuma > 150 })
        for engine in [call.a, call.b] {
            let reading = try #require(await engine.diagnostics())
            #expect(reading.videoSendCryptor == .ok && reading.videoReceiveCryptor == .ok)
        }
        for heard in [call.heardA, call.heardB] {
            #expect(!heard.events.contains { if case .videoCryptor(_, .decryptionFailed) = $0 { true } else { false } })
        }
    }

    @Test func aVideoOfferAnsweredWithAudioLeavesTheCallAsItWasWithNoVideoTransceiverLeft() async throws {
        let call = try await connected()
        defer { call.close() }
        let result = try await exchange(call.a, call.b, media: .video, answering: .audio)
        #expect(LoopbackVideoTests.sections(result.answer).last?.port == "0")
        for engine in [call.a, call.b] {
            #expect(try await liveVideoCount(engine) == 0)
            #expect(try await engine.core.onQueue { $0.videoTrack == nil && $0.videoSenderCryptor == nil && !$0.videoPending })
        }
        #expect(call.cameraA.positions.isEmpty && call.cameraB.positions.isEmpty, "no camera started")
        // Video can still be asked for again.
        _ = try await exchange(call.b, call.a, media: .video, answering: .video)
        let live = (try await liveVideoCount(call.a), try await liveVideoCount(call.b))
        #expect(live == (1, 1))
    }

    @Test func aRollbackTakesTheVideoTransceiverOfTheUpdateAwayAndALaterOfferHasNoVideoSection() async throws {
        let call = try await connected()
        defer { call.close() }
        // Own offer asking for video, rolled back.
        let offer = try await call.a.createUpdateOffer(media: .video, iceRestart: false)
        #expect(offer.contains("m=video 9"))
        try await call.a.rollbackUpdate()
        #expect(try await liveVideoCount(call.a) == 0)
        #expect(try await call.a.core.onQueue { $0.videoSenderCryptor == nil && $0.videoTrack == nil })
        let plain = try await call.a.createUpdateOffer(media: .audio, iceRestart: true)
        #expect(!plain.contains("m=video"), "no video section for an audio update")
        try await call.a.rollbackUpdate()
        // The other device's offer answered with video, and rolled back before the vault accepted it.
        let wanted = try await call.b.createUpdateOffer(media: .video, iceRestart: false)
        _ = try await call.a.prepareUpdateAnswer(sdp: wanted, answering: .video)
        #expect(try await liveVideoCount(call.a) == 1)
        try await call.a.rollbackUpdate()
        #expect(try await liveVideoCount(call.a) == 0)
        try await call.b.rollbackUpdate()
        // And the call can still be changed.
        let again = try await exchange(call.a, call.b, media: .video, answering: .video)
        #expect(again.answer.contains("m=video 9"))
    }

    @Test func aVideoSectionAnsweredWithAudioByTheAnswererRejectsItAndAnAudioOfferNeverGetsVideoBack() async throws {
        let call = try await connected()
        defer { call.close() }
        // An audio update offer is answered by the answerer as it is: nothing video appears.
        let result = try await exchange(call.a, call.b, media: .audio, answering: .audio, restart: true)
        #expect(!result.answer.contains("m=video"))
        // A device that makes an audio update (media audio) with video live drops it; the video one asked "answer audio" to a video offer
        // with video live (the table's last row) drops it too.
        _ = try await exchange(call.a, call.b, media: .video, answering: .video)
        let offer = try await call.a.createUpdateOffer(media: .video, iceRestart: true)
        let answer = try await call.b.prepareUpdateAnswer(sdp: offer, answering: .audio)
        #expect(LoopbackVideoTests.sections(answer).last?.port == "0")
        try await call.b.commitUpdateAnswer()
        try await call.a.acceptUpdateAnswer(sdp: answer, media: .audio)
        let live = (try await liveVideoCount(call.a), try await liveVideoCount(call.b))
        #expect(live == (0, 0))
    }

    // MARK: the SSRC check

    /// The sender made again on the same side after a drop: the stack may give it the old sender's id, so the check goes by the sender
    /// made, not its id. With the test fault the new sender says it sends under the old SSRCs: the update fails as not encrypted
    /// (the machine ends such a call with `call.end{failed}`).
    @Test func aVideoSenderMadeAgainUnderTheOldSsrcsEndsTheCall() async throws {
        let call = try LoopbackCall(callerFaults: MediaFaults(reuseVideoSsrc: true))
        defer { call.close() }
        try await call.connect(suiteA: .aes128Gcm, suiteB: .aes128Gcm, kCaller: randomKey(), kCallee: randomKey())
        _ = try await exchange(call.a, call.b, media: .video, answering: .video)
        _ = try await exchange(call.a, call.b, media: .audio, answering: .audio)
        await #expect(throws: MediaNotEncryptedError.self) { _ = try await call.a.createUpdateOffer(media: .video, iceRestart: false) }
    }

    /// "A newly created video sender's SSRC differs from every SSRC video was earlier sent under in this call"; the same sender
    /// continuing is fine.
    @Test func aNewVideoSenderUnderAnEarlierSsrcIsRefusedAndTheSameSenderContinuingIsNot() throws {
        let core = WebRtcMediaCore(config: MediaConfig(), switches: LiveLoggingSwitches(), camera: SyntheticCamera()) { _ in }
        func sdp(_ ssrcs: [UInt32], port: String = "9") -> String {
            "v=0\r\nm=audio 9 X 111\r\na=ssrc:77 cname:a\r\nm=video \(port) X 96\r\n"
                + ssrcs.map { "a=ssrc:\($0) cname:v\r\n" }.joined() + "a=ssrc-group:FID 1 2\r\n"
        }
        #expect(WebRtcMediaCore.videoSsrcs(in: sdp([1, 2])) == [1, 2], "the audio's SSRC is not video's")
        #expect(WebRtcMediaCore.videoSsrcs(in: sdp([1, 2], port: "0")).isEmpty, "a rejected section has none")
        core.videoSenderId = "video0"
        core.videoGeneration = 1
        try core.noteVideoSsrcs(sdp([1, 2]))
        try core.noteVideoSsrcs(sdp([1, 2])) // the same sender, again: fine
        try core.noteVideoSsrcs(sdp([1, 2]).replacingOccurrences(of: "X 96", with: "X 96 97"))
        core.videoGeneration = 2 // a sender made again, under the same id
        #expect(throws: MediaNotEncryptedError.self) { try core.noteVideoSsrcs(sdp([2, 3])) }
        #expect(throws: MediaNotEncryptedError.self) { try core.noteVideoSsrcs(sdp([1])) }
        try core.noteVideoSsrcs(sdp([3, 4]))
        try core.noteVideoSsrcs(sdp([3, 4]))
        core.videoGeneration = 3
        #expect(throws: MediaNotEncryptedError.self) { try core.noteVideoSsrcs(sdp([4, 5])) }
        // No section, no check.
        try core.noteVideoSsrcs("v=0\r\nm=audio 9 X 111\r\n")
    }
}
