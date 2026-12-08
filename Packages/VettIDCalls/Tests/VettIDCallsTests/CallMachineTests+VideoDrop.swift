import Foundation
import Testing
import VettIDCrypto
@testable import VettIDCalls
@testable import VettIDVault

/// (C4, VAULT-MESSAGING 0.98.0 §10.10 "Media in an update", "Glare inside a call") A drop of video is local at once, and stays
/// pending until the peer has applied it; and what a restart, a lost offer and a failed answer do to video.
extension CallMachineTests {
    nonisolated static let rejectedVideo = "m=video 0 UDP/TLS/RTP/SAVPF 96\r\na=rtpmap:96 VP8/90000\r\n"

    private func sentMedia() -> [String] { signalling.updates.map(\.media) }

    @Test func aDropThatTheVaultAnswersBusyIsSentAgainAfterThirtySecondsAndTheMemberIsNotAskedForVideoMeanwhile() async throws {
        let m = machine()
        let e = try await activeVideoCaller(m)
        var first = true
        signalling.updateReply = { u in
            if u.role == .offer, first {
                first = false
                throw CallUpdateRefused.busy
            }
            return u.role == .offer ? CallUpdateReply(exp: Self.vaultNow.addingTimeInterval(30), now: Self.vaultNow)
                : CallUpdateReply(exp: nil, now: nil)
        }
        m.dropVideo()
        await runCurrent()
        #expect(sentMedia() == ["audio"])
        // Local at once, though the peer has not applied it.
        #expect(try live(m).media == .audio && !e.cameraWanted)
        #expect(m.session?.update.dropPending == true)
        // The peer's video offer while the drop is unconfirmed is answered `audio` and not put to the member.
        signalling.deliver(peer(.offer, 1, media: "video", sdp: Self.videoSdp))
        await runCurrent()
        #expect(try live(m).videoRequest == .none && live(m).media == .audio)
        #expect(signalling.updates.map(\.role.rawValue).suffix(1) == ["answer"] && sentMedia().last == "audio")
        // That answer settled the call as audio with the peer: nothing is sent again.
        #expect(m.session?.update.dropPending == false)
        await advance(31_000)
        #expect(sentMedia() == ["audio", "audio"], "the answer is the only other message")
        #expect(try live(m).media == .audio)
    }

    @Test func aDropThatBusyRefusedIsSentAgainWhenNothingElseSettlesIt() async throws {
        let m = machine()
        _ = try await activeVideoCaller(m)
        var first = true
        signalling.updateReply = { _ in
            if first {
                first = false
                throw CallUpdateRefused.busy
            }
            return CallUpdateReply(exp: Self.vaultNow.addingTimeInterval(30), now: Self.vaultNow)
        }
        m.dropVideo()
        await runCurrent()
        await advance(29_900)
        #expect(sentMedia() == ["audio"])
        await advance(200)
        #expect(sentMedia() == ["audio", "audio"], "sent again after the 30 s, as a drop")
        signalling.deliver(peer(.answer, 1, media: "audio"))
        await runCurrent()
        #expect(m.session?.update.dropPending == false && m.session?.update.agreedMedia == .audio)
    }

    @Test func aDropThatLostTheGlareIsAnsweredWithAudioAndNotAskedAbout() async throws {
        let m = machine()
        let e = try await activeVideoCallee(m)
        m.dropVideo()
        await runCurrent()
        #expect(roles(signalling) == ["offer 1"])
        // The caller's video offer (a restart): the callee's drop loses; its member is not asked whether to turn video on.
        signalling.deliver(peer(.offer, 1, media: "video", sdp: Self.videoSdp))
        await runCurrent()
        #expect(try live(m).videoRequest == .none)
        #expect(roles(signalling) == ["offer 1", "answer 1"] && sentMedia() == ["audio", "audio"])
        #expect(updateCalls(e).contains("prepareUpdateAnswer(audio)"))
        #expect(try live(m).media == .audio && m.session?.update.dropPending == false)
        await advance(60_000)
        #expect(roles(signalling).count == 2, "the answer settled it")
    }

