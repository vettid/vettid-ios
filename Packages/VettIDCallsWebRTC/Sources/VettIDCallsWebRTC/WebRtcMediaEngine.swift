import Foundation
import VettIDCalls
import VettIDCrypto
import VettIDVault
@preconcurrency import WebRTC

/// ``MediaEngine`` on libwebrtc (webrtc-sdk 150.7871.04) with its frame cryptor: one peer connection with an Opus audio section and,
/// in a video call, a video section (VP8 or H.264), whose senders and receivers each carry a frame cryptor, enabled before any
/// SDP is applied, keyed per direction (CALL-MEDIA §4, §7; vettid-android `WebRtcMediaEngine`).
///
/// Everything of the stack is touched on one serial queue (``WebRtcRuntime/queue``, shared by every engine of the process,
/// like the factory and the audio device module). The engine never sees an address it does not pass on and keeps no key:
/// ``setKeys(_:send:receive:)`` hands the keys to the stack's key provider and wipes them.
///
/// The audio session (category, activation, routes) is not set here: it belongs to the call screen and CallKit, a later change.
@MainActor
public final class WebRtcMediaEngine: MediaEngine {
    /// What this media stack can do, in ``MediaSuite/preference`` order: AES-256-GCM and AES-128-GCM frames. The key
    /// provider takes the frame key's length since 150.7871.04 (webrtc-sdk/webrtc PR #302); ``FrameKeyOptions`` passes each
    /// suite's. What a call offers and chooses is this list cut down further by the call's form.
    public nonisolated static let supportedSuites: [MediaSuite] = [.aes256Gcm, .aes128Gcm]

    public let suites: [MediaSuite] = supportedSuites
    public let events: AsyncStream<MediaEvent>

    let core: WebRtcMediaCore
    private let channel: AsyncStream<MediaEvent>.Continuation
    private var closed = false
    /// The proxies of the two surfaces as the main thread last set them (the core's own are on the queue).
    private var localProxy: SurfaceProxy?
    private var remoteProxy: SurfaceProxy?

    init(
        config: MediaConfig, switches: any MediaLoggingSwitches = LiveLoggingSwitches(), camera: any CameraCapturing = DeviceCamera()
    ) {
        let (stream, continuation) = AsyncStream.makeStream(of: MediaEvent.self)
        events = stream
        channel = continuation
        core = WebRtcMediaCore(config: config, switches: switches, camera: camera) { continuation.yield($0) }
    }

    public func createOffer(suite: MediaSuite, media: CallMediaKind) async throws -> String {
        try open()
        try await core.onQueue { core in try core.openOffer(suite: suite, media: media) }
        return core.announced(try await core.offerDescription())
    }

    public func startGathering(servers: [CallWire.IceServer]) async throws {
        try open()
        try await core.startGathering(servers: servers)
    }

    public func acceptAnswer(sdp: String) async throws {
        try open()
        try await core.acceptAnswer(sdp: sdp)
    }

    public func acceptOffer(
        sdp: String, servers: [CallWire.IceServer], suite: MediaSuite, answering: CallMediaKind
    ) async throws -> String {
        try open()
        try await core.onQueue { core in try core.prepareAnswer(servers: servers, suite: suite, answering: answering) }
        try await core.setRemote(.offer, sdp: sdp)
        return core.announced(try await core.answerDescription())
    }

    public func createUpdateOffer(media: CallMediaKind, iceRestart: Bool) async throws -> String {
        try open()
        return core.announced(try await core.updateOffer(media: media, iceRestart: iceRestart))
    }

    public func acceptUpdateAnswer(sdp: String, media: CallMediaKind) async throws {
        try open()
        try await core.acceptUpdateAnswer(sdp: sdp, media: media)
    }

    public func prepareUpdateAnswer(sdp: String, answering: CallMediaKind) async throws -> String {
        try open()
        return core.announced(try await core.prepareUpdateAnswer(sdp: sdp, answering: answering))
    }

    public func commitUpdateAnswer() async throws {
        try open()
        try await core.commitUpdateAnswer()
    }

    public func rollbackUpdate() async throws {
        try open()
        try await core.rollbackUpdate()
    }

    public func setKeys(
        _ suite: MediaSuite, send: inout [UInt8], receive: inout [UInt8], sendVideo: inout [UInt8], receiveVideo: inout [UInt8]
    ) async throws {
        // The caller's arrays are wiped here, in their own buffers, before anything can fail or wait.
        let sendKey = SecretBytes(send)
        let receiveKey = SecretBytes(receive)
        let sendVideoKey = SecretBytes(sendVideo)
        let receiveVideoKey = SecretBytes(receiveVideo)
        Bytes.wipe(&send)
        Bytes.wipe(&receive)
        Bytes.wipe(&sendVideo)
        Bytes.wipe(&receiveVideo)
        defer {
            sendKey.wipe()
            receiveKey.wipe()
            sendVideoKey.wipe()
            receiveVideoKey.wipe()
        }
        try open()
        try await core.onQueue { core in
            try core.takeKeys(suite, send: sendKey, receive: receiveKey, sendVideo: sendVideoKey, receiveVideo: receiveVideoKey)
        }
    }

