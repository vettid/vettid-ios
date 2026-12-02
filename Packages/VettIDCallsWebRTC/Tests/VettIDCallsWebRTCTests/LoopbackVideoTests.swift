import Foundation
import Testing
import VettIDCalls
import VettIDCrypto
@preconcurrency import WebRTC
@testable import VettIDCallsWebRTC

/// (C4, VAULT-MESSAGING 0.98.0 §10.10 "Sections", "Video frames", "Nonce uniqueness of video", "Bandwidth", rules 2 and 3) Video on
/// the real stack: two engines in one process, a synthetic camera on each, DTLS-SRTP on. Serialized: one stack.
@Suite(.serialized) @MainActor
struct LoopbackVideoTests {
    private func videoCall(answering: CallMediaKind? = nil) async throws -> LoopbackCall {
        let call = try LoopbackCall()
        try await call.connect(
            suiteA: .aes128Gcm, suiteB: .aes128Gcm, kCaller: randomKey(), kCallee: randomKey(), media: .video, answering: answering
        )
        return call
    }

    private func audioCall() async throws -> LoopbackCall {
        let call = try LoopbackCall()
        try await call.connect(suiteA: .aes128Gcm, suiteB: .aes128Gcm, kCaller: randomKey(), kCallee: randomKey())
        let flowing = await call.wait {
            guard let a = await call.a.diagnostics(), let b = await call.b.diagnostics() else { return false }
            return a.packetsReceived > 20 && b.packetsReceived > 20
        }
        #expect(flowing)
        return call
    }

    /// The lines of the video section of [sdp], or [] for none.
    static func videoBlock(_ sdp: String) -> [String] {
        var block: [String] = []
        var inside = false
        for line in sdp.components(separatedBy: "\r\n") {
            if line.hasPrefix("m=") { inside = line.hasPrefix("m=video") }
            if inside { block.append(line) }
        }
        return block
    }

    /// The media sections of [sdp] in order, each as (kind, port, mid).
    struct Section { var kind: String, port: String, mid: String }

    static func sections(_ sdp: String) -> [Section] {
        var out: [Section] = []
        for line in sdp.components(separatedBy: "\r\n") {
            if line.hasPrefix("m=") {
                let parts = line.dropFirst(2).split(separator: " ").map(String.init)
                out.append(Section(kind: parts[0], port: parts[1], mid: ""))
            } else if line.hasPrefix("a=mid:"), !out.isEmpty {
                out[out.count - 1].mid = String(line.dropFirst("a=mid:".count))
            }
        }
        return out
    }

    static func codecs(_ block: [String]) -> [String] {
        block.filter { $0.hasPrefix("a=rtpmap:") }.map { $0.split(separator: " ")[1].split(separator: "/")[0].lowercased() }
    }

    private func videoFlows(_ call: LoopbackCall) async -> Bool {
        await call.wait {
            guard let a = await call.a.diagnostics(), let b = await call.b.diagnostics() else { return false }
            return a.videoPacketsReceived > 10 && b.videoPacketsReceived > 10
        }
    }

    private func liveVideoCount(_ engine: WebRtcMediaEngine) async throws -> Int {
        try await engine.core.onQueue { core in
            (core.connection?.transceivers ?? []).filter { $0.mediaType == .video && !$0.isStopped }.count
        }
    }

    // MARK: codecs and sections

    /// The stack's own SDP after the codec preferences: printed so that the m=video block is on record, and checked.
    /// Rule 2 on the answering side: the offer's video section is given to the transceiver made for it (as the audio's), so that its
    /// cryptors exist and are enabled before the offer is applied, and nothing has to be moved after.
    @Test func theOffersVideoSectionTakesTheTransceiverMadeForItOnTheAnsweringSide() async throws {
        let call = try await videoCall(answering: .video)
        defer { call.close() }
        for engine in [call.a, call.b] {
            let state = try await engine.core.onQueue { core in
                (core.moved, core.videoMoved, core.videoSenderCryptor?.enabled == true, core.videoReceiverCryptor?.enabled == true)
            }
            #expect(!state.0 && !state.1 && state.2 && state.3, "moved \(state.0) videoMoved \(state.1)")
        }
    }

