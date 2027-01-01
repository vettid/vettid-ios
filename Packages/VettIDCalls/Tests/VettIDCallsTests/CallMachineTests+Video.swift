import Foundation
import Testing
import VettIDCrypto
@testable import VettIDVault
@testable import VettIDCalls

/// (C4, VAULT-MESSAGING 0.98.0 §10.10 "Media in an update", "Glare inside a call", "Video frames", "Nonce uniqueness of video";
/// ANDROID-PLAN §4 "Video in calls (C4)") Video in the call machine: a call with video from the start, video asked for and
/// dropped in a call, the prompt for the other member's video offer on the vault's clock, the camera, and the outcomes the
/// screens show.
extension CallMachineTests {
    nonisolated static let videoSdp = audioSdp + videoSection
    /// A reading of the statistics a day apart: a test that lets twelve hours go by does not run each second of them.
    nonisolated static let quietDiagnostics = CallTimings(diagnosticsEvery: .seconds(86_400))

    func videoOffer(_ id: String = callId, formTwo: Bool = true) -> SignalEvent { offer(id, formTwo: formTwo, media: .video) }

    /// An outgoing video call (form 2), answered with video and active.
    func activeVideoCaller(_ m: CallMachine) async throws -> FakeEngine {
        signalling.startResult = { PlacedCall(callId: callId, exp: at(45_000), formTwo: true) }
        m.callWithVideo("conn-1")
        await runCurrent()
        signalling.deliver(answerEvent(media: .video).0)
        await runCurrent()
        let e = engines.last
        await connect(e)
        #expect(try live(m).phase == .active && live(m).media == .video)
        return e
    }

    /// An incoming video call (form 2), answered with video and active.
    func activeVideoCallee(_ m: CallMachine) async throws -> FakeEngine {
        signalling.deliver(videoOffer())
        await runCurrent()
        m.answerWithVideo()
        await runCurrent()
        let e = engines.last
        await connect(e)
        #expect(try live(m).phase == .active && live(m).media == .video)
        return e
    }

    // MARK: video from the start

    @Test func aVideoCallIsPlacedWithVideoAndTheCameraStartsOnlyWhenTheAnswerHasVideo() async throws {
        let m = machine()
        signalling.startResult = { PlacedCall(callId: callId, exp: at(45_000), formTwo: true) }
        m.callWithVideo("conn-1")
        await runCurrent()
        let e = engines.last
        #expect(signalling.startedMedia == [.video] && e.offeredMedia == [.video] && camera.asked == 1)
        #expect(try live(m).media == .video && live(m).phase == .calling)
        // Nothing of the camera before the answer: the engine is told it is wanted, and starts it when the answer is applied.
        let (answer, keys) = answerEvent(media: .video)
        signalling.deliver(answer)
        await runCurrent()
        #expect(e.calls.first == "createOffer(video)" && e.calls.contains("acceptAnswer"))
        #expect(e.sendVideoKey == filled(32, 7) && e.receiveVideoKey == filled(32, 8), "the video keys go to the engine too")
        #expect(wiped(keys) && keys.sendVideo.allSatisfy { $0 == 0 } && keys.receiveVideo.allSatisfy { $0 == 0 })
        #expect(try live(m).media == .video && live(m).cameraOn && live(m).camera == .front && live(m).videoNotice == nil)
        #expect(e.cameraWanted)
    }

    @Test func aVideoCallAnsweredWithoutVideoIsAVoiceCallAndNoCameraStarts() async throws {
        let m = machine(timings: Self.quietDiagnostics)
        m.callWithVideo("conn-1")
        await runCurrent()
        let e = engines.last
        signalling.deliver(answerEvent(media: .audio).0)
        await runCurrent()
        #expect(try live(m).media == .audio && live(m).videoNotice == nil)
        #expect(!e.cameraWanted)
        // No 12 hours of video for a call that never had any.
        await connect(e)
        await advance(13 * 3_600_000)
        #expect(try live(m).phase == .active)
    }

