import Foundation

// The bytes are UTF-8 split of a `String` at ASCII bytes, so `String(decoding:)` loses nothing here.
// swiftlint:disable optional_data_string_conversion

/// From `k_call` to the keys that encrypt a call's media frames (CALLS-PLAN §12).
///
/// The caller lists the ``MediaSuite``s it can use in its SDP offer, the preferred one first; the answerer names the
/// one it chose in its SDP answer (``sdpWithOffer(_:offered:)``, ``sdpWithChoice(_:chosen:)``); the vaults pass the SDP
/// through unchanged. The SDP is not signed, so the choice and the caller's list are bound into the key derivation
/// instead: two devices that do not agree on both derive different keys, and no media plays. Someone who changes the
/// attribute on the way can therefore end a call but cannot move it to a weaker suite.
///
/// Each direction has its own key (``directionKey(kCall:negotiated:direction:callId:)``), so that the frame cipher's
/// nonce, which holds no randomness, can never repeat under one key across the two senders. Mirrors vettid-android
/// `CallMedia`.
public enum CallMedia {
    /// Session-level SDP attribute of an offer: the caller's suites, decimal, separated by one space.
    public static let attrOffered = "vettid-media-suites"
    /// Session-level SDP attribute of an answer: the one suite the answerer chose.
    public static let attrChosen = "vettid-media-suite"
    /// Frames the calling device sends.
    public static let directionCaller = "caller"
    /// Frames the answering device sends.
    public static let directionCallee = "callee"
    /// A direction key: the key material given to the frame cryptor. 32 bytes for every suite.
    public static let directionKeySize = 32
    public static let maxSuites = 8
    private static let maxSuite = 65535
    private static let rtpmap = "a=rtpmap:"
    /// `m=<media> <port> <proto> <fmt>`: at least one format.
    private static let mLineMin = 4

    /// What the two devices agreed: [chosen] is one of [offered], the caller's list exactly as it was sent (numbers
    /// this build does not know included: they are part of what the keys are bound to).
    public struct Negotiated: Equatable, Sendable {
        public let chosen: MediaSuite
        public let offered: [Int]

        public init(chosen: MediaSuite, offered: [Int]) throws {
            guard CallMedia.validList(offered), offered.contains(chosen.id) else {
                throw CryptoError.suite("media suite not offered")
            }
            self.chosen = chosen
            self.offered = offered
        }
    }

    static func validList(_ l: [Int]) -> Bool {
        (1...maxSuites).contains(l.count) && l.allSatisfy { (1...maxSuite).contains($0) } && Set(l).count == l.count
    }

    /// `HKDF-SHA-256(ikm = k_call, salt = the suite's media label, info = chosen || 0x00 || offered || 0x00 ||
    /// direction || 0x00 || call_id, L = 32)`: `chosen` in decimal, `offered` as decimal numbers joined by one space,
    /// [direction] ``directionCaller`` or ``directionCallee`` (who sends the frames). All ASCII.
    public static func directionKey(kCall: [UInt8], negotiated n: Negotiated, direction: String, callId: String) throws -> [UInt8] {
        try derive(kCall, n, direction, callId, salt: n.chosen.mediaLabel)
    }

    /// `k_dir_video`: ``directionKey(kCall:negotiated:direction:callId:)`` with the suite's video label as the salt and
    /// everything else the same (VAULT-MESSAGING §10.10 "Video frames"). The frame key is made from it as audio's is
    /// (``CallFrames/frameKey(_:suite:)``).
    public static func videoDirectionKey(kCall: [UInt8], negotiated n: Negotiated, direction: String, callId: String) throws -> [UInt8] {
        try derive(kCall, n, direction, callId, salt: n.chosen.videoMediaLabel)
    }

    private static func derive(_ kCall: [UInt8], _ n: Negotiated, _ direction: String, _ callId: String, salt: String) throws -> [UInt8] {
        guard kCall.count == CallWire.keySize else { throw CryptoError.key("k_call size") }
        guard direction == directionCaller || direction == directionCallee else { throw CryptoError.key("direction") }
        guard !callId.isEmpty else { throw CryptoError.key("call id") }
        let offered = n.offered.map(String.init).joined(separator: " ")
        let info = Array("\(n.chosen.id)\u{0}\(offered)\u{0}\(direction)\u{0}\(callId)".utf8)
        return try Hkdf.derive(ikm: kCall, salt: Array(salt.utf8), info: info, length: directionKeySize)
    }