    /// Closing lets go of the video cryptors (and their observers) with the audio's, and of the video track.
    @Test func closingLetsGoOfTheVideoCryptorsAsOfTheAudiosAndTheTrack() async throws {
        let call = try await videoCall(answering: .video)
        for engine in [call.a, call.b] {
            let before = try await engine.core.onQueue { core in core.videoSenderCryptor != nil && core.videoReceiverCryptor != nil }
            #expect(before)
        }
        call.close()
        for engine in [call.a, call.b] {
            let core = engine.core
            // The teardown runs on the stack's queue.
            for _ in 0..<50 where core.videoSenderCryptor != nil || core.senderCryptor != nil {
                try await Task.sleep(for: .milliseconds(100))
            }
            #expect(core.videoSenderCryptor == nil && core.videoReceiverCryptor == nil)
            #expect(core.videoSendObserver == nil && core.videoReceiveObserver == nil && core.videoTrack == nil)
            #expect(core.senderCryptor == nil && core.receiverCryptor == nil)
        }
    }

    @Test func aVideoCallOffersAndAnswersOnlyVp8H264AndTheirRepairFormats() async throws {
        let call = try await videoCall()
        defer { call.close() }
        for (who, sdp) in [("offer", call.offer), ("answer", call.answer)] {
            let block = Self.videoBlock(sdp)
            print("m=video block of the \(who):\n" + block.joined(separator: "\n"))
            #expect(!block.isEmpty && block[0].hasPrefix("m=video 9 "), "\(who)")
            let names = Self.codecs(block)
            #expect(Set(names).isSubset(of: ["vp8", "h264", "rtx", "red", "ulpfec"]), "\(who): \(names)")
            #expect(names.first == "vp8", "VP8 first")
            #expect(names.contains("h264"))
            #expect(!sdp.lowercased().contains("vp9") && !sdp.lowercased().contains("av1") && !sdp.lowercased().contains("flexfec"))
            #expect(!block.contains { $0.hasPrefix("a=simulcast") || $0.hasPrefix("a=rid") })
            // The second section, after the audio one, and it passes "Sections" for a video call.
            #expect(Self.sections(sdp).map(\.kind) == ["audio", "video"])
            try CallMedia.requireUpdateSections(sdp, media: "video")
        }
        try CallMedia.requireCallSections(call.offer, media: "video")
        try CallMedia.requireAnswerSections(call.answer, offered: "video")
        #expect(CallMedia.answeredMedia(call.answer) == "video")
    }

    @Test func aVideoOfferAnsweredWithoutVideoHasItsSectionRejectedAndNoVideoFlows() async throws {
        let call = try await videoCall(answering: .audio)
        defer { call.close() }
        #expect(Self.sections(call.answer).map(\.kind) == ["audio", "video"] && Self.sections(call.answer)[1].port == "0")
        #expect(CallMedia.answeredMedia(call.answer) == "audio")
        try CallMedia.requireAnswerSections(call.answer, offered: "video")
        // The caller's stack stops its rejected section: its cryptors and its track go, and the audio flows on its own.
        let flowing = await call.wait {
            guard let a = await call.a.diagnostics(), let b = await call.b.diagnostics() else { return false }
            return a.packetsReceived > 20 && b.packetsReceived > 20
        }
        #expect(flowing)
        for engine in [call.a, call.b] {
            #expect(try await liveVideoCount(engine) == 0)
            let reading = try #require(await engine.diagnostics())
            #expect(reading.videoPacketsSent == 0 && reading.videoPacketsReceived == 0 && reading.inboundVideoStreams == 0)
        }
        #expect(try await call.a.core.onQueue { $0.videoSenderCryptor == nil && $0.videoTrack == nil })
    }

    // MARK: frames