    @Test func aVideoCallWithTheCameraNotAllowedGoesOutAsAVoiceCall() async throws {
        camera.allowed = false
        let m = machine()
        m.callWithVideo("conn-1")
        await runCurrent()
        let e = engines.last
        #expect(signalling.startedMedia == [.audio] && e.offeredMedia == [.audio])
        let l = try live(m)
        #expect(l.media == .audio && l.videoNotice?.kind == .cameraNotAllowed)
        m.clearVideoNotice()
        await runCurrent()
        #expect(try live(m).videoNotice == nil)
        // A voice call asks for nothing.
        let n = machine(FakeSignalling(), FakeEngines())
        n.call("conn-2")
        await runCurrent()
        #expect(camera.asked == 1)
    }

    @Test func aRingingVideoCallIsVideoAndIsAnsweredWithVideoOrVoiceOnly() async throws {
        let m = machine()
        signalling.deliver(videoOffer())
        await runCurrent()
        #expect(try live(m).phase == .incoming && live(m).media == .video)
        m.answerWithVideo()
        await runCurrent()
        let e = engines.last
        #expect(e.calls.first == "acceptOffer(video)" && e.answeredMedia == [.video] && camera.asked == 1)
        #expect(try live(m).media == .video && e.cameraWanted)
        #expect(e.sendVideoKey == filled(32, 7) && e.receiveVideoKey == filled(32, 8))

        // Voice only (also what CallKit's own Accept does): the video section is rejected and the camera never asked for.
        let s2 = FakeSignalling()
        let m2 = machine(s2, FakeEngines())
        s2.deliver(videoOffer())
        await runCurrent()
        m2.answer()
        await runCurrent()
        let e2 = try #require(m2.session?.engine as? FakeEngine)
        #expect(e2.answeredMedia == [.audio] && camera.asked == 1)
        #expect(try live(m2).media == .audio && !e2.cameraWanted)
    }

    @Test func anAnswerWithVideoWithTheCameraNotAllowedIsVoiceOnlyAndSaysSo() async throws {
        camera.allowed = false
        let m = machine()
        signalling.deliver(videoOffer())
        await runCurrent()
        m.answerWithVideo()
        await runCurrent()
        let e = engines.last
        #expect(e.answeredMedia == [.audio] && !e.cameraWanted)
        let l = try live(m)
        #expect(l.media == .audio && l.videoNotice?.kind == .cameraNotAllowed)
    }

    @Test func anAudioOfferIsNeverAnsweredWithVideo() async throws {
        let m = machine()
        signalling.deliver(offer())
        await runCurrent()
        #expect(try live(m).media == .audio)
        m.answerWithVideo()
        await runCurrent()
        let e = engines.last
        #expect(e.answeredMedia == [.audio] && camera.asked == 0 && !e.cameraWanted)
    }

    // MARK: glare at the start

    @Test func aLostGlareAnswersWithVideoOnlyWhenBothCallsAreVideo() async throws {
        for (lostVideo, winnerVideo) in [(true, true), (true, false), (false, true), (false, false)] {
            let s = FakeSignalling()
            let c = FakeCamera()
            let m = CallMachine(
                signalling: s, engines: engines, clock: clock, cameraAllowed: { await c.ask() }, cameras: { .both }
            )
            if lostVideo { m.callWithVideo("conn-1") } else { m.call("conn-1") }
            await runCurrent()
            s.deliver(.end(callId: callId, reason: CallReason.busy, supersededBy: glareId))
            await runCurrent()
            s.deliver(offer(glareId, media: winnerVideo ? .video : .audio))
            await runCurrent()
            let e = try #require(m.session?.engine as? FakeEngine)
            let both = lostVideo && winnerVideo
            #expect(e.answeredMedia == [both ? .video : .audio], "lost video \(lostVideo), winner video \(winnerVideo)")
            #expect(try live(m).media == (both ? .video : .audio))
            #expect(e.cameraWanted == both)
            m.hangUp()
            await runCurrent()
        }
    }