    @Test func aDropThatTheEngineCouldNotMakeOrNoOneAnsweredIsSentAgainAFewTimesAndEveryLaterOfferSaysAudio() async throws {
        let paths = FakePaths()
        let m = machine(network: paths)
        let e = try await activeVideoCaller(m)
        e.updateFails = ["createUpdateOffer"]
        m.dropVideo()
        await runCurrent()
        // The first attempt and two more, then it is left (the member is told once, at the final failure).
        #expect(updateCalls(e).filter { $0.hasPrefix("createUpdateOffer(audio") }.count == 3)
        #expect(try live(m).updateFailures == 1 && live(m).media == .audio)
        #expect(signalling.updates.isEmpty)
        // A change of network later: the restart carries the media this device has, so it is the drop as well.
        e.updateFails = []
        await networkChanged(paths)
        await advance(2001)
        #expect(sentMedia() == ["audio"] && updateCalls(e).last == "createUpdateOffer(audio, restart: true)")
    }

    // MARK: restarts and queued changes

    @Test func aChangeOfNetworkDoesNotUndoAQueuedDropOrAQueuedVideoRequest() async throws {
        let paths = FakePaths()
        let m = machine(network: paths)
        _ = try await activeVideoCaller(m)
        await networkChanged(paths)
        await advance(2001)
        #expect(sentMedia() == ["video"], "a restart in a video call")
        // While it is open: a drop, then another change of network.
        m.dropVideo()
        await runCurrent()
        await networkChanged(paths)
        await advance(2001)
        signalling.deliver(peer(.answer, 1, media: "video", sdp: Self.videoSdp))
        await runCurrent()
        #expect(sentMedia() == ["video", "audio"], "the next offer is the drop, with the restart")
        #expect(updateCalls(engines.last).last == "createUpdateOffer(audio, restart: true)")

        // And a video request in a voice call.
        let s2 = FakeSignalling()
        let paths2 = FakePaths()
        let m2 = machine(s2, FakeEngines(), network: paths2)
        s2.startResult = { PlacedCall(callId: callId, exp: at(45_000), formTwo: true) }
        m2.call("conn-1")
        await runCurrent()
        s2.deliver(answerEvent().0)
        await runCurrent()
        let e2 = try #require(m2.session?.engine as? FakeEngine)
        await connect(e2)
        await networkChanged(paths2)
        await advance(2001)
        m2.requestVideo()
        await runCurrent()
        await networkChanged(paths2)
        await advance(2001)
        s2.deliver(peer(.answer, 1, media: "audio"))
        await runCurrent()
        #expect(s2.updates.map(\.media) == ["audio", "video"])
    }

    @Test func anOlderLostChangeNeverOverwritesANewerWish() async throws {
        let m = machine()
        _ = try await activeVideoCaller(m)
        let s = try #require(m.session)
        s.update.wanted = UpdateChange(media: .audio, restart: false)
        m.requeue(s, UpdateChange(media: .video, restart: true))
        #expect(s.update.wanted == UpdateChange(media: .audio, restart: true), "the newer media, the restart of both")
        s.update.wanted = nil
        m.requeue(s, UpdateChange(media: .video, restart: false))
        #expect(s.update.wanted == UpdateChange(media: .video, restart: false))
    }

    // MARK: "Sections" and the signed media

    @Test func aSignedMediaThatTheSdpDoesNotShowIsRefusedOnAnswersAndOnOffers() async throws {
        let m = machine()
        let e = try await activeCaller(m)
        m.requestVideo()
        await runCurrent()
        // `video` over a rejected section, and over none.
        for sdp in [Self.audioSdp + Self.rejectedVideo, Self.audioSdp] {
            signalling.deliver(peer(.answer, 1, media: "video", sdp: sdp))
            await runCurrent()
            #expect(!e.calls.contains("acceptUpdateAnswer(video)") && !e.calls.contains("acceptUpdateAnswer(audio)"))
        }
        let l = try live(m)
        #expect(l.media == .audio && l.updateFailures == 1 && !e.cameraWanted)
        // The same on the offers of the peer: not answered (nor put to the member).
        signalling.deliver(peer(.offer, 1, media: "video", sdp: Self.audioSdp + Self.rejectedVideo))
        await runCurrent()
        #expect(try live(m).videoRequest == .none && !updateCalls(e).contains { $0.hasPrefix("prepareUpdateAnswer") })
    }

    // MARK: an answer the engine took back