    @Test func videoFramesAreEncryptedUnderTheVideoKeysAndShownOnTheOtherSide() async throws {
        let call = try await videoCall()
        defer { call.close() }
        let localA = FrameSink(), remoteA = FrameSink(), remoteB = FrameSink()
        call.a.setVideoSurface(localA, side: .local)
        call.a.setVideoSurface(remoteA, side: .remote)
        call.b.setVideoSurface(remoteB, side: .remote)
        call.a.setCamera(true)
        call.b.setCamera(true)
        #expect(await videoFlows(call), "A \(call.heardA.summary); B \(call.heardB.summary)")
        let shown = await call.wait { remoteA.count > 5 && remoteB.count > 5 && remoteA.lastLuma > 150 && remoteB.lastLuma > 150 }
        #expect(shown, "A sees \(remoteA.count) at luma \(remoteA.lastLuma); B sees \(remoteB.count) at luma \(remoteB.lastLuma)")
        #expect(localA.count > 0, "the self-view is fed")
        for engine in [call.a, call.b] {
            let reading = try #require(await engine.diagnostics())
            #expect(reading.videoSendCryptor == .ok && reading.videoReceiveCryptor == .ok)
            #expect(reading.sendCryptor == .ok && reading.receiveCryptor == .ok)
            #expect(reading.inboundVideoStreams == 1)
            #expect(reading.videoSendCodec.lowercased() == "video/vp8" && reading.videoReceiveCodec.lowercased() == "video/vp8")
        }
        for heard in [call.heardA, call.heardB] {
            let failures = heard.events.contains { event in
                if case .videoCryptor(_, let state) = event { return state == .decryptionFailed || state == .encryptionFailed }
                return false
            }
            #expect(!failures)
        }
        // The camera of each phone was asked for the front camera first, and only once the call had video.
        #expect(call.cameraA.positions.first == .front && call.cameraB.positions.first == .front)
    }

    @Test func aWrongVideoKeyOnOneSideIsAVideoDecryptionFailureThatTheEngineReports() async throws {
        let call = try LoopbackCall(callerFaults: MediaFaults(wrongSendKey: true))
        defer { call.close() }
        try await call.connect(suiteA: .aes128Gcm, suiteB: .aes128Gcm, kCaller: randomKey(), kCallee: randomKey(), media: .video)
        call.a.setCamera(true)
        let failed = await call.wait {
            call.heardB.events.contains { if case .videoCryptor(.receive, .decryptionFailed) = $0 { true } else { false } }
        }
        #expect(failed, "B \(call.heardB.summary)")
    }

    @Test func withTheCameraOffBlackFramesFlowOnTheEnabledTrackAndTheCryptorsStayOn() async throws {
        let call = try await videoCall()
        defer { call.close() }
        let seenByB = FrameSink()
        call.b.setVideoSurface(seenByB, side: .remote)
        // The camera is off until the member turns it on: black frames, at low rate and the camera's size.
        #expect(await videoFlows(call))
        let black = await call.wait { seenByB.count > 3 }
        #expect(black)
        #expect(seenByB.lastLuma < 40, "black: luma \(seenByB.lastLuma)")
        // The camera's size, 16:9, which the encoder may scale down at the start of a call while its estimate of the path is low.
        let size = seenByB.lastSize
        #expect(size.width * 9 == size.height * 16 && size.width <= CGFloat(LocalVideoFeed.width), "\(size)")
        #expect(call.cameraA.positions.isEmpty && !call.cameraA.running)
        let enabled = try await call.a.core.onQueue {
            [$0.videoTrack?.isEnabled, $0.videoSenderCryptor?.enabled, $0.videoReceiverCryptor?.enabled]
        }
        #expect(enabled == [true, true, true])
        // The camera on: its picture; off again: black, with the same cryptors.
        call.a.setCamera(true)
        #expect(await call.wait { seenByB.lastLuma > 150 })
        #expect(call.cameraA.running)
        call.a.setCamera(false)
        #expect(await call.wait { seenByB.lastLuma < 40 })
        #expect(!call.cameraA.running)
        let after = try await call.a.core.onQueue { ($0.videoTrack?.isEnabled, $0.videoSenderCryptor?.enabled) }
        #expect(after.0 == true && after.1 == true)
        let reading = try #require(await call.a.diagnostics())
        #expect(reading.videoSendCryptor == .ok)
    }