    // MARK: asking for video, and dropping it

    @Test func theVideoButtonAsksThePermissionSendsAVideoOfferAndTheCameraStartsWithTheVideoAnswer() async throws {
        let m = machine()
        let e = try await activeCaller(m)
        m.requestVideo()
        await runCurrent()
        #expect(camera.asked == 1)
        #expect(updateCalls(e) == ["createUpdateOffer(video, restart: false)"])
        #expect(signalling.updates.map(\.media) == ["video"] && signalling.updates[0].seq == 1)
        #expect(try live(m).videoRequest == .asking && live(m).media == .audio)
        #expect(!e.cameraWanted, "the camera starts when the answer has video")
        // A second tap while the offer is out asks nothing more.
        m.requestVideo()
        await runCurrent()
        #expect(signalling.updates.count == 1 && camera.asked == 1)
        signalling.deliver(peer(.answer, 1, media: "video", sdp: Self.videoSdp))
        await runCurrent()
        #expect(e.calls.last == "acceptUpdateAnswer(video)")
        let l = try live(m)
        #expect(l.media == .video && l.videoRequest == .none && l.videoNotice == nil && l.updateFailures == 0)
        #expect(e.cameraWanted)
    }

    @Test func aVideoOfferAnsweredWithAudioIsKeptVoiceOnlyAndNoCameraStarts() async throws {
        let m = machine()
        let e = try await activeCaller(m)
        m.requestVideo()
        await runCurrent()
        signalling.deliver(peer(.answer, 1, media: "audio"))
        await runCurrent()
        let l = try live(m)
        #expect(l.media == .audio && l.videoRequest == .none && l.videoNotice?.kind == .keptVoiceOnly && l.updateFailures == 0)
        #expect(!e.cameraWanted)
    }

    @Test func aVideoAnswerToAnAudioOfferIsNotUsedAndTheMemberIsToldTheCallCouldNotBeChanged() async throws {
        let paths = FakePaths()
        let m = machine(network: paths)
        let e = try await activeCaller(m)
        await networkChanged(paths)
        await advance(2001)
        signalling.deliver(peer(.answer, 1, media: "video", sdp: Self.videoSdp))
        await runCurrent()
        #expect(!e.calls.contains("acceptUpdateAnswer(video)"))
        #expect(try live(m).media == .audio && m.session?.update.failures == 1 && !e.cameraWanted)
    }

    @Test func theVideoButtonWithTheCameraNotAllowedSendsNothingAndSaysSo() async throws {
        camera.allowed = false
        let m = machine()
        let e = try await activeCaller(m)
        m.requestVideo()
        await runCurrent()
        #expect(signalling.updates.isEmpty && updateCalls(e).isEmpty)
        let l = try live(m)
        #expect(l.media == .audio && l.videoNotice?.kind == .cameraNotAllowed && l.videoRequest == .none)
    }

    @Test func voiceOnlySendsAnAudioOfferAtOnceAndNeedsNoConsent() async throws {
        let m = machine()
        let e = try await activeVideoCaller(m)
        m.dropVideo()
        await runCurrent()
        #expect(updateCalls(e) == ["createUpdateOffer(audio, restart: false)"])
        #expect(signalling.updates.map(\.media) == ["audio"])
        // This device has stopped its video as it made the offer: shown as a voice call now, the camera off.
        #expect(try live(m).media == .audio && e.videoCalls.last == "setCamera(false)")
        signalling.deliver(peer(.answer, 1, media: "audio"))
        await runCurrent()
        #expect(e.calls.last == "acceptUpdateAnswer(audio)")
        let l = try live(m)
        #expect(l.media == .audio && l.updateFailures == 0 && l.videoNotice == nil && l.videoRequest == .none)
        // Nothing to drop in a voice call.
        m.dropVideo()
        await runCurrent()
        #expect(signalling.updates.count == 1)
    }