    @Test func anAnswerOfAudioThatIsRolledBackInAVideoCallIsFollowedByTheDropAsAnOffer() async throws {
        // The vault refuses the answer.
        let m = machine()
        let e = try await activeVideoCallee(m)
        signalling.updateReply = { u in
            if u.role == .answer { throw CallUpdateRefused.badRequest(highest: nil) }
            return CallUpdateReply(exp: Self.vaultNow.addingTimeInterval(30), now: Self.vaultNow)
        }
        signalling.deliver(peer(.offer, 1, media: "audio", sdp: Self.audioSdp))
        await runCurrent()
        #expect(updateCalls(e).prefix(2) == ["prepareUpdateAnswer(audio)", "rollbackUpdate"])
        // The engine has no video any more: this device says so, and does not let a later restart add it again silently.
        #expect(try live(m).media == .audio)
        #expect(roles(signalling) == ["answer 1", "offer 2"] && sentMedia() == ["audio", "audio"])

        // The engine could not make the answer.
        let s2 = FakeSignalling()
        let m2 = machine(s2, FakeEngines())
        s2.startResult = { PlacedCall(callId: callId, exp: at(45_000), formTwo: true) }
        s2.deliver(videoOffer())
        await runCurrent()
        m2.answerWithVideo()
        await runCurrent()
        let e2 = try #require(m2.session?.engine as? FakeEngine)
        await connect(e2)
        e2.updateFails = ["prepareUpdateAnswer"]
        s2.deliver(peer(.offer, 1, media: "audio", sdp: Self.audioSdp))
        await runCurrent()
        #expect(try live(m2).media == .audio && s2.updates.map(\.media) == ["audio"] && s2.updates[0].role == .offer)
    }

    // MARK: a video request while a drop is unconfirmed

    @Test func aVideoRequestAfterADropThatFailedForGoodAddsVideoAgainAndTheFinalFailureIsCounted() async throws {
        let m = machine()
        let e = try await activeVideoCaller(m)
        e.updateFails = ["createUpdateOffer"]
        m.dropVideo()
        await runCurrent()
        // The retries are spent: counted once, so the screen says the call could not be changed, and the drop stays pending.
        #expect(try live(m).updateFailures == 1 && m.session?.update.dropPending == true)
        e.updateFails = []
        m.requestVideo()
        await runCurrent()
        #expect(sentMedia() == ["video"], "an offer that adds video again, not a cleared request")
        signalling.deliver(peer(.answer, 1, media: "video", sdp: Self.videoSdp))
        await runCurrent()
        let l = try live(m)
        #expect(l.media == .video && l.videoRequest == .none && e.cameraWanted && m.session?.update.dropPending == false)
    }

    @Test func aVideoRequestAfterARefusedDropIsSentAndTheRefusalIsCounted() async throws {
        let m = machine()
        _ = try await activeVideoCaller(m)
        var refuse = true
        signalling.updateReply = { u in
            if u.role == .offer, refuse {
                refuse = false
                throw CallUpdateRefused.notFound
            }
            return CallUpdateReply(exp: Self.vaultNow.addingTimeInterval(30), now: Self.vaultNow)
        }
        m.dropVideo()
        await runCurrent()
        #expect(try live(m).updateFailures == 1 && m.session?.update.dropPending == true && sentMedia() == ["audio"])
        m.requestVideo()
        await runCurrent()
        #expect(sentMedia() == ["audio", "video"])
    }

    @Test func aVideoRequestQueuedWhileTheDropFailsIsSent() async throws {
        let m = machine()
        let e = try await activeVideoCaller(m)
        let gate = Gate()
        e.offerGate = nil
        signalling.updateReply = { _ in
            await gate.wait()
            throw CallUpdateRefused.notFound
        }
        m.dropVideo()
        await runCurrent()
        m.requestVideo()
        await runCurrent()
        gate.open()
        await runCurrent()
        #expect(sentMedia() == ["audio", "video"])
    }

    // MARK: a peer offer set aside behind the member's prompt

    @Test func aPeerOfferSetAsideWhileTheMemberIsAskedIsAnsweredWhenTheMemberHasDecided() async throws {
        let m = machine()
        let e = try await activeCallee(m)
        signalling.deliver(peer(.offer, 1, media: "video", sdp: Self.videoSdp))
        await runCurrent()
        #expect(try live(m).videoRequest != .none)
        // The next offer (a restart) arrives while the first waits for the member: set aside, not lost.
        signalling.deliver(peer(.offer, 2, media: "audio", sdp: Self.audioSdp))
        await runCurrent()
        #expect(roles(signalling).isEmpty)
        m.declineVideo()
        await runCurrent()
        #expect(roles(signalling) == ["answer 1", "answer 2"] && sentMedia() == ["audio", "audio"])
        let prepared = updateCalls(e).filter { $0.hasPrefix("prepareUpdateAnswer") }
        #expect(prepared == ["prepareUpdateAnswer(audio)", "prepareUpdateAnswer(audio)"])
        #expect(try live(m).media == .audio && live(m).videoRequest == .none)
    }