    @Test func theCameraStopsInTheBackgroundAndKeepsSendingBlackAndStartsAgainOnReturn() async throws {
        let call = try await videoCall()
        defer { call.close() }
        let seenByB = FrameSink()
        call.b.setVideoSurface(seenByB, side: .remote)
        call.a.setCamera(true)
        #expect(await call.wait { seenByB.lastLuma > 150 })
        call.a.setAppActive(false)
        #expect(await call.wait { seenByB.lastLuma < 40 })
        #expect(!call.cameraA.running)
        call.a.setAppActive(true)
        #expect(await call.wait { seenByB.lastLuma > 150 })
        #expect(call.cameraA.running)
        // Switching cameras is no update: the source restarts on the other camera, and the engine says which it is.
        call.a.setCameraPosition(.rear)
        #expect(await call.wait { call.cameraA.positions.last == .rear })
        #expect(await call.wait { call.heardA.events.contains { if case .camera(.rear) = $0 { true } else { false } } })
        call.cameraA.hasRear = false
        call.a.setCameraPosition(.rear)
        #expect(await call.wait { call.heardA.events.contains { if case .camera(.front) = $0 { true } else { false } } })
    }

    @Test func aCameraThatFailsWhileTheAppIsInFrontStopsAndBlackFramesGoOnAndTheCallToo() async throws {
        let call = try await videoCall()
        defer { call.close() }
        let seenByB = FrameSink()
        call.b.setVideoSurface(seenByB, side: .remote)
        call.a.setCamera(true)
        #expect(await call.wait { seenByB.lastLuma > 150 })
        call.cameraA.fail()
        #expect(await call.wait { call.heardA.events.contains { if case .cameraFailed = $0 { true } else { false } } })
        // The camera is stopped, the other side sees black, and the call's media goes on with its cryptors.
        #expect(await call.wait { seenByB.lastLuma < 40 })
        #expect(!call.cameraA.running)
        let reading = try #require(await call.a.diagnostics())
        #expect(reading.videoSendCryptor == .ok)
        // It stays off until the member turns it on.
        call.a.setAppActive(false)
        call.a.setAppActive(true)
        call.a.setCamera(true)
        #expect(await call.wait { seenByB.lastLuma > 150 })
    }

    @Test func aFailureHandledAfterTheCameraWasTurnedOffAndOnAgainDoesNotKillTheNewStart() async throws {
        let call = try await videoCall()
        defer { call.close() }
        let seenByB = FrameSink()
        call.b.setVideoSurface(seenByB, side: .remote)
        call.a.setCamera(true)
        #expect(await call.wait { seenByB.lastLuma > 150 })
        let old = call.cameraA.lastToken
        call.a.setCamera(false)
        #expect(await call.wait { !call.cameraA.running })
        call.a.setCamera(true)
        #expect(await call.wait { call.cameraA.running && call.cameraA.lastToken != old })
        // The old start's failure reaches the feed only now.
        call.cameraA.fail(token: old)
        call.a.setCameraPosition(.rear)
        #expect(await call.wait { call.cameraA.positions.last == .rear })
        #expect(call.cameraA.running)
        #expect(await call.wait { seenByB.lastLuma > 150 })
        #expect(!call.heardA.events.contains { if case .cameraFailed = $0 { true } else { false } })
    }

    @Test func aFailureRightAfterTheStartIsNotDroppedAsStale() async throws {
        let call = try await videoCall()
        defer { call.close() }
        call.cameraA.failRightAfterStart = true
        call.a.setCamera(true)
        #expect(await call.wait { call.heardA.events.contains { if case .cameraFailed = $0 { true } else { false } } })
        #expect(await call.wait { !call.cameraA.running })
    }

    /// A camera error that comes while a switch is still starting is the running camera's own: told, and the camera stopped.
    @Test func aFailureDuringASwitchIsNotDroppedAsStale() async throws {
        let call = try await videoCall()
        defer { call.close() }
        let seenByB = FrameSink()
        call.b.setVideoSurface(seenByB, side: .remote)
        call.a.setCamera(true)
        #expect(await call.wait { seenByB.lastLuma > 150 })
        let old = call.cameraA.lastToken
        call.cameraA.holdCompletion = true
        call.a.setCameraPosition(.rear)
        #expect(await call.wait { call.cameraA.positions.last == .rear })
        call.cameraA.fail(token: old)
        #expect(await call.wait { call.heardA.events.contains { if case .cameraFailed = $0 { true } else { false } } })
        call.cameraA.finishHeldStart()
        #expect(await call.wait { !call.cameraA.running && seenByB.lastLuma < 40 })
    }

