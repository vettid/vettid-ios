import Foundation
import VettIDCrypto
@testable import VettIDCalls
@testable import VettIDVault

let callId = "01JB2Z6V9K3M4N5P6Q7R8S9T50"
let glareId = "01JB2Z6V9K3M4N5P6Q7R8S9T4Z"
let otherId = "01JB2Z6V9K3M4N5P6Q7R8S9T4Y"
let t0 = Date(timeIntervalSince1970: 1_791_799_200) // 2026-10-12T10:00:00Z

func candidate(_ n: Int) -> CallCandidate {
    CallCandidate("candidate:\(n) 1 udp 2122260223 192.0.2.\(n) 50000 typ host", sdpMid: "0", sdpMLineIndex: 0)
}

func filled(_ n: Int, _ byte: UInt8) -> [UInt8] { [UInt8](repeating: byte, count: n) }

/// Virtual time: nothing sleeps for real. `advance(by:)` and `runCurrent()` are `advanceTimeBy` and `runCurrent` of
/// kotlinx-coroutines-test, which the Android tests use: `advance(by:)` runs what is due before the new time, `runCurrent()`
/// what is due now. The machines and fakes run on the main actor, but ``settle()`` only yields it: a hop through the cooperative
/// pool (`for await` over an `AsyncStream` at this deployment target) is not counted by those yields, and a loaded runner can
/// outrun them. What it guarantees is that the main-actor work already queued has run; a test that depends on a chain with such
/// hops waits for its state (``CallMachineTests/waitFor(_:)``, ``eventually(_:)``), as one that waits for an engine does.
@MainActor
final class TestClock: CallClock {
    private struct Sleeper {
        let id: Int
        let deadline: Int64
        let continuation: CheckedContinuation<Void, Error>
    }

    private(set) var ms: Int64 = 0
    private var sleepers: [Sleeper] = []
    private var nextId = 0

    func now() -> Date { at(ms) }

    func elapsedMs() -> Int64 { ms }

    func sleep(for duration: Duration) async throws {
        try Task.checkCancellation()
        let id = nextId
        nextId += 1
        let deadline = ms + duration.wholeMilliseconds
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in
                sleepers.append(Sleeper(id: id, deadline: deadline, continuation: c))
            }
        } onCancel: {
            Task { @MainActor in self.cancel(id) }
        }
    }

    private func cancel(_ id: Int) {
        guard let i = sleepers.firstIndex(where: { $0.id == id }) else { return }
        sleepers.remove(at: i).continuation.resume(throwing: CancellationError())
    }

    func settle() async {
        for _ in 0..<400 { await Task.yield() }
    }

    func runCurrent() async {
        while true {
            await settle()
            guard let next = sleepers.filter({ $0.deadline <= ms }).min(by: { $0.deadline < $1.deadline }) else { return }
            sleepers.removeAll { $0.id == next.id }
            next.continuation.resume()
        }
    }

    func advance(by delta: Int64) async {
        let target = ms + delta
        while true {
            await settle()
            guard let next = sleepers.filter({ $0.deadline < target }).min(by: { $0.deadline < $1.deadline }) else { break }
            ms = max(ms, next.deadline)
            sleepers.removeAll { $0.id == next.id }
            next.continuation.resume()
        }
        ms = target
        await settle()
    }
}

func at(_ ms: Int64) -> Date { t0.addingTimeInterval(Double(ms) / 1000) }

/// A media engine that records what it was asked, in order, and says what the test tells it to.
@MainActor
final class FakeEngine: MediaEngine {
    let suites: [MediaSuite]
    var calls: [String] = []
    let events: AsyncStream<MediaEvent>
    private let channel: AsyncStream<MediaEvent>.Continuation
    var closed = false
    var suite: MediaSuite?
    var sendKey: [UInt8]?
    var receiveKey: [UInt8]?
    var remote: [CallCandidate] = []
    var micOff = false
    var onKeys: () throws -> Void = {}
    /// What applying the other side's SDP does (an engine that finds media outside the frame encryption throws).
    var onRemoteSdp: () throws -> Void = {}
    /// The suite the cryptors were made for (createOffer, acceptOffer). Like the real engine, never remade.
    var madeFor: MediaSuite?
    /// (C2) Held back until the first decrypted frame (VAULT-MESSAGING "Key confirmation").
    var holding = false
    var streams = 1
    /// (C4) How many video streams the receiver sees.
    var videoStreams = 0
    /// The candidate pair the stack reports: relayed, direct, or none yet (nil).
    var relayed: Bool?