    /// The list a caller sends: [supported] in the registry's order of preference.
    public static func offerOf(_ supported: [MediaSuite]) throws -> [Int] {
        let list = MediaSuite.ordered(supported).map(\.id)
        guard !list.isEmpty else { throw CryptoError.suite("no media suite") }
        return list
    }

    /// The answerer's choice: the first of the caller's suites, in the caller's order, that the answerer supports.
    /// Numbers the answerer does not know are skipped. None in common: no call.
    public static func choose(offered: [Int], supported: [MediaSuite]) throws -> Negotiated {
        guard validList(offered) else { throw CryptoError.suite("media suites") }
        guard let chosen = offered.lazy.compactMap({ id in MediaSuite.byId(id).flatMap { supported.contains($0) ? $0 : nil } }).first
        else { throw CryptoError.suite("no common media suite") }
        return try Negotiated(chosen: chosen, offered: offered)
    }

    /// [sdp] with the caller's suite list as a session-level attribute.
    public static func sdpWithOffer(_ sdp: String, offered: [Int]) throws -> String {
        guard validList(offered) else { throw CryptoError.suite("media suites") }
        return withAttribute(sdp, attrOffered, offered.map(String.init).joined(separator: " "))
    }

    /// [sdp] with the answerer's choice as a session-level attribute.
    public static func sdpWithChoice(_ sdp: String, chosen: MediaSuite) -> String {
        withAttribute(sdp, attrChosen, String(chosen.id))
    }

    /// The caller's list in an SDP offer. Missing, repeated or malformed: no call.
    public static func offeredIn(_ sdp: String) throws -> [Int] {
        let list = try attribute(sdp, attrOffered).split(separator: " ", omittingEmptySubsequences: false).map { try number(String($0)) }
        guard validList(list) else { throw CryptoError.suite("media suites") }
        return list
    }

    /// The answerer's choice in an SDP answer, as the caller reads it: it must be a suite the caller [offered] (its own
    /// list, as it sent it, never one read back from anywhere) and one this build knows.
    public static func chosenIn(_ sdp: String, offered: [Int]) throws -> Negotiated {
        let id = try number(attribute(sdp, attrChosen))
        guard offered.contains(id) else { throw CryptoError.suite("media suite not offered") }
        guard let suite = MediaSuite.byId(id) else { throw CryptoError.suite("unknown media suite") }
        return try Negotiated(chosen: suite, offered: offered)
    }

    /// [sdp] without either attribute: what a device hands to its media stack.
    public static func sdpWithout(_ sdp: String) -> String {
        lines(sdp).filter { !starts($0, "a=\(attrOffered):") && !starts($0, "a=\(attrChosen):") }.joined(separator: eol(sdp))
    }

    /// [sdp] without its `a=ssrc:` and `a=ssrc-group:` lines: what a device hands to its media stack as the **other
    /// side's** description. A receiver that is told an SSRC gets its frame decryption for that one stream only, and
    /// the stack then plays RTP that arrives on any other SSRC of the section through a default stream with no frame
    /// decryption at all. Told none, the receiver's frame decryption is the section's default and covers the first
    /// and every later stream.
    public static func sdpWithoutSsrc(_ sdp: String) -> String {
        lines(sdp).filter { !starts($0, "a=ssrc:") && !starts($0, "a=ssrc-group:") }.joined(separator: eol(sdp))
    }