    @Test func videoAddedAgainAfterADropIsAskedForAsBefore() async throws {
        let m = machine()
        let e = try await activeVideoCaller(m)
        m.setCamera(false)
        await runCurrent()
        m.dropVideo()
        await runCurrent()
        signalling.deliver(peer(.answer, 1, media: "audio"))
        await runCurrent()
        #expect(try live(m).cameraOn, "the switch is on again for the next video")
        m.requestVideo()
        await runCurrent()
        #expect(signalling.updates.map(\.media) == ["audio", "video"] && signalling.updates[1].seq == 2)
        signalling.deliver(peer(.answer, 2, media: "video", sdp: Self.videoSdp))
        await runCurrent()
        #expect(try live(m).media == .video && e.cameraWanted)
    }

    // MARK: the other member's video offer

    @Test func aVideoOfferToAVoiceCallIsPutToTheMemberUntilExpMinusFiveSecondsOnTheVaultsClock() async throws {
        let m = machine()
        let e = try await activeCallee(m)
        let received = clock.ms
        // 12 s on the vault's clock: the prompt lasts 7 s on this phone, whatever its clock says.
        signalling.deliver(peer(.offer, 1, media: "video", ahead: 12, sdp: Self.videoSdp))
        await runCurrent()
        #expect(try live(m).videoRequest == .peerAsks(until: at(received + 7000)))
        #expect(updateCalls(e).isEmpty && signalling.updates.isEmpty, "nothing is applied or answered while the member decides")
        #expect(!e.cameraWanted && camera.asked == 0, "the camera never turns on by itself")
        await advance(6990)
        #expect(signalling.updates.isEmpty)
        await advance(20)
        // The time-out answers `audio`.
        #expect(updateCalls(e) == ["prepareUpdateAnswer(audio)", "commitUpdateAnswer"])
        #expect(signalling.updates.map(\.media) == ["audio"] && signalling.updates[0].role == .answer)
        let l = try live(m)
        #expect(l.media == .audio && l.videoRequest == .none && l.videoNotice == nil && l.updateFailures == 0)
    }

    @Test func turnOnVideoAsksThePermissionAnswersVideoAndStartsTheCameraWhenTheVaultHasAcceptedTheAnswer() async throws {
        let m = machine()
        let e = try await activeCallee(m)
        let gate = Gate()
        signalling.updateReply = { _ in
            await gate.wait()
            return CallUpdateReply(exp: nil, now: nil)
        }
        signalling.deliver(peer(.offer, 1, media: "video", sdp: Self.videoSdp))
        await runCurrent()
        m.acceptVideo()
        await runCurrent()
        #expect(camera.asked == 1)
        #expect(updateCalls(e) == ["prepareUpdateAnswer(video)"])
        #expect(signalling.updates.map(\.media) == ["video"])
        #expect(try !e.cameraWanted && live(m).media == .audio, "the answer is not the local description before the vault's {}")
        gate.open()
        await runCurrent()
        #expect(updateCalls(e) == ["prepareUpdateAnswer(video)", "commitUpdateAnswer"])
        let l = try live(m)
        #expect(l.media == .video && l.videoRequest == .none && l.videoNotice == nil && e.cameraWanted)
    }

    @Test func notNowAnswersAudioAtOnce() async throws {
        let m = machine()
        let e = try await activeCallee(m)
        signalling.deliver(peer(.offer, 1, media: "video", sdp: Self.videoSdp))
        await runCurrent()
        m.declineVideo()
        await runCurrent()
        #expect(updateCalls(e) == ["prepareUpdateAnswer(audio)", "commitUpdateAnswer"])
        #expect(signalling.updates.map(\.media) == ["audio"])
        #expect(try live(m).media == .audio && live(m).videoRequest == .none && camera.asked == 0)
        // The countdown has nothing more to do.
        await advance(60_000)
        #expect(signalling.updates.count == 1)
    }