    init(suites: [MediaSuite] = [.aes128Gcm]) {
        self.suites = suites
        (events, channel) = AsyncStream.makeStream(of: MediaEvent.self)
    }

    func emit(_ e: MediaEvent) { channel.yield(e) }

    /// The phone's camera fails: the engine's feed has stopped it and cleared the member's switch, as the real one does, and says so.
    func failCamera() {
        cameraWanted = false
        emit(.cameraFailed)
    }

    /// While set, `createOffer` waits for it (the offer still being made).
    var offerGate: Gate?

    /// (C4) What the engine was told about video, apart from ``calls`` (the voice tests compare that whole).
    var videoCalls: [String] = []
    var offeredMedia: [CallMediaKind] = []
    var answeredMedia: [CallMediaKind] = []
    var sendVideoKey: [UInt8]?
    var receiveVideoKey: [UInt8]?
    var cameraWanted = false
    var cameraPosition = CameraPosition.front
    var appActive = true
    var surfaces: [VideoSide: AnyObject] = [:]

    func createOffer(suite: MediaSuite, media: CallMediaKind) async throws -> String {
        precondition(suites.contains(suite), "suite \(suite.id)")
        madeFor = suite
        calls.append(media == .video ? "createOffer(video)" : "createOffer")
        offeredMedia.append(media)
        await offerGate?.wait()
        return "v=0\r\ns=offer\r\nm=audio 9 X 111\r\n"
    }

    /// What `startGathering` does (it may throw, as an engine whose cryptors cannot be enabled does).
    var onGathering: () throws -> Void = {}

    func startGathering(servers: [CallWire.IceServer]) async throws {
        calls.append("startGathering(\(servers.count))")
        try onGathering()
    }

    func acceptAnswer(sdp: String) async throws {
        calls.append("acceptAnswer")
        try onRemoteSdp()
    }

    func acceptOffer(sdp: String, servers: [CallWire.IceServer], suite: MediaSuite, answering: CallMediaKind) async throws -> String {
        precondition(suites.contains(suite), "suite \(suite.id)")
        madeFor = suite
        calls.append(answering == .video ? "acceptOffer(video)" : "acceptOffer")
        answeredMedia.append(answering)
        try onRemoteSdp()
        return "v=0\r\ns=answer\r\nm=audio 9 X 111\r\n"
    }

    func setKeys(
        _ suite: MediaSuite, send: inout [UInt8], receive: inout [UInt8], sendVideo: inout [UInt8], receiveVideo: inout [UInt8]
    ) async throws {
        calls.append("setKeys")
        defer {
            Bytes.wipe(&send)
            Bytes.wipe(&receive)
            Bytes.wipe(&sendVideo)
            Bytes.wipe(&receiveVideo)
        }
        sendVideoKey = sendVideo
        receiveVideoKey = receiveVideo
        if suite != madeFor { throw MediaNotEncryptedError("keys for suite \(suite.id), cryptors made for \(madeFor?.id ?? 0)") }
        self.suite = suite
        sendKey = send
        receiveKey = receive
        try onKeys()
    }

    func addRemoteCandidates(_ candidates: [CallCandidate]) async throws {
        calls.append("addRemoteCandidates(\(candidates.count))")
        remote += candidates
    }