    /// The only shape of SDP a VettID device makes or takes today: **exactly one media section, audio, Opus alone**. A
    /// device prepares frame encryption for one audio section before it applies the other side's SDP; any further
    /// section (a second audio section, video, a data channel) would be media that no frame cryptor covers, so an offer
    /// or an answer with one is refused before it reaches the media stack.
    public static func requireOneOpusAudioSection(_ sdp: String) throws {
        let all = lines(sdp)
        // (An audio call too: a session-level one-way direction would make its one section one-way.)
        if let first = all.firstIndex(where: { starts($0, "m=") }), all[..<first].contains(where: oneWayDirection) {
            throw CryptoError.protocolViolation("sdp: one-way media")
        }
        if all.contains(where: bundleOnly) { throw CryptoError.protocolViolation("sdp: bundle-only") }
        let media = all.filter { starts($0, "m=") }
        guard media.count == 1 else { throw CryptoError.protocolViolation("sdp: \(media.count) media sections") }
        let parts = media[0].dropFirst(2).split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= mLineMin, parts[0] == "audio" else { throw CryptoError.protocolViolation("sdp: not one audio section") }
        let payloads = parts.dropFirst(mLineMin - 1)
        var opus = Set<String>()
        for l in all where starts(l, rtpmap) {
            let kv = l.dropFirst(rtpmap.count).split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false)
            let codec = kv.count > 1 ? String(kv[1]) : ""
            if codec.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false).first?.lowercased() == "opus" {
                opus.insert(String(kv[0]))
            }
        }
        guard payloads.allSatisfy({ opus.contains($0) }) else { throw CryptoError.protocolViolation("sdp: a codec other than Opus") }
    }

    /// (VAULT-MESSAGING 0.98.0 §10.10 "Sections" and "Changing a call", rule 2) What an update's SDP may hold, checked before
    /// it reaches the media stack: `m=audio` first with every payload type Opus; at most one video section, second, with every
    /// payload type VP8, H264, rtx, red or ulpfec (a rejected section, port 0, is exempt: chosen; not in the spec);
    /// no `a=simulcast` or `a=rid`; no other section (a data channel included). With [media] `audio` a video section must
    /// have port 0. Throws ``CryptoError/protocolViolation(_:)``.
    public static func requireUpdateSections(_ sdp: String, media: String) throws {
        guard media == "audio" || media == "video" else { throw CryptoError.protocolViolation("sdp: media") }
        let sections = try updateSections(sdp)
        guard (1...2).contains(sections.count), sections[0].kind == "audio" else {
            throw CryptoError.protocolViolation("sdp: \(sections.count) media sections")
        }
        guard sections[0].allPayloads(in: ["opus"]) else { throw CryptoError.protocolViolation("sdp: a codec other than Opus") }
        guard sections.count == 2 else { return }
        let video = sections[1]
        guard video.kind == "video" else { throw CryptoError.protocolViolation("sdp: a second section that is not video") }
        // A rejected section (port 0): every payload type that has an rtpmap must still be an allowed codec, and one with no rtpmap
        // is accepted (chosen; not in the spec: libwebrtc itself answers a video section it rejects as `m=video 0 ... 0` with no
        // rtpmap). An open section needs an allowed rtpmap for every payload type.
        let rejected = video.port == "0"
        guard media == "video" || rejected else { throw CryptoError.protocolViolation("sdp: video in an audio update") }
        guard video.allPayloads(in: ["vp8", "h264", "rtx", "red", "ulpfec"], unlisted: rejected) else {
            throw CryptoError.protocolViolation("sdp: a video codec that is not allowed")
        }
        // One-way video is not in C4 (owner decision a, Ground Control #21162): an open video section is `sendrecv`, or has no
        // direction attribute (which is `sendrecv`); `sendonly`, `recvonly` and `inactive` on it are refused. A rejected section is exempt.
        guard rejected || !video.directions.contains(where: { $0 != "sendrecv" }) else {
            throw CryptoError.protocolViolation("sdp: one-way video")
        }
    }

    /// (VAULT-MESSAGING 0.98.0 §10.10 "Sections") The SDP of a call's own offer (`call.start`, the `call.offer` event) for the
    /// signed [media]: `audio` is the one Opus audio section and nothing else ("The SDP of a `call.start` with `media` `audio` has
    /// no video section"); `video` is the audio section and an **open** video section after it (a video call with no video in
    /// its offer would have nothing to answer with video; chosen; not in the spec), with "Sections" for both.
    public static func requireCallSections(_ sdp: String, media: String) throws {
        switch media {
        case "audio": try requireOneOpusAudioSection(sdp)
        case "video":
            try requireUpdateSections(sdp, media: media)
            let sections = try updateSections(sdp)
            guard sections.count == 2, sections[1].port != "0" else {
                throw CryptoError.protocolViolation("sdp: a video call without video")
            }
        default: throw CryptoError.protocolViolation("sdp: media")
        }
    }

    /// The SDP of the answer to a call's offer whose signed media is [offered]: an audio offer is answered with the one audio
    /// section (an audio offer is never answered with video); a video offer with both sections, the video one open (answered
    /// with video) or `port 0` (answered without).
    public static func requireAnswerSections(_ sdp: String, offered: String) throws {
        switch offered {
        case "audio": try requireOneOpusAudioSection(sdp)
        case "video":
            try requireUpdateSections(sdp, media: offered)
            guard try updateSections(sdp).count == 2 else {
                throw CryptoError.protocolViolation("sdp: an answer without the video section")
            }
        default: throw CryptoError.protocolViolation("sdp: media")
        }
    }

    /// The media an answer's SDP accepts: `video` when it has an open video section, else `audio`. Call the sections check first.
    public static func answeredMedia(_ sdp: String) -> String {
        // An open section that is one-way is no video of this protocol (``requireUpdateSections(_:media:)`` refuses it).
        guard let sections = try? updateSections(sdp), sections.count == 2, sections[1].kind == "video", sections[1].port != "0",
              !sections[1].directions.contains(where: { $0 != "sendrecv" }) else {
            return "audio"
        }
        return "video"
    }

    /// ``requireUpdateSections(_:media:)``, and the SDP says what the signed [media] says: an open video section if it is `video`,
    /// none (or `port 0`) if it is `audio`. A signed `video` over a rejected or missing video section is a mismatch, as the signed
    /// media is what the other checks rest on.
    public static func requireUpdateMedia(_ sdp: String, media: String) throws {
        try requireUpdateSections(sdp, media: media)
        guard answeredMedia(sdp) == media else { throw CryptoError.protocolViolation("sdp: the video section does not match the media") }
    }

    private struct UpdateSection {
        let kind: String
        let port: String
        let payloads: [String]
        var codecs: [String: String] = [:]
        /// The `a=sendrecv`, `a=sendonly`, `a=recvonly` and `a=inactive` lines of the section.
        var directions: [String] = []

        /// Every payload type has a codec in [allowed]; one with no rtpmap counts only if [unlisted].
        func allPayloads(in allowed: Set<String>, unlisted: Bool = false) -> Bool {
            payloads.allSatisfy { codecs[$0].map(allowed.contains) ?? unlisted }
        }
    }

    /// A `sendonly`, `recvonly` or `inactive` line (one-way media is not in C4: owner decision a, Ground Control #21162).
    private static func oneWayDirection(_ line: String) -> Bool { direction(of: line).map { $0 != "sendrecv" } ?? false }

    /// An `a=bundle-only` line, read as the media stack reads an attribute (the name followed by the end of the line, a colon or
    /// a space). The media stack takes a `port 0` section that carries it as **open**, bundled with the first, not rejected, so
    /// the rules a rejected section is exempt from would not hold for it. VettID's own descriptions never carry it, so it is
    /// refused wherever it is (chosen; not in the spec).
    private static func bundleOnly(_ line: String) -> Bool { named(line, "bundle-only") }

    /// Whether [line] is the attribute `a=<name>`: the name followed by the end of the line, a colon or a space.
    private static func named(_ line: String, _ name: String) -> Bool {
        let prefix = "a=\(name)"
        guard starts(line, prefix) else { return false }
        let rest = line.utf8.dropFirst(prefix.utf8.count)
        return rest.isEmpty || rest.first == UInt8(ascii: ":") || rest.first == UInt8(ascii: " ")
    }

    /// The direction a line names, read as the media stack reads an attribute: `a=<direction>` followed by the end of the line, a colon
    /// or a space (so `a=recvonly ` and `a=sendonly:x` are directions too, and `a=sendonlyx` is not).
    private static func direction(of line: String) -> String? {
        ["sendrecv", "sendonly", "recvonly", "inactive"].first { named(line, $0) }
    }

    private static func updateSections(_ sdp: String) throws -> [UpdateSection] {
        var sections: [UpdateSection] = []
        for l in lines(sdp) {
            if starts(l, "a=simulcast") || starts(l, "a=rid") { throw CryptoError.protocolViolation("sdp: simulcast") }
            if bundleOnly(l) { throw CryptoError.protocolViolation("sdp: bundle-only") }
            // A direction before the first media section is the whole description's: one-way is refused there as in a section.
            if sections.isEmpty, oneWayDirection(l) { throw CryptoError.protocolViolation("sdp: one-way media") }
            if starts(l, "m=") {
                let parts = l.dropFirst(2).split(separator: " ", omittingEmptySubsequences: false).map(String.init)
                guard parts.count >= mLineMin else { throw CryptoError.protocolViolation("sdp: media line") }
                sections.append(UpdateSection(kind: parts[0], port: parts[1], payloads: Array(parts.dropFirst(mLineMin - 1))))
            } else if let direction = direction(of: l), !sections.isEmpty {
                sections[sections.count - 1].directions.append(direction)
            } else if starts(l, rtpmap), !sections.isEmpty {
                let kv = l.dropFirst(rtpmap.count).split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false)
                if kv.count > 1, let name = kv[1].split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false).first {
                    // A payload type has one codec: a second rtpmap for it could change which one the check read.
                    guard sections[sections.count - 1].codecs.updateValue(name.lowercased(), forKey: String(kv[0])) == nil else {
                        throw CryptoError.protocolViolation("sdp: a payload type with two rtpmap lines")
                    }
                }
            }
        }
        return sections
    }

    private static func number(_ s: String) throws -> Int {
        let u = Array(s.utf8)
        guard !u.isEmpty, u.count <= 5, u[0] != UInt8(ascii: "0"), u.allSatisfy({ (0x30...0x39).contains($0) }), let n = Int(s) else {
            throw CryptoError.suite("media suite number")
        }
        return n
    }

    private static func starts(_ line: String, _ prefix: String) -> Bool { line.utf8.starts(with: prefix.utf8) }

    /// Lines split at `\r\n` or `\n` (a lone `\r` stays in its line), a trailing empty line included, as the source
    /// text had them. Done on the UTF-8 bytes: Swift's `Character` joins `\r\n`.
    private static func lines(_ sdp: String) -> [String] {
        let b = Array(sdp.utf8)
        var out: [String] = []
        var start = 0
        var i = 0
        while i < b.count {
            if b[i] == 0x0D, i + 1 < b.count, b[i + 1] == 0x0A {
                out.append(String(decoding: b[start..<i], as: UTF8.self))
                i += 2
                start = i
            } else if b[i] == 0x0A {
                out.append(String(decoding: b[start..<i], as: UTF8.self))
                i += 1
                start = i
            } else {
                i += 1
            }
        }
        out.append(String(decoding: b[start...], as: UTF8.self))
        return out
    }

    private static func eol(_ sdp: String) -> String {
        let b = Array(sdp.utf8)
        for i in 0..<max(b.count - 1, 0) where b[i] == 0x0D && b[i + 1] == 0x0A { return "\r\n" }
        return "\n"
    }

    /// The value of the one session-level `a=<name>:` line (before the first `m=`).
    private static func attribute(_ sdp: String, _ name: String) throws -> String {
        let all = lines(sdp)
        let prefix = "a=\(name):"
        // The attribute anywhere else, or twice, is not something a VettID device wrote.
        let found = all.prefix { !starts($0, "m=") }.filter { starts($0, prefix) }
        guard found.count == 1, all.filter({ starts($0, prefix) }).count == 1 else { throw CryptoError.suite("media suite attribute") }
        return String(decoding: Array(found[0].utf8).dropFirst(prefix.utf8.count), as: UTF8.self)
    }

    private static func withAttribute(_ sdp: String, _ name: String, _ value: String) -> String {
        var l = lines(sdp).filter { !starts($0, "a=\(attrOffered):") && !starts($0, "a=\(attrChosen):") }
        let at = l.firstIndex { starts($0, "m=") } ?? ((l.lastIndex { !$0.isEmpty } ?? -1) + 1)
        l.insert("a=\(name):\(value)", at: at)
        return l.joined(separator: eol(sdp))
    }
}

// swiftlint:enable optional_data_string_conversion