    @Test func aRefusedCameraPermissionAnswersAudioAndSaysSo() async throws {
        camera.allowed = false
        let m = machine()
        let e = try await activeCallee(m)
        signalling.deliver(peer(.offer, 1, media: "video", sdp: Self.videoSdp))
        await runCurrent()
        m.acceptVideo()
        await runCurrent()
        #expect(updateCalls(e) == ["prepareUpdateAnswer(audio)", "commitUpdateAnswer"])
        let l = try live(m)
        #expect(l.media == .audio && l.videoNotice?.kind == .cameraNotAllowed && !e.cameraWanted)
    }

    @Test func thePermissionDialogIsCountedInTheTimeOutAnswersAudioAndALateYesChangesNothing() async throws {
        let m = machine()
        let e = try await activeCallee(m)
        camera.hold()
        signalling.deliver(peer(.offer, 1, media: "video", sdp: Self.videoSdp))
        await runCurrent()
        m.acceptVideo()
        await runCurrent()
        #expect(try live(m).videoRequest != .none && updateCalls(e).isEmpty)
        await advance(25_001)
        #expect(updateCalls(e) == ["prepareUpdateAnswer(audio)", "commitUpdateAnswer"])
        #expect(signalling.updates.map(\.media) == ["audio"])
        camera.answer(true)
        await runCurrent()
        #expect(signalling.updates.count == 1 && updateCalls(e).count == 2)
        #expect(try live(m).media == .audio && !e.cameraWanted)
    }

    @Test func aVideoOfferThatNoOneAnswersInTimeIsDroppedWhenTheVaultsTimeIsOver() async throws {
        // The countdown's own time-out is the answer; if the engine were still busy at `exp`, the offer is let go.
        let m = machine()
        let e = try await activeCallee(m)
        let gate = Gate()
        e.prepareGate = gate
        signalling.deliver(peer(.offer, 1, media: "video", sdp: Self.videoSdp))
        await runCurrent()
        await advance(25_001)
        #expect(updateCalls(e) == ["prepareUpdateAnswer(audio)"])
        await advance(5001)
        gate.open()
        await runCurrent()
        #expect(try live(m).phase == .active && live(m).videoRequest == .none)
    }

    @Test func anOfferForAudioInAVideoCallIsAnsweredAtOnceAndTheMemberIsToldTheCallIsVoice() async throws {
        let m = machine()
        let e = try await activeVideoCallee(m)
        signalling.deliver(peer(.offer, 1, media: "audio", sdp: Self.audioSdp))
        await runCurrent()
        #expect(updateCalls(e) == ["prepareUpdateAnswer(audio)", "commitUpdateAnswer"])
        #expect(signalling.updates.map(\.media) == ["audio"] && camera.asked == 1, "no question, and no permission asked again")
        let l = try live(m)
        #expect(l.media == .audio && l.videoNotice?.kind == .switchedToVoice && l.videoRequest == .none && !e.cameraWanted)
    }

    @Test func anIceRestartOfferInAVideoCallIsAnsweredWithVideoWithoutAsking() async throws {
        let m = machine()
        let e = try await activeVideoCaller(m)
        signalling.deliver(peer(.offer, 1, media: "video", sdp: Self.videoSdp))
        await runCurrent()
        #expect(updateCalls(e) == ["prepareUpdateAnswer(video)", "commitUpdateAnswer"])
        let l = try live(m)
        #expect(l.media == .video && l.videoRequest == .none && e.cameraWanted)
    }

    @Test func aVideoOfferThatIsMoreThanSectionsAllowIsNotPutToTheMember() async throws {
        let m = machine()
        let e = try await activeCallee(m)
        let av1 = "m=video 9 UDP/TLS/RTP/SAVPF 96\r\na=rtpmap:96 AV1/90000\r\n"
        signalling.deliver(peer(.offer, 1, media: "video", sdp: Self.audioSdp + av1))
        await runCurrent()
        #expect(try live(m).videoRequest == .none && updateCalls(e).isEmpty)
    }