    /// (C4) What an update's engine steps do: throw for the one named.
    var updateFails: Set<String> = []
    /// The SDPs this engine makes for an update (Opus audio, as "Sections" wants).
    var updateOfferSdp = "v=0\r\ns=update-offer\r\nm=audio 9 UDP/TLS/RTP/SAVPF 111\r\na=rtpmap:111 opus/48000/2\r\n"
    var updateAnswerSdp = "v=0\r\ns=update-answer\r\nm=audio 9 UDP/TLS/RTP/SAVPF 111\r\na=rtpmap:111 opus/48000/2\r\n"
    /// While set, `prepareUpdateAnswer` waits for it.
    var prepareGate: Gate?

    private func updateStep(_ name: String, _ log: String) throws {
        calls.append(log)
        if updateFails.contains(name) { throw MediaEngineTestError() }
    }

    /// While set, `createUpdateOffer` waits for it.
    var updateOfferGate: Gate?

    func createUpdateOffer(media: CallMediaKind, iceRestart: Bool) async throws -> String {
        await updateOfferGate?.wait()
        try updateStep("createUpdateOffer", "createUpdateOffer(\(media.rawValue), restart: \(iceRestart))")
        return updateOfferSdp + Self.videoLines(media)
    }

    /// While set, `acceptUpdateAnswer` waits for it.
    var applyGate: Gate?

    func acceptUpdateAnswer(sdp: String, media: CallMediaKind) async throws {
        await applyGate?.wait()
        try updateStep("acceptUpdateAnswer", "acceptUpdateAnswer(\(media.rawValue))")
        try onRemoteSdp()
    }

    func prepareUpdateAnswer(sdp: String, answering: CallMediaKind) async throws -> String {
        calls.append("prepareUpdateAnswer(\(answering.rawValue))")
        await prepareGate?.wait()
        if updateFails.contains("prepareUpdateAnswer") { throw MediaEngineTestError() }
        try onRemoteSdp()
        return updateAnswerSdp + Self.videoLines(answering)
    }

    /// What the real engine's SDP has for [media]: the video section open for video (the sections check is against the media).
    static func videoLines(_ media: CallMediaKind) -> String {
        media == .video ? "m=video 9 UDP/TLS/RTP/SAVPF 96\r\na=rtpmap:96 VP8/90000\r\n" : ""
    }

    func commitUpdateAnswer() async throws { try updateStep("commitUpdateAnswer", "commitUpdateAnswer") }

    func rollbackUpdate() async throws { try updateStep("rollbackUpdate", "rollbackUpdate") }

    func setMuted(_ muted: Bool) { micOff = muted }

    func setCamera(_ on: Bool) {
        cameraWanted = on
        videoCalls.append("setCamera(\(on))")
    }

    func setCameraPosition(_ position: CameraPosition) {
        cameraPosition = position
        videoCalls.append("setCameraPosition(\(position))")
    }

    func setAppActive(_ active: Bool) {
        appActive = active
        videoCalls.append("setAppActive(\(active))")
    }

    func setVideoSurface(_ surface: AnyObject?, side: VideoSide) { surfaces[side] = surface }

    func setHeld(_ held: Bool) { holding = held }

    func diagnostics() async -> MediaDiagnostics? {
        MediaDiagnostics(
            packetsSent: 1, inboundAudioStreams: streams,
            local: relayed.map { CandidateInfo(type: $0 ? "relay" : "host", protocol: "udp", network: "wifi") },
            remote: relayed.map { _ in CandidateInfo(type: "host", protocol: "udp", network: "") },
            inboundVideoStreams: videoStreams
        )
    }

    func close() {
        closed = true
        calls.append("close")
    }
}

struct MediaEngineTestError: Error {}

/// Engines in the order the machine asked for them.
@MainActor
final class FakeEngines: MediaEngineFactory {
    let suites: [MediaSuite]
    private let make: () throws -> any MediaEngine
    var created: [any MediaEngine] = []
    var config: MediaConfig?
    /// Given to each fake engine made from now on (``FakeEngine/offerGate``).
    var offerGate: Gate?

    init(suites: [MediaSuite] = [.aes128Gcm], make: (() throws -> any MediaEngine)? = nil) {
        self.suites = suites
        self.make = make ?? { FakeEngine(suites: suites) }
    }