    /// Two switches in a row, both still starting: a failure of the later start is the camera's own (tokens only grow), told and stopped.
    @Test func aFailureAfterTwoHeldSwitchesIsNotDroppedAsStale() async throws {
        let call = try await videoCall()
        defer { call.close() }
        let seenByB = FrameSink()
        call.b.setVideoSurface(seenByB, side: .remote)
        call.a.setCamera(true)
        #expect(await call.wait { seenByB.lastLuma > 150 })
        call.cameraA.holdCompletion = true
        call.a.setCameraPosition(.rear)
        call.a.setCameraPosition(.front)
        #expect(await call.wait { call.cameraA.positions.count >= 3 })
        call.cameraA.fail(token: call.cameraA.lastToken)
        #expect(await call.wait { call.heardA.events.contains { if case .cameraFailed = $0 { true } else { false } } })
        call.cameraA.finishHeldStart()
        #expect(await call.wait { !call.cameraA.running && seenByB.lastLuma < 40 })
    }

    /// A double tap on Switch camera: the second switch supersedes the first, and the first's failure (as the stack may report for a
    /// switch still in progress) is not the camera failing. No failure is told, and the camera runs at the second position.
    @Test func aDoubleTapOnSwitchCameraSupersedesTheFirstSwitchWithoutAFailure() async throws {
        let call = try await videoCall()
        defer { call.close() }
        let seenByB = FrameSink()
        call.b.setVideoSurface(seenByB, side: .remote)
        call.a.setCamera(true)
        #expect(await call.wait { seenByB.lastLuma > 150 })
        let before = call.cameraA.positions.count
        call.cameraA.failNextStart = true
        call.a.setCameraPosition(.rear)
        call.a.setCameraPosition(.front)
        // A round trip through the engine's queue: both switches and the first one's completion are handled before this returns.
        _ = await call.a.diagnostics()
        #expect(await call.wait { call.cameraA.positions.count >= before + 2 })
        #expect(await call.wait { call.cameraA.running && seenByB.lastLuma > 150 }, "the camera runs on")
        #expect(call.cameraA.positions.last == .front)
        #expect(!call.heardA.events.contains { if case .cameraFailed = $0 { true } else { false } }, "a superseded switch is no failure")
    }

    /// A switch that fails leaves the old camera running in the stack: it is stopped, and the failure is told like any other (Camera
    /// shows off in the machine, and the line shows). No real frame goes on; the member can turn the camera on again.
    @Test func aFailedSwitchStopsTheOldCameraAndIsToldAsAFailure() async throws {
        let call = try await videoCall()
        defer { call.close() }
        let seenByB = FrameSink()
        call.b.setVideoSurface(seenByB, side: .remote)
        call.a.setCamera(true)
        #expect(await call.wait { seenByB.lastLuma > 150 })
        let stops = call.cameraA.stopCount
        call.cameraA.failNextStart = true
        call.a.setCameraPosition(.rear)
        #expect(await call.wait { call.heardA.events.contains { if case .cameraFailed = $0 { true } else { false } } })
        #expect(call.cameraA.stopCount > stops && !call.cameraA.running, "the old camera is stopped")
        #expect(await call.wait { seenByB.lastLuma < 40 }, "only black frames from now")
        // Camera off stays off; on again works.
        call.a.setCamera(true)
        #expect(await call.wait { call.cameraA.running && seenByB.lastLuma > 150 })
        let failures = call.heardA.events.filter { if case .cameraFailed = $0 { true } else { false } }.count
        #expect(failures == 1, "told once")
    }