    // MARK: candidates behind the member's prompt

    @Test func theRestartCandidatesOfAPromptedVideoOfferReachTheEngineOnlyAfterTheOfferIsApplied() async throws {
        for decision in ["turn on", "not now", "time out"] {
            let s = FakeSignalling()
            let m = machine(s, FakeEngines())
            s.startResult = { PlacedCall(callId: callId, exp: at(45_000), formTwo: true) }
            s.deliver(offer(formTwo: true))
            await runCurrent()
            m.answer()
            await runCurrent()
            let e = try #require(m.session?.engine as? FakeEngine)
            await connect(e)
            let before = e.calls.count
            s.deliver(peer(.offer, 1, media: "video", sdp: Self.videoSdp))
            await runCurrent()
            s.deliver(.ice(callId: callId, candidates: [candidate(1), candidate(2)]))
            await runCurrent()
            let early = e.calls.dropFirst(before).contains { $0.hasPrefix("addRemoteCandidates") }
            #expect(!early, "held while the member decides: \(decision)")
            switch decision {
            case "turn on": m.acceptVideo()
            case "not now": m.declineVideo()
            default: await advance(25_001)
            }
            await runCurrent()
            let after = Array(e.calls.dropFirst(before))
            let prepared = try #require(after.firstIndex { $0.hasPrefix("prepareUpdateAnswer") })
            let added = try #require(after.firstIndex { $0 == "addRemoteCandidates(2)" })
            #expect(added > prepared, "after the offer is applied: \(decision)")
            // Candidates after the decision follow the offer as usual.
            s.deliver(.ice(callId: callId, candidates: [candidate(3)]))
            await runCurrent()
            #expect(e.calls.last == "addRemoteCandidates(1)")
        }
    }

    @Test func candidatesOfASetAsideOfferThatIsPromptedAreHeldToo() async throws {
        let m = machine()
        let e = try await activeCallee(m)
        let gate = Gate()
        e.prepareGate = gate
        // A first offer is being answered; the video offer is set aside behind it, and its candidates come.
        signalling.deliver(peer(.offer, 1, media: "audio", sdp: Self.audioSdp))
        await runCurrent()
        signalling.deliver(peer(.offer, 2, media: "video", sdp: Self.videoSdp))
        await runCurrent()
        signalling.deliver(.ice(callId: callId, candidates: [candidate(1)]))
        await runCurrent()
        e.prepareGate = nil
        gate.open()
        await runCurrent()
        #expect(try live(m).videoRequest != .none)
        #expect(!e.calls.contains { $0.hasPrefix("addRemoteCandidates") }, "held behind the prompt")
        m.declineVideo()
        await runCurrent()
        let prepared = e.calls.lastIndex { $0.hasPrefix("prepareUpdateAnswer") } ?? 0
        #expect(e.calls.lastIndex { $0 == "addRemoteCandidates(1)" } ?? 0 > prepared)
    }

    // MARK: with part 2's holds

    @Test func aVideoOfferHeldWhileConnectingGoesThroughThePromptWhenTheCallIsActive() async throws {
        let m = machine()
        signalling.deliver(offer(formTwo: true))
        await runCurrent()
        m.answer()
        await runCurrent()
        let e = engines.last
        #expect(try live(m).phase == .connecting)
        signalling.deliver(peer(.offer, 1, media: "video", sdp: Self.videoSdp))
        await runCurrent()
        #expect(signalling.updates.isEmpty && !updateCalls(e).contains { $0.hasPrefix("prepareUpdateAnswer") })
        await connect(e)
        #expect(try live(m).phase == .active && live(m).videoRequest != .none, "asked, not answered for the member")
        #expect(!updateCalls(e).contains { $0.hasPrefix("prepareUpdateAnswer") } && !e.cameraWanted)
        m.declineVideo()
        await runCurrent()
        #expect(sentMedia() == ["audio"] && updateCalls(e).first == "prepareUpdateAnswer(audio)")
    }

    @Test func aCalleesDropThatBusyRefusedWaitsAndIsSentAgainAfterThirtySeconds() async throws {
        let m = machine()
        _ = try await activeVideoCallee(m)
        var first = true
        signalling.updateReply = { _ in
            if first {
                first = false
                throw CallUpdateRefused.busy
            }
            return CallUpdateReply(exp: Self.vaultNow.addingTimeInterval(30), now: Self.vaultNow)
        }
        m.dropVideo()
        await runCurrent()
        #expect(sentMedia() == ["audio"] && m.session?.update.dropPending == true)
        await advance(29_000)
        #expect(sentMedia() == ["audio"], "held while the busy wait runs")
        await advance(2_000)
        #expect(sentMedia() == ["audio", "audio"], "the drop is sent again after the wait")
    }