    func create(config: MediaConfig) throws -> any MediaEngine {
        self.config = config
        let e = try make()
        if let f = e as? FakeEngine { f.offerGate = offerGate }
        created.append(e)
        return e
    }

    // swiftlint:disable:next force_cast
    var last: FakeEngine { created.last as! FakeEngine }

    /// The engine made after the first [count] (``created``'s count before the call), once it exists: the machine makes it
    /// several task hops after a Call tap (the controller, the microphone gate, the machine's inbox), which a fixed number of
    /// turns may not cover on a busy runner.
    func made(after count: Int) async throws -> FakeEngine {
        guard await eventually({ created.count > count && created.last is FakeEngine }) else { throw NoEngineMade() }
        return last
    }
}

struct NoEngineMade: Error {}

/// Yields until [condition] holds, in rounds of 400 turns up to 50 rounds (far more than any path here needs, on a busy runner
/// too): true as soon as it does, false if it never does. It only yields: a step behind the test clock (a sleeper) needs
/// `runCurrent()` or `advance(by:)` instead.
@MainActor
func eventually(_ condition: () -> Bool) async -> Bool {
    for _ in 0..<50 {
        if condition() { return true }
        for _ in 0..<400 { await Task.yield() }
    }
    return condition()
}

/// Signalling that records what was sent and delivers what the test gives it.
@MainActor
class FakeSignalling: CallSignalling {
    let channel: AsyncStream<SignalEvent>
    private let deliveries: AsyncStream<SignalEvent>.Continuation
    var sent: [String] = []
    var ice: [[CallCandidate]] = []
    var startResult: () throws -> PlacedCall = { PlacedCall(callId: callId, exp: at(45_000)) }
    /// While set, `start` waits for a value: the vault's answer to `call.start` is held back.
    var startGate: AsyncStream<Void>.Continuation?
    private var startGateStream: AsyncStream<Void>?
    /// (C2) As if the vault were C2.
    var c2 = false
    /// What `answer` throws, if set (the keys of the answer could not be made or handed over).
    var answerFailure: (any Error)?
    var answerResult: () -> MediaKeys = { MediaKeys(suite: .aes128Gcm, send: filled(32, 1), receive: filled(32, 2),
            sendVideo: filled(32, 7), receiveVideo: filled(32, 8)) }

    init() { (channel, deliveries) = AsyncStream.makeStream(of: SignalEvent.self) }

    var formTwo: Bool { c2 }

    func holdStart() {
        let (stream, cont) = AsyncStream.makeStream(of: Void.self)
        startGateStream = stream
        startGate = cont
    }

    func releaseStart() { startGate?.yield() }

    /// While held, `end` waits for ``releaseEnd()``: a `call.end` on its way.
    private var endGate: (stream: AsyncStream<Void>, cont: AsyncStream<Void>.Continuation)?

    func holdEnd() {
        let (stream, cont) = AsyncStream.makeStream(of: Void.self)
        endGate = (stream, cont)
    }

    func releaseEnd() { endGate?.cont.yield() }

    func deliver(_ e: SignalEvent) { deliveries.yield(e) }

    func events() -> AsyncThrowingStream<SignalEvent, Error> {
        let source = channel
        return AsyncThrowingStream { c in
            let t = Task {
                for await e in source { c.yield(e) }
                c.finish()
            }
            c.onTermination = { _ in t.cancel() }
        }
    }

    /// What the last start was told about whether its call is still wanted (the form 2 re-place asks it).
    var startWanted: (@MainActor () -> Bool)?

    /// The `call_id` the next start names before it goes (``start(connectionId:sdp:suites:wanted:placing:)``'s [placing]).
    var startCallId: String?

    /// (C4) The `media` of each start.
    var startedMedia: [CallMediaKind] = []