    /// A failure that lands as the app leaves the foreground (after the app stopped the camera) is the camera's own: it is told, and
    /// the camera does not start again by itself on return.
    @Test func aFailureThatLandsAfterTheAppStoppedTheCameraIsToldNotLost() async throws {
        let call = try await videoCall()
        defer { call.close() }
        let seenByB = FrameSink()
        call.b.setVideoSurface(seenByB, side: .remote)
        call.a.setCamera(true)
        #expect(await call.wait { seenByB.lastLuma > 150 })
        call.a.setAppActive(false)
        #expect(await call.wait { !call.cameraA.running })
        call.cameraA.fail(whileStopped: true)
        #expect(await call.wait { call.heardA.events.contains { if case .cameraFailed = $0 { true } else { false } } })
        let starts = call.cameraA.positions.count
        call.a.setAppActive(true)
        call.a.setCameraPosition(.rear)
        // A round trip through the engine's queue: everything asked is handled before this returns.
        _ = await call.a.diagnostics()
        #expect(await call.wait { seenByB.lastLuma < 40 })
        #expect(!call.cameraA.running && call.cameraA.positions.count == starts, "off until the member turns it on: no start")
    }

    /// Rule 3: the other side's `a=ssrc:` and `a=ssrc-group:` lines are removed from the video section too, so that the receiver's
    /// decryption is the section's default and covers every stream.
    @Test func theOtherSidesVideoSsrcLinesNeverReachTheStack() async throws {
        let call = try await videoCall()
        defer { call.close() }
        #expect(call.offer.contains("a=ssrc-group:FID") && call.answer.contains("a=ssrc-group:FID"), "both sides announced them")
        for engine in [call.a, call.b] {
            let remote = await call.remoteSdp(of: engine)
            #expect(remote.contains("m=video") && !remote.contains("a=ssrc"))
        }
    }

    /// The call held for the key confirmation sends no camera picture: black frames until the first frame has decrypted.
    @Test func aCallHeldForTheKeyConfirmationStartsNoCameraUntilItIsLifted() async throws {
        let call = try await videoCall()
        defer { call.close() }
        let seenB = FrameSink()
        call.b.setVideoSurface(seenB, side: .remote)
        call.a.setHeld(true)
        call.a.setCamera(true)
        #expect(await call.wait { seenB.count > 3 && seenB.lastLuma < 40 })
        #expect(call.cameraA.positions.isEmpty)
        call.a.setHeld(false)
        #expect(await call.wait { seenB.lastLuma > 150 })
        #expect(call.cameraA.running)
    }

    @Test func theVideoSenderIsLimitedToTwoMegabitsASecond() async throws {
        let call = try await videoCall()
        defer { call.close() }
        for engine in [call.a, call.b] {
            let limit = try await engine.core.onQueue { core in
                core.liveVideo?.sender.parameters.encodings.map { $0.maxBitrateBps?.intValue }
            }
            #expect(limit == [2_000_000])
        }
    }