    // MARK: part 2's lead pair, carried over

    @Test func aPeerOfferHandledBeforeTheBusyReplyEndsTheCalleesWaitAtOnce() async throws {
        let paths = FakePaths()
        let m = machine(network: paths)
        _ = try await activeCallee(m)
        let gate = Gate()
        var first = true
        signalling.updateReply = { u in
            if u.role == .offer, first {
                first = false
                await gate.wait()
                throw CallUpdateRefused.busy
            }
            return u.role == .offer ? CallUpdateReply(exp: Self.vaultNow.addingTimeInterval(30), now: Self.vaultNow)
                : CallUpdateReply(exp: nil, now: nil)
        }
        await networkChanged(paths)
        await advance(2001)
        // The peer's offer is handled while the own request is out, then the busy reply comes: the wait is over already.
        signalling.deliver(peer(.offer, 1))
        await runCurrent()
        gate.open()
        await advance(100)
        #expect(roles(signalling) == ["offer 1", "answer 1", "offer 2"], "sent again without the 30 s")
    }

    @Test func aRestoringOfferIsDroppedOnceAnotherOwnOfferIsAnswered() async throws {
        let paths = FakePaths()
        let m = machine(network: paths)
        _ = try await activeCaller(m)
        await networkChanged(paths)
        await advance(2001)
        let s = try #require(m.session)
        m.requestRestart(s, restoring: true)
        #expect(s.update.wanted?.restoring == true)
        signalling.deliver(peer(.answer, 1))
        await runCurrent()
        #expect(s.update.wanted == nil && roles(signalling) == ["offer 1"])
        // A restart that the member's change merged into is not dropped.
        m.requestRestart(s, restoring: true)
        m.requestVideo()
        await runCurrent()
        #expect(s.update.wanted?.restoring != true || roles(signalling).count == 2)
    }

    @Test func aPeerOfferWithTheCallsOwnIceCredentialsIsNotARestartAndItsCandidatesAreNotHeld() async throws {
        let m = machine()
        signalling.startResult = { PlacedCall(callId: callId, exp: at(45_000), formTwo: true) }
        m.call("conn-1")
        await runCurrent()
        let keys = MediaKeys(
            suite: .aes128Gcm, send: filled(32, 5), receive: filled(32, 6), sendVideo: filled(32, 7), receiveVideo: filled(32, 8)
        )
        signalling.deliver(.answer(CallAnswer(callId: callId, sdp: "v=0\r\na=ice-ufrag:INI\r\n", keys: keys)))
        await runCurrent()
        let e = engines.last
        #expect(try live(m).phase == .connecting)
        func candidate(_ n: Int, _ ufrag: String) -> CallCandidate {
            CallCandidate("candidate:\(n) 1 udp 2122260223 192.0.2.\(n) 50000 typ host generation 0 ufrag \(ufrag) network-id 1")
        }
        // Same credentials as the call's own: not a restart, nothing is held.
        signalling.deliver(peer(.offer, 1, sdp: Self.audioSdp + "a=ice-ufrag:INI\r\n"))
        await runCurrent()
        let before = e.remote.count
        signalling.deliver(.ice(callId: callId, candidates: [candidate(1, "INI")]))
        await runCurrent()
        #expect(e.remote.count == before + 1)
        // Other credentials: a restart, its candidates wait.
        signalling.deliver(peer(.offer, 2, sdp: Self.audioSdp + "a=ice-ufrag:RST\r\n"))
        await runCurrent()
        signalling.deliver(.ice(callId: callId, candidates: [candidate(2, "RST")]))
        await runCurrent()
        #expect(e.remote.count == before + 1)
    }

    @Test func onlyAChangeTheMemberAskedForIsCountedForTheNoticeOfAFailedChange() async throws {
        let paths = FakePaths()
        let m = machine(network: paths)
        let e = try await activeCaller(m)
        e.updateFails = ["createUpdateOffer"]
        // An ICE restart that fails: told to no one.
        await networkChanged(paths)
        await advance(2001)
        #expect(try m.session?.update.failures == 1 && live(m).updateFailures == 0)
        // A video request that fails: the member is told.
        m.requestVideo()
        await runCurrent()
        #expect(try m.session?.update.failures == 2 && live(m).updateFailures == 1)
    }
}
