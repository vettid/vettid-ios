import Foundation
import Testing
import VettIDCalls
import VettIDCrypto
@preconcurrency import WebRTC
@testable import VettIDCallsWebRTC

/// `call.update` at the engine (VAULT-MESSAGING 0.98.0 §10.10 "Changing a call"): an ICE restart as an offer and as an answer,
/// the rollback of either, and the answer to an offer with a video section. Two real engines on the process's one stack, as
/// in ``LoopbackTests``.
@Suite(.serialized) @MainActor
struct LoopbackUpdateTests {
    private static func ufrag(_ sdp: String) -> String? {
        sdp.components(separatedBy: "\r\n").first { $0.hasPrefix("a=ice-ufrag:") }
    }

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

    @Test func anIceRestartKeepsTheCallAndItsEncryptedMediaGoing() async throws {
        let call = try await connected()
        defer { call.close() }
        let before = try #require(Self.ufrag(call.offer))

        let offer = try await call.a.createUpdateOffer(media: .audio, iceRestart: true)
        #expect(Self.ufrag(offer) != before, "new ICE credentials")
        // The own offer is the local description at once; the other device's answer is made and not set until committed.
        let answer = try await call.b.prepareUpdateAnswer(sdp: offer, answering: .audio)
        #expect(answer.contains("m=audio") && !answer.contains("m=video 9"))
        let pending = try await call.b.core.onQueue { core in core.connection?.signalingState }
        #expect(pending == .haveRemoteOffer)
        try await call.b.commitUpdateAnswer()
        try await call.a.acceptUpdateAnswer(sdp: answer, media: .audio)
        for engine in [call.a, call.b] {
            let state = try await engine.core.onQueue { core in core.connection?.signalingState }
            #expect(state == .stable)
        }

        // The media goes on, under the same keys: packets keep arriving and no cryptor fails.
        let start = try #require(await call.b.diagnostics()).packetsReceived
        let more = await call.wait {
            guard let b = await call.b.diagnostics(), let a = await call.a.diagnostics() else { return false }
            return b.packetsReceived > start + 20 && a.receiveCryptor == .ok && b.receiveCryptor == .ok
        }
        #expect(more, "A \(call.heardA.summary); B \(call.heardB.summary)")
        for heard in [call.heardA, call.heardB] {
            #expect(!heard.states(.receive).contains(.decryptionFailed))
            #expect(!heard.states(.send).contains(.encryptionFailed))
        }
    }

    @Test func aRollbackPutsEitherSideBackAndAnotherUpdateCanFollow() async throws {
        let call = try await connected()
        defer { call.close() }
        // Nothing to roll back: nothing happens.
        try await call.a.rollbackUpdate()

        // An own offer rolled back.
        let offer = try await call.a.createUpdateOffer(media: .audio, iceRestart: true)
        await #expect(throws: MediaEngineError.self) { _ = try await call.a.createUpdateOffer(media: .audio, iceRestart: true) }
        try await call.a.rollbackUpdate()
        // The other device's offer applied, answered, and rolled back before the vault accepted the answer.
        _ = try await call.b.prepareUpdateAnswer(sdp: offer, answering: .audio)
        try await call.b.rollbackUpdate()
        await #expect(throws: MediaEngineError.self) { try await call.b.commitUpdateAnswer() }
        for engine in [call.a, call.b] {
            let state = try await engine.core.onQueue { core in core.connection?.signalingState }
            #expect(state == .stable)
        }

        // The same exchange, whole, after.
        let again = try await call.a.createUpdateOffer(media: .audio, iceRestart: true)
        let answer = try await call.b.prepareUpdateAnswer(sdp: again, answering: .audio)
        try await call.b.commitUpdateAnswer()
        try await call.a.acceptUpdateAnswer(sdp: answer, media: .audio)
        let ok = await call.wait {
            guard let b = await call.b.diagnostics() else { return false }
            return b.receiveCryptor == .ok && b.sendCryptor == .ok
        }
        #expect(ok)
    }