    /// Rule 2: every live video section carries its cryptors, and the check counts audio and video apart.
    @Test func theCheckThatNoMediaIsOutsideTheCryptorsCountsAudioAndVideoApart() async throws {
        let call = try await videoCall()
        defer { call.close() }
        try await call.a.core.onQueue { core in try core.requireAllMediaEncrypted() }
        try await call.b.core.onQueue { core in try core.requireAllMediaEncrypted() }
        // A video section without cryptors, or with them off, is media in the clear.
        await #expect(throws: MediaNotEncryptedError.self) {
            try await call.a.core.onQueue { core in
                core.videoSenderId = "another sender"
                try core.requireAllMediaEncrypted()
            }
        }
        try await call.b.core.onQueue { core in
            core.videoReceiverCryptor?.enabled = false
            #expect(throws: MediaNotEncryptedError.self) { try core.requireAllMediaEncrypted() }
            core.videoReceiverCryptor?.enabled = true
        }
    }

    // MARK: a frame under the wrong key

    /// An audio frame opens only under `k_dir` and a video frame only under `k_dir_video`: the engine's one key provider holds the
    /// four keys, and what it encrypts for a participant opens under that participant's frame key and under no other.
    @Test func anAudioFrameOpensOnlyUnderTheAudioKeyAndAVideoFrameOnlyUnderTheVideoKey() async throws {
        let engine = try #require(try testFactory(testBuild: true).create(config: MediaConfig()) as? WebRtcMediaEngine)
        defer { engine.close() }
        _ = try await engine.createOffer(suite: .aes256Gcm, media: .video)
        let keys = (0..<4).map { _ in randomKey() }
        var send = keys[0], receive = keys[1], sendVideo = keys[2], receiveVideo = keys[3]
        try await engine.setKeys(.aes256Gcm, send: &send, receive: &receive, sendVideo: &sendVideo, receiveVideo: &receiveVideo)
        #expect(send.allSatisfy { $0 == 0 } && sendVideo.allSatisfy { $0 == 0 }, "the copies are wiped")
        let provider = try #require(try await engine.core.onQueue { $0.provider })
        let cryptor = try #require(RTCDataPacketCryptor(algorithm: .aesGcm, keyProvider: provider))
        let message = Array("a frame".utf8)
        func sealed(_ participant: String) throws -> [UInt8] {
            let packet = try #require(cryptor.encrypt(participant, keyIndex: 0, data: Data(message)))
            return Array(packet.data) + Array(packet.iv) + [UInt8(CallFrames.ivSize), UInt8(packet.keyIndex)]
        }
        let frameKeys = try keys.map { try CallFrames.frameKey($0, suite: .aes256Gcm) }
        // `send` and `send-video` are the participants whose keys are k_dir and k_dir_video of this device's sending direction.
        let audio = try sealed("send"), video = try sealed("send-video")
        #expect(CallFrames.open(frameKey: frameKeys[0], sealed: audio, clearBytes: 0) == message)
        #expect(CallFrames.open(frameKey: frameKeys[2], sealed: video, clearBytes: 0) == message)
        #expect(CallFrames.open(frameKey: frameKeys[2], sealed: audio, clearBytes: 0) == nil, "audio under the video key")
        #expect(CallFrames.open(frameKey: frameKeys[0], sealed: video, clearBytes: 0) == nil, "video under the audio key")
        for other in [1, 3] {
            #expect(CallFrames.open(frameKey: frameKeys[other], sealed: audio, clearBytes: 0) == nil)
            #expect(CallFrames.open(frameKey: frameKeys[other], sealed: video, clearBytes: 0) == nil)
        }
    }
}

/// A surface that says on which thread it is deallocated: a UIKit view must go on the main thread.
final class DeinitWatcher: NSObject, RTCVideoRenderer, @unchecked Sendable {
    let onDeinit: @Sendable (Bool) -> Void
    init(_ onDeinit: @escaping @Sendable (Bool) -> Void) { self.onDeinit = onDeinit }
    deinit { onDeinit(Thread.isMainThread) }
    func setSize(_ size: CGSize) {}
    /// Takes a few milliseconds, so that a frame is likely in flight when the engine replaces, clears or closes the surface.
    func renderFrame(_ frame: RTCVideoFrame?) { Thread.sleep(forTimeInterval: 0.004) }
}

extension LoopbackVideoTests {
    @Test func aSurfaceTheEngineLetsGoIsDeallocatedOnTheMainThreadAfterAClearAndAfterTheTeardown() async throws {
        let call = try await videoCall()
        let results = Guarded<[Bool]>([])
        func watcher() -> DeinitWatcher { DeinitWatcher { main in results.update { $0.append(main) } } }
        // Replaced and cleared while attached.
        call.a.setVideoSurface(watcher(), side: .remote)
        call.a.setVideoSurface(watcher(), side: .local)
        #expect(await call.wait { call.a.core.attachedRemoteIsSet && call.a.core.attachedLocalIsSet })
        call.a.setVideoSurface(nil, side: .remote)
        call.a.setVideoSurface(watcher(), side: .local)
        #expect(await call.wait { results.value.count == 2 })
        // Still held at the teardown.
        call.close()
        #expect(await call.wait { results.value.count == 3 }, "\(results.value)")
        #expect(results.value.allSatisfy { $0 }, "every surface is let go on the main thread: \(results.value)")
    }
}

extension WebRtcMediaCore {
    var attachedLocalIsSet: Bool { WebRtcRuntime.queue.sync { attachedLocal != nil } }
    var attachedRemoteIsSet: Bool { WebRtcRuntime.queue.sync { attachedRemote != nil } }
}
