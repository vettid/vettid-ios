import Foundation
import VettIDCalls

// Mirrors vettid-android `MediaDiagnostics.from` (the statistics reading of `MediaDiagnostics.kt`): the stack's statistics
// report as a ``MediaDiagnostics``. Types only: no address, port or identifier is kept, shown or logged.

/// One value of one statistics entry.
enum StatValue: Equatable, Sendable {
    case text(String)
    case number(Double)
}

/// One entry of the stack's statistics report (`RTCStatistics`), detached from the stack for tests.
struct StatEntry: Equatable, Sendable {
    let id: String
    let type: String
    let members: [String: StatValue]

    func text(_ key: String) -> String {
        if case let .text(value)? = members[key] { return value }
        return ""
    }

    func number(_ key: String) -> Double? {
        if case let .number(value)? = members[key] { return value }
        return nil
    }
}

enum MediaStatistics {
    /// The levels are the stack's `audioLevel` (0 silence, 1 full scale). The cryptor states are not in the statistics:
    /// the engine fills them in.
    static func diagnostics(from entries: [StatEntry]) -> MediaDiagnostics {
        var byId: [String: StatEntry] = [:]
        for entry in entries { byId[entry.id] = entry }
        func audio(_ type: String) -> StatEntry? { entries.first { $0.type == type && $0.text("kind") == "audio" } }
        func video(_ type: String) -> StatEntry? { entries.last { $0.type == type && $0.text("kind") == "video" } }
        let source = audio("media-source")
        let inbound = audio("inbound-rtp")
        let outbound = audio("outbound-rtp")
        let transport = entries.first { $0.type == "transport" && !$0.text("selectedCandidatePairId").isEmpty }
            ?? entries.first { $0.type == "transport" }
        let pair = transport.flatMap { byId[$0.text("selectedCandidatePairId")] }

        func candidate(_ key: String) -> CandidateInfo? {
            guard let found = pair.flatMap({ byId[$0.text(key)] }) else { return nil }
            return CandidateInfo(type: found.text("candidateType"), protocol: found.text("protocol"), network: found.text("networkType"))
        }
        func codec(_ entry: StatEntry?) -> String { entry.flatMap { byId[$0.text("codecId")] }?.text("mimeType") ?? "" }
        return MediaDiagnostics(
            micLevel: source?.number("audioLevel") ?? 0,
            remoteLevel: inbound?.number("audioLevel") ?? 0,
            packetsSent: Int64(outbound?.number("packetsSent") ?? 0),
            packetsReceived: Int64(inbound?.number("packetsReceived") ?? 0),
            inboundAudioStreams: entries.filter { $0.type == "inbound-rtp" && $0.text("kind") == "audio" }.count,
            sendCodec: codec(outbound),
            receiveCodec: codec(inbound),
            local: candidate("localCandidateId"),
            remote: candidate("remoteCandidateId"),
            roundTripMs: pair?.number("currentRoundTripTime").map { $0 * 1000 },
            inboundVideoStreams: entries.filter { $0.type == "inbound-rtp" && $0.text("kind") == "video" }.count,
            videoPacketsSent: Int64(video("outbound-rtp")?.number("packetsSent") ?? 0),
            videoPacketsReceived: Int64(video("inbound-rtp")?.number("packetsReceived") ?? 0),
            videoSendCodec: codec(video("outbound-rtp")),
            videoReceiveCodec: codec(video("inbound-rtp"))
        )
    }
}

/// Which of the received video streams are live **at the same time** (VAULT-MESSAGING rule 3: a stream that has ended does not count).
/// A stream is live while it is new or its packet count still grows, within ``liveFor``; the statistics keep an ended stream for
/// a while, with its count standing still. Fed with every reading of the statistics.
final class VideoStreamWatch: @unchecked Sendable {
    /// How long a stream whose count does not grow still counts (chosen; not in the spec). The window is why "at the same time" is
    /// a window: a video section dropped and added again within it has its old stream and its new one counted together, and the
    /// call ends as not encrypted. The drop and the re-add are each an update that takes a round trip and the member's tap, so
    /// that is not met in practice; the cost of meeting it is a call ended, never media played in the clear.
    static let liveFor: TimeInterval = 3

    private struct Seen {
        var packets: Double
        var changedAt: Date
    }

    private let lock = NSLock()
    private var seen: [String: Seen] = [:]

    func update(_ entries: [StatEntry], now: Date) -> Int {
        lock.withLock {
            let streams = entries.filter { $0.type == "inbound-rtp" && $0.text("kind") == "video" }
            var kept: [String: Seen] = [:]
            for stream in streams {
                let packets = stream.number("packetsReceived") ?? 0
                if var before = seen[stream.id] {
                    if packets > before.packets {
                        before.packets = packets
                        before.changedAt = now
                    }
                    kept[stream.id] = before
                } else {
                    kept[stream.id] = Seen(packets: packets, changedAt: now)
                }
            }
            seen = kept
            return kept.values.filter { now.timeIntervalSince($0.changedAt) <= Self.liveFor }.count
        }
    }
}
