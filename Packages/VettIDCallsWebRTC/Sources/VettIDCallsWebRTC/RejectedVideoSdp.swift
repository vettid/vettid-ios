import Foundation

/// The video section of an SDP this device sends, once it is rejected (`port 0`): its codec list is of no use, and the stack fills it
/// with every codec it knows when it makes a section again that it had stopped (VP9, AV1, H.265 included). "Sections"
/// (VAULT-MESSAGING §10.10) has every payload type of a video section named by an allowed codec, a rejected section too, so the codec
/// list of a rejected section is cut to the allowed codecs before it is sent. What the stack holds as its own local description is not
/// changed: the other device reads the trimmed text, and only a rejected section differs.
enum RejectedVideoSdp {
    private static let allowed: Set<String> = ["vp8", "h264", "rtx", "red", "ulpfec"]

    static func trimmed(_ sdp: String) -> String {
        let eol = sdp.contains("\r\n") ? "\r\n" : "\n"
        var lines = sdp.components(separatedBy: eol)
        var index = 0
        while index < lines.count {
            guard lines[index].hasPrefix("m=video 0 ") else {
                index += 1
                continue
            }
            var end = index + 1
            while end < lines.count, !lines[end].hasPrefix("m=") { end += 1 }
            let section = trimmedSection(Array(lines[index..<end]))
            lines.replaceSubrange(index..<end, with: section)
            index += section.count
        }
        return lines.joined(separator: eol)
    }

    private static func trimmedSection(_ section: [String]) -> [String] {
        var parts = section[0].split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        guard parts.count > 4 else { return section }
        var names: [String: String] = [:]
        for line in section where line.hasPrefix("a=rtpmap:") {
            let kv = line.dropFirst("a=rtpmap:".count).split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false)
            if kv.count > 1, let name = kv[1].split(separator: "/").first { names[String(kv[0])] = name.lowercased() }
        }
        // The repair format of a codec that is cut goes with it (an rtx is named by the payload type it repairs, `apt`).
        var repairs: [String: String] = [:]
        for line in section where line.hasPrefix("a=fmtp:") {
            let kv = line.dropFirst("a=fmtp:".count).split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false)
            if kv.count > 1, let apt = kv[1].components(separatedBy: ";").first(where: { $0.hasPrefix("apt=") }) {
                repairs[String(kv[0])] = String(apt.dropFirst(4))
            }
        }
        // A payload type with no rtpmap (the "0" of a section the stack rejected at once) is not named by any codec: kept.
        let primaries = parts.dropFirst(3).filter { names[$0].map { $0 != "rtx" && allowed.contains($0) } ?? false }
        let kept = parts.dropFirst(3).filter { type in
            guard let name = names[type] else { return true }
            if name == "rtx" { return repairs[type].map(primaries.contains) ?? false }
            return allowed.contains(name)
        }
        guard !kept.isEmpty else {
            // No allowed codec is named: the form the stack itself writes for a section it rejects at once, `<proto> 0`, with nothing
            // about any codec ("Sections": a rejected section is exempt from the codec list if it names none).
            return [(Array(parts.prefix(3)) + ["0"]).joined(separator: " ")] + section.dropFirst().filter { payloadType(of: $0) == nil }
        }
        let removed = Set(parts.dropFirst(3)).subtracting(kept)
        parts = Array(parts.prefix(3)) + kept
        var out = [parts.joined(separator: " ")]
        for line in section.dropFirst() {
            if let type = payloadType(of: line), removed.contains(type) { continue }
            out.append(line)
        }
        return out
    }

    /// The payload type an `a=rtpmap:`, `a=fmtp:` or `a=rtcp-fb:` line is about.
    private static func payloadType(of line: String) -> String? {
        for prefix in ["a=rtpmap:", "a=fmtp:", "a=rtcp-fb:"] where line.hasPrefix(prefix) {
            return String(line.dropFirst(prefix.count).prefix { $0 != " " })
        }
        return nil
    }
}