    // MARK: glare inside a call

    @Test func aCalleeWhoseLostOfferWasVideoAnswersTheCallersVideoOfferWithoutAskingAndDoesNotSendItsChangeAgain() async throws {
        let m = machine()
        let e = try await activeCallee(m)
        m.requestVideo()
        await runCurrent()
        #expect(roles(signalling) == ["offer 1"])
        signalling.deliver(peer(.offer, 1, media: "video", sdp: Self.videoSdp))
        await runCurrent()
        // No question, the answer is video, and the lost offer's change (video) is already there: nothing more is sent.
        #expect(updateCalls(e) == [
            "createUpdateOffer(video, restart: false)", "rollbackUpdate", "prepareUpdateAnswer(video)", "commitUpdateAnswer",
        ])
        #expect(roles(signalling) == ["offer 1", "answer 1"])
        let l = try live(m)
        #expect(l.media == .video && l.videoRequest == .none && e.cameraWanted && camera.asked == 1)
    }

    @Test func aCalleeWhoseLostOfferWasVideoIsAskedWhenTheCallersOfferIsNotVideoAndSendsItsVideoOfferAgain() async throws {
        let m = machine()
        let e = try await activeCallee(m)
        m.requestVideo()
        await runCurrent()
        // The caller's offer is an ICE restart (audio): answered, then the lost video offer goes out again.
        signalling.deliver(peer(.offer, 1, media: "audio", sdp: Self.audioSdp))
        await runCurrent()
        #expect(roles(signalling) == ["offer 1", "answer 1", "offer 2"])
        #expect(signalling.updates[2].media == "video")
        #expect(updateCalls(e).last == "createUpdateOffer(video, restart: false)")
    }

    @Test func aVideoOfferOfTheCallersWhileTheCalleesOwnOfferWasAudioIsAskedAsAnyOther() async throws {
        let paths = FakePaths()
        let m = machine(network: paths)
        let e = try await activeCallee(m)
        await networkChanged(paths)
        await advance(2001)
        signalling.deliver(peer(.offer, 1, media: "video", sdp: Self.videoSdp))
        await runCurrent()
        #expect(try live(m).videoRequest != .none && !updateCalls(e).contains("prepareUpdateAnswer(video)"))
    }

    // MARK: the camera

    @Test func theCameraSwitchesWithoutAnUpdateAndTheFrontCameraIsFirst() async throws {
        let m = machine()
        let e = try await activeVideoCaller(m)
        #expect(try live(m).cameraOn && live(m).camera == .front)
        m.setCamera(false)
        await runCurrent()
        #expect(try live(m).cameraOn == false && !e.cameraWanted && live(m).media == .video)
        m.setCamera(true)
        await runCurrent()
        #expect(e.cameraWanted)
        m.switchCamera()
        await runCurrent()
        #expect(try live(m).camera == .rear && e.cameraPosition == .rear)
        // The engine says which one it is in fact using: the phone has no rear camera.
        e.emit(.camera(.front))
        await runCurrent()
        #expect(try live(m).camera == .front)
        m.switchCamera()
        await runCurrent()
        #expect(try live(m).camera == .rear)
        #expect(signalling.updates.isEmpty && updateCalls(e).isEmpty, "no update for any of it")
    }

    @Test func theAppGoingToTheBackgroundAndComingBackIsToldToTheEngineOfThisCallAndTheNextOne() async throws {
        let m = machine()
        let e = try await activeVideoCaller(m)
        m.setAppActive(false)
        await runCurrent()
        #expect(!e.appActive)
        m.setAppActive(true)
        await runCurrent()
        #expect(e.appActive)
        m.setAppActive(false)
        await runCurrent()
        m.hangUp()
        await runCurrent()
        m.call("conn-1")
        await runCurrent()
        #expect(!engines.last.appActive, "an engine made while the app is in the background is told so")
    }

    // MARK: the 12 hours, and the rules that end a call

    @Test func aCallThatCarriedVideoEndsWithAHangUpTwelveHoursAfterItsAnswer() async throws {
        let m = machine(timings: Self.quietDiagnostics)
        let e = try await activeCaller(m)
        let answeredAt = clock.ms
        // Video added by update: 12 hours still count from the answer.
        await advance(3_600_000)
        m.requestVideo()
        await runCurrent()
        signalling.deliver(peer(.answer, 1, media: "video", sdp: Self.videoSdp))
        await runCurrent()
        #expect(try live(m).media == .video)
        await advance(answeredAt + 12 * 3_600_000 - clock.ms - 1000)
        #expect(try live(m).phase == .active)
        await advance(1001)
        let end = try ended(m)
        #expect(end.reason == .hungUp && signalling.sent.contains("end(\(callId), hangup)"))
        #expect(e.closed)
    }

    @Test func aVideoCallFromTheStartEndsTwelveHoursAfterTheAnswerNotAfterTheTap() async throws {
        let m = machine(timings: Self.quietDiagnostics)
        signalling.startResult = { PlacedCall(callId: callId, exp: at(45_000), formTwo: true) }
        m.callWithVideo("conn-1")
        await runCurrent()
        engines.last.emit(.localCandidate(candidate(1)))
        await advance(30_000)
        signalling.deliver(answerEvent(media: .video).0)
        await runCurrent()
        let answeredAt = clock.ms
        await connect(engines.last)
        await advance(answeredAt + 12 * 3_600_000 - clock.ms - 1000)
        #expect(try live(m).phase == .active)
        await advance(1001)
        #expect(try ended(m).reason == .hungUp && signalling.sent.contains("end(\(callId), hangup)"))
    }

    @Test func moreThanOneVideoStreamAtOnceEndsTheCallAsNotEncrypted() async throws {
        let m = machine()
        let e = try await activeVideoCaller(m)
        e.videoStreams = 1
        await advance(2000)
        #expect(try live(m).phase == .active)
        e.videoStreams = 2
        await advance(2000)
        #expect(try ended(m).reason == .notEncrypted && signalling.sent.contains("end(\(callId), not_encrypted)"))
    }

    @Test func aVideoCryptorFailureEndsTheCallLikeAnAudioOne() async throws {
        for state in [CryptorState.decryptionFailed, .encryptionFailed, .internalError, .unknown] {
            let s = FakeSignalling()
            let m = machine(s, FakeEngines())
            s.startResult = { PlacedCall(callId: callId, exp: at(45_000), formTwo: true) }
            m.callWithVideo("conn-1")
            await runCurrent()
            s.deliver(answerEvent(media: .video).0)
            await runCurrent()
            let e = try #require(m.session?.engine as? FakeEngine)
            await connect(e)
            e.emit(.videoCryptor(.receive, state))
            await runCurrent()
            #expect(try ended(m).reason == .notEncrypted, "\(state)")
            #expect(s.sent.contains("end(\(callId), not_encrypted)"))
        }
        // A missing key counts once the keys are set and the call is active; `ok` and `new` never.
        let s = FakeSignalling()
        let m = machine(s, FakeEngines())
        s.startResult = { PlacedCall(callId: callId, exp: at(45_000), formTwo: true) }
        m.callWithVideo("conn-1")
        await runCurrent()
        s.deliver(answerEvent(media: .video).0)
        await runCurrent()
        let e = try #require(m.session?.engine as? FakeEngine)
        e.emit(.videoCryptor(.send, .missingKey))
        await runCurrent()
        #expect(try live(m).phase == .connecting, "not while the call is not active")
        await connect(e)
        e.emit(.videoCryptor(.send, .ok))
        e.emit(.videoCryptor(.receive, .new))
        await runCurrent()
        #expect(try live(m).phase == .active)
        e.emit(.videoCryptor(.send, .missingKey))
        await runCurrent()
        #expect(try ended(m).reason == .notEncrypted)
    }
}