    func start( // swiftlint:disable:this function_parameter_count
        connectionId: String, sdp: String, suites: [MediaSuite], media: CallMediaKind, wanted: @escaping @MainActor () -> Bool,
        placing: @escaping @MainActor (String) -> Void
    ) async throws -> PlacedCall {
        startWanted = wanted
        if let startCallId { placing(startCallId) }
        return try await start(connectionId: connectionId, sdp: sdp, suites: suites, media: media)
    }

    func start(connectionId: String, sdp: String, suites: [MediaSuite], media: CallMediaKind) async throws -> PlacedCall {
        startedMedia.append(media)
        sent.append("start(\(connectionId), \(suites.map(\.id)))")
        if let stream = startGateStream {
            var it = stream.makeAsyncIterator()
            _ = await it.next()
        }
        return try startResult()
    }

    func answer(callId: String, sdp: String, suites: [MediaSuite]) async throws -> MediaKeys {
        sent.append("answer(\(callId))")
        if let answerFailure { throw answerFailure }
        return answerResult()
    }

    func ringing(callId: String) async throws { sent.append("ringing(\(callId))") }

    /// (C4) The `call.update`s sent, and what the vault answers each: an offer `{exp, now}` (30 s on the vault's clock, which
    /// is not the phone's: the dates are far from the test clock), an answer `{}`.
    struct SentUpdate: Equatable {
        let callId: String
        let seq: Int
        let role: CallUpdateRole
        let media: String
        let sdp: String
        let innerID: String?
    }

    var updates: [SentUpdate] = []
    /// (C4) The form the signalling has for the call (the answer's), which a signature is made under.
    var callForm2 = true
    func callIsFormTwo(callId: String) -> Bool { callForm2 }
    /// How many `call.update` requests are in flight under one inner id at the most: a request that is not finished when its
    /// retransmission starts shares its id with it (the real device has one waiter per id).
    private(set) var maxSameIdInFlight = 0
    private var inFlight: [String: Int] = [:]
    var updateReply: (SentUpdate) async throws -> CallUpdateReply = { u in
        u.role == .offer ? CallUpdateReply(exp: Date(timeIntervalSince1970: 4_000_000_030), now: Date(timeIntervalSince1970: 4_000_000_000))
            : CallUpdateReply(exp: nil, now: nil)
    }

    func update( // swiftlint:disable:this function_parameter_count
        callId: String, seq: Int, role: CallUpdateRole, media: String, sdp: String, innerID: String?
    ) async throws -> CallUpdateReply {
        let u = SentUpdate(callId: callId, seq: seq, role: role, media: media, sdp: sdp, innerID: innerID)
        updates.append(u)
        sent.append("update(\(role.rawValue) \(seq) \(media))")
        if let innerID {
            inFlight[innerID, default: 0] += 1
            maxSameIdInFlight = max(maxSameIdInFlight, inFlight[innerID] ?? 0)
        }
        defer { if let innerID { inFlight[innerID, default: 1] -= 1 } }
        return try await updateReply(u)
    }

    func ice(callId: String, candidates: [CallCandidate]) async throws {
        sent.append("ice(\(candidates.count))")
        ice.append(candidates)
    }

    func end(callId: String, reason: String) async throws {
        sent.append("end(\(callId), \(reason))")
        if let endGate {
            var it = endGate.stream.makeAsyncIterator()
            _ = await it.next()
        }
    }
}

/// (C4) The camera permission the machine asks: allowed or not, counted, and optionally held until the test lets it go (the
/// permission dialog open).
@MainActor
final class FakeCamera {
    var allowed = true
    private(set) var asked = 0
    private var gates: [AsyncStream<Void>.Continuation] = []
    private var holding = false

    func hold() { holding = true }

    /// The member answers the dialog.
    func answer(_ allowed: Bool) {
        self.allowed = allowed
        holding = false
        for g in gates { g.yield() }
        gates.removeAll()
    }

    func ask() async -> Bool {
        asked += 1
        if holding {
            let (stream, cont) = AsyncStream.makeStream(of: Void.self)
            gates.append(cont)
            var it = stream.makeAsyncIterator()
            _ = await it.next()
        }
        return allowed
    }
}
