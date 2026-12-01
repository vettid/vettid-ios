import Foundation
import Testing
import VettIDCrypto
@testable import VettIDCallsWebRTC

/// The codec list of a rejected video section in the SDP this device sends.
struct RejectedVideoSdpTests {
    private static let audio = "v=0\r\nm=audio 9 UDP/TLS/RTP/SAVPF 111\r\na=rtpmap:111 opus/48000/2\r\n"
    private static let stopped = "m=video 0 UDP/TLS/RTP/SAVPF 96 97 98 99 100 101 103 104 35 36 109 114\r\n"
        + "a=mid:1\r\na=inactive\r\n"
        + "a=rtpmap:96 H264/90000\r\na=rtcp-fb:96 nack\r\na=fmtp:96 packetization-mode=1\r\n"
        + "a=rtpmap:97 rtx/90000\r\na=fmtp:97 apt=96\r\n"
        + "a=rtpmap:98 VP9/90000\r\na=fmtp:98 profile-id=0\r\na=rtpmap:99 rtx/90000\r\na=fmtp:99 apt=98\r\n"
        + "a=rtpmap:100 VP8/90000\r\na=rtpmap:101 rtx/90000\r\na=fmtp:101 apt=100\r\n"
        + "a=rtpmap:103 VP9/90000\r\na=rtpmap:104 rtx/90000\r\na=fmtp:104 apt=103\r\n"
        + "a=rtpmap:35 AV1/90000\r\na=rtpmap:36 rtx/90000\r\na=fmtp:36 apt=35\r\n"
        + "a=rtpmap:109 red/90000\r\na=rtpmap:114 rtx/90000\r\na=fmtp:114 apt=109\r\n"

    @Test func aRejectedSectionKeepsOnlyTheAllowedCodecsAndTheirRepairFormats() throws {
        let sdp = Self.audio + Self.stopped
        // As the stack wrote it, "Sections" refuses it (VP9 and AV1 are named in a rejected section).
        #expect(throws: CryptoError.self) { try CallMedia.requireUpdateSections(sdp, media: "audio") }
        let trimmed = RejectedVideoSdp.trimmed(sdp)
        try CallMedia.requireUpdateSections(trimmed, media: "audio")
        #expect(trimmed.contains("m=video 0 UDP/TLS/RTP/SAVPF 96 97 100 101 109 114\r\n"))
        #expect(!trimmed.contains("VP9") && !trimmed.contains("AV1") && !trimmed.contains("apt=98") && !trimmed.contains("apt=35"))
        // What stays about a kept payload type is untouched, and so is everything else.
        #expect(trimmed.contains("a=rtcp-fb:96 nack\r\n") && trimmed.contains("a=fmtp:96 packetization-mode=1\r\n"))
        #expect(trimmed.hasPrefix(Self.audio) && trimmed.contains("a=mid:1\r\na=inactive\r\n"))
    }

    /// No allowed codec is left: the form the stack writes for a section it rejects at once, nothing about any codec.
    @Test func aRejectedSectionWithNoAllowedCodecIsSentAsPortZeroWithNoCodecAtAll() throws {
        let only = Self.audio + "m=video 0 UDP/TLS/RTP/SAVPF 98 99\r\na=mid:1\r\na=inactive\r\n"
            + "a=rtpmap:98 VP9/90000\r\na=rtcp-fb:98 nack\r\na=rtpmap:99 rtx/90000\r\na=fmtp:99 apt=98\r\n"
        let trimmed = RejectedVideoSdp.trimmed(only)
        #expect(trimmed == Self.audio + "m=video 0 UDP/TLS/RTP/SAVPF 0\r\na=mid:1\r\na=inactive\r\n")
        try CallMedia.requireUpdateSections(trimmed, media: "audio")
    }

    /// A section with exactly one payload type, and that one not allowed, is trimmed as well (the list had to have two to be looked at).
    @Test func aRejectedSectionWithExactlyOneDisallowedCodecIsTrimmedToo() throws {
        let one = Self.audio + "m=video 0 UDP/TLS/RTP/SAVPF 98\r\na=mid:1\r\na=inactive\r\n"
            + "a=rtpmap:98 VP9/90000\r\na=fmtp:98 profile-id=0\r\n"
        #expect(throws: CryptoError.self) { try CallMedia.requireUpdateSections(one, media: "audio") }
        let trimmed = RejectedVideoSdp.trimmed(one)
        #expect(trimmed == Self.audio + "m=video 0 UDP/TLS/RTP/SAVPF 0\r\na=mid:1\r\na=inactive\r\n")
        try CallMedia.requireUpdateSections(trimmed, media: "audio")
        // One allowed codec stays as it is.
        let kept = Self.audio + "m=video 0 UDP/TLS/RTP/SAVPF 100\r\na=mid:1\r\na=rtpmap:100 VP8/90000\r\n"
        #expect(RejectedVideoSdp.trimmed(kept) == kept)
    }

    @Test func anOpenSectionAnAudioOnlySdpAndASectionRejectedAtOnceAreLeftAsTheyAre() {
        let open = Self.audio + "m=video 9 UDP/TLS/RTP/SAVPF 98\r\na=rtpmap:98 VP9/90000\r\n"
        #expect(RejectedVideoSdp.trimmed(open) == open)
        #expect(RejectedVideoSdp.trimmed(Self.audio) == Self.audio)
        let atOnce = Self.audio + "m=video 0 UDP/TLS/RTP/SAVPF 0\r\na=inactive\r\n"
        #expect(RejectedVideoSdp.trimmed(atOnce) == atOnce)
        // Line feeds alone.
        let plain = (Self.audio + Self.stopped).replacingOccurrences(of: "\r\n", with: "\n")
        #expect(RejectedVideoSdp.trimmed(plain).contains("m=video 0 UDP/TLS/RTP/SAVPF 96 97 100 101 109 114\n"))
    }
}