    public func addRemoteCandidates(_ candidates: [CallCandidate]) async throws {
        try open()
        try await core.onQueue { core in core.addRemoteCandidates(candidates) }
    }

    public func setMuted(_ muted: Bool) {
        guard !closed else { return }
        let core = core
        WebRtcRuntime.queue.async {
            core.wantMuted = muted
            core.applyTrackState()
        }
    }

    public func setHeld(_ held: Bool) {
        guard !closed else { return }
        let core = core
        WebRtcRuntime.queue.async {
            core.held = held
            core.applyTrackState()
            // No camera while the call is held for the key confirmation; black frames flow (the video track stays enabled).
            core.feed.setHeld(held)
        }
    }

    // MARK: video (C4)

    public func setCamera(_ on: Bool) {
        guard !closed else { return }
        let core = core
        WebRtcRuntime.queue.async { if !core.closed { core.feed.setWantCamera(on) } }
    }

    public func setCameraPosition(_ position: CameraPosition) {
        guard !closed else { return }
        let core = core
        WebRtcRuntime.queue.async { if !core.closed { core.feed.setPosition(position) } }
    }

    public func setAppActive(_ active: Bool) {
        guard !closed else { return }
        let core = core
        WebRtcRuntime.queue.async { if !core.closed { core.feed.setAppActive(active) } }
    }

    public func setVideoSurface(_ surface: AnyObject?, side: VideoSide) {
        guard !closed else { return }
        let core = core
        let renderer = (surface as? RTCVideoRenderer).map(SurfaceProxy.init)
        // The proxy this side had is detached here, on the main thread, before the new one is handed on: no frame is handed to a
        // view after the screen has let it go (a frame being delivered finishes). The core detaches what it replaces as well, which
        // does nothing twice.
        let replaced = side == .local ? localProxy : remoteProxy
        if side == .local { localProxy = renderer } else { remoteProxy = renderer }
        replaced?.detach()
        WebRtcRuntime.queue.async {
            guard !core.closed else { return }
            if side == .local { core.localRenderer = renderer } else { core.remoteRenderer = renderer }
            core.attachRenderers()
        }
    }

    public func diagnostics() async -> MediaDiagnostics? {
        guard !closed, let entries = try? await core.statistics() else { return nil }
        var reading = MediaStatistics.diagnostics(from: entries)
        reading.sendCryptor = core.sendState.value
        reading.receiveCryptor = core.receiveState.value
        reading.videoSendCryptor = core.videoSendState.value
        reading.videoReceiveCryptor = core.videoReceiveState.value
        reading.inboundVideoStreams = core.streamWatch.update(entries, now: Date())
        return reading
    }

    public func close() {
        guard !closed else { return }
        closed = true
        localProxy?.detach()
        remoteProxy?.detach()
        localProxy = nil
        remoteProxy = nil
        let core = core
        let channel = channel
        WebRtcRuntime.queue.async {
            core.teardown()
            channel.finish()
        }
    }

    private func open() throws {
        guard !closed else { throw MediaEngineError("the call's media is closed") }
    }
}

/// The engines of one process, on the one shared stack. Creating the first engine fixes the process-wide options.
@MainActor
public final class WebRtcMediaEngineFactory: MediaEngineFactory {
    private let testBuild: Bool
    private let audioSession: any CallAudioSession
    private let cameras: @MainActor () -> any CameraCapturing

    /// [testBuild]: true only in the builds made for the two-phone tests, which may ask for a ``MediaConfig`` that breaks a
    /// rule on purpose or uses the experimental DTLS trial. [audioSession] is prepared (category and mode set, manual audio on,
    /// nothing activated) before each engine is made. It is required: an engine made without one would let the stack open the
    /// microphone outside CallKit.
    public init(testBuild: Bool = false, audioSession: any CallAudioSession) {
        self.testBuild = testBuild
        self.audioSession = audioSession
        cameras = { DeviceCamera() }
    }

    /// The tests' own: a camera of their own, so that no real camera is opened.
    init(testBuild: Bool, audioSession: any CallAudioSession, cameras: @escaping @MainActor () -> any CameraCapturing) {
        self.testBuild = testBuild
        self.audioSession = audioSession
        self.cameras = cameras
    }

    public var suites: [MediaSuite] { WebRtcMediaEngine.supportedSuites }

    public func create(config: MediaConfig) throws -> any MediaEngine {
        // The check next to the dangerous code: whatever asked, a build that was not made for the phone tests makes no engine
        // that breaks a rule on purpose or uses the experimental DTLS trial.
        guard testBuild || config.plain else { throw MediaEngineError("a test configuration in a build that is not a test build") }
        audioSession.prepare()
        _ = try WebRtcRuntime.start(config)
        return WebRtcMediaEngine(config: config, camera: cameras())
    }
}