    @Test func aVideoSectionOfAnUpdateOfferIsAnsweredRejectedAndTheAudioKeepsItsCryptors() async throws {
        let call = try await connected()
        defer { call.close() }
        let audioOffer = try await call.a.createUpdateOffer(media: .audio, iceRestart: true)
        let withVideo = Self.addingVideo(to: audioOffer)
        let answer: String
        do {
            answer = try await call.b.prepareUpdateAnswer(sdp: withVideo, answering: .audio)
        } catch is MediaNotEncryptedError {
            // Also a refusal, as for the call's own offer.
            try await call.a.rollbackUpdate()
            return
        }
        try CallMedia.requireUpdateSections(answer, media: "audio")
        let video = answer.components(separatedBy: "\r\n").filter { $0.hasPrefix("m=video") }
        #expect(video.allSatisfy { $0.hasPrefix("m=video 0 ") }, "\(video)")
        let live = try await call.b.core.onQueue { core in
            (core.connection?.transceivers ?? []).filter { !$0.isStopped }.map { $0.sender.senderId == core.senderId }
        }
        #expect(live == [true])
        try await call.b.rollbackUpdate()
        try await call.a.rollbackUpdate()
    }

    /// A callee's own update offer (an ICE restart that it asks for) has Opus alone in its audio section, as the caller's has.
    @Test func aCalleesOwnUpdateOfferHasOpusAlone() async throws {
        let call = try await connected()
        defer { call.close() }
        let offer = try await call.b.createUpdateOffer(media: .audio, iceRestart: true)
        try CallMedia.requireUpdateSections(offer, media: "audio")
        try await call.b.rollbackUpdate()
    }

    /// "Sections": a second audio section or a data channel in an update's offer or answer is refused as not encrypted before the
    /// stack applies it, and the call is as it was.
    @Test func anUpdateWithASecondAudioSectionOrADataChannelIsRefusedBeforeTheStack() async throws {
        let call = try await connected()
        defer { call.close() }
        let offer = try await call.a.createUpdateOffer(media: .audio, iceRestart: true)
        let extras = [
            "m=audio 9 UDP/TLS/RTP/SAVPF 111\r\na=rtpmap:111 opus/48000/2\r\na=mid:1\r\n",
            "m=application 9 UDP/DTLS/SCTP webrtc-datachannel\r\na=mid:1\r\n",
        ]
        for extra in extras {
            let bad = offer + extra
            await #expect(throws: MediaNotEncryptedError.self) { _ = try await call.b.prepareUpdateAnswer(sdp: bad, answering: .audio) }
            await #expect(throws: MediaNotEncryptedError.self) { try await call.a.acceptUpdateAnswer(sdp: bad, media: .audio) }
            let remote = await call.remoteSdp(of: call.b)
            #expect(!remote.contains("webrtc-datachannel") && remote.components(separatedBy: "m=audio").count == 2)
        }
        let state = try await call.b.core.onQueue { core in core.connection?.signalingState }
        #expect(state == .stable)
        try await call.a.rollbackUpdate()
    }

    /// Answering with video never applies an SDP that "Sections" refuses: no video transceiver is left behind either.
    @Test func anOfferThatIsNotSectionsIsRefusedBeforeAnyVideoIsMadeForIt() async throws {
        let call = try await connected()
        defer { call.close() }
        await #expect(throws: MediaNotEncryptedError.self) { _ = try await call.b.prepareUpdateAnswer(sdp: "v=0", answering: .video) }
        let live = try await call.b.core.onQueue { core in (core.connection?.transceivers ?? []).filter { $0.mediaType == .video }.count }
        #expect(live == 0)
    }

    /// A callee's own offer (an ICE restart that it asks for) has Opus alone in its audio section, as the caller's has.
    @Test func aCalleesOwnUpdateOfferHasOpusAlone() async throws {
        let call = try await connected()
        defer { call.close() }
        let offer = try await call.b.createUpdateOffer(media: .audio, iceRestart: true)
        try CallMedia.requireUpdateSections(offer, media: "audio")
        try await call.b.rollbackUpdate()
    }

    /// [sdp] with a VP8 video section after its audio section, in the same bundle and under the audio section's credentials.
    private static func addingVideo(to sdp: String) -> String {
        var lines = sdp.components(separatedBy: "\r\n").filter { !$0.isEmpty }
        lines = lines.map { $0.hasPrefix("a=group:BUNDLE") ? $0 + " 1" : $0 }
        let shared = lines.filter {
            $0.hasPrefix("a=ice-ufrag:") || $0.hasPrefix("a=ice-pwd:") || $0.hasPrefix("a=fingerprint:") || $0.hasPrefix("a=setup:")
        }
        let section = [
            "m=video 9 UDP/TLS/RTP/SAVPF 96", "c=IN IP4 0.0.0.0", "a=rtcp:9 IN IP4 0.0.0.0",
        ] + shared + ["a=mid:1", "a=sendrecv", "a=rtcp-mux", "a=rtpmap:96 VP8/90000"]
        return (lines + section).joined(separator: "\r\n") + "\r\n"
    }
}
