import Foundation
import Testing
import VettIDCrypto
@testable import VettIDCalls
@testable import VettIDVault

/// (C4) The callee's wait after `busy`, "Sections" on this device's own SDP, a peer offer while the call connects, the call's form
/// as the signalling has it, and the branches of an offer rolled back for the peer's.
extension CallMachineTests {
    func busyFor(_ times: Int) {
        var left = times
        signalling.updateReply = { u in
            if u.role == .offer {
                if left > 0 {
                    left -= 1
                    throw CallUpdateRefused.busy
                }
                return self.offerReply()
            }
            return CallUpdateReply(exp: nil, now: nil)
        }
    }

    // MARK: busy

    @Test func aCalleeWhoseOfferIsAlwaysBusyIsHeldThirtySecondsEachTime() async throws {
        let paths = FakePaths()
        let m = machine(network: paths)
        _ = try await activeCallee(m)
        busyFor(1000)
        await networkChanged(paths)
        await advance(2001)
        #expect(roles(signalling) == ["offer 1"])
        await advance(29_000)
        #expect(roles(signalling).count == 1, "no peer offer: held for the 30 s")
        await advance(1100)
        #expect(roles(signalling).count == 2)
        await advance(120_000)
        #expect(roles(signalling).count <= 6, "\(roles(signalling).count) offers in 150 s")
        #expect(m.session?.update.failures == 0)
    }

    @Test func aCalleesWaitAfterBusyEndsWhenAPeerOfferHasBeenHandled() async throws {
        let paths = FakePaths()
        let m = machine(network: paths)
        _ = try await activeCallee(m)
        busyFor(1)
        await networkChanged(paths)
        await advance(2001)
        await advance(5000)
        signalling.deliver(peer(.offer, 1))
        await runCurrent()
        #expect(roles(signalling) == ["offer 1", "answer 1", "offer 2"], "at once, not after 30 s")
    }

    // MARK: this device's own SDP

    @Test func anOwnOfferThatFailsSectionsIsNotSentAndTheChangeFails() async throws {
        let paths = FakePaths()
        let m = machine(network: paths)
        let e = try await activeCaller(m)
        e.updateOfferSdp = Self.audioSdp + "m=application 9 UDP/DTLS/SCTP webrtc-datachannel\r\n"
        await networkChanged(paths)
        await advance(2001)
        #expect(signalling.updates.isEmpty)
        #expect(e.calls.suffix(2) == ["createUpdateOffer(audio, restart: true)", "rollbackUpdate"])
        #expect(try m.session?.update.failures == 1 && live(m).phase == .active)
    }

    @Test func anOwnAnswerThatFailsSectionsIsNotSent() async throws {
        let m = machine()
        let e = try await activeCallee(m)
        e.updateAnswerSdp = Self.audioSdp + Self.audioSdp
        signalling.deliver(peer(.offer, 1))
        await runCurrent()
        #expect(signalling.updates.isEmpty && !e.calls.contains("commitUpdateAnswer"))
        #expect(e.calls.suffix(2) == ["prepareUpdateAnswer(audio)", "rollbackUpdate"])
    }

    // MARK: connecting

    func iceCandidate(_ n: Int, ufrag: String?) -> CallCandidate {
        CallCandidate(
            "candidate:\(n) 1 udp 2122260223 192.0.2.\(n) 50000 typ host generation 0" + (ufrag.map { " ufrag \($0) network-id 1" } ?? ""),
            sdpMid: "0", sdpMLineIndex: 0
        )
    }

    func connectingCaller() async throws -> (CallMachine, FakeEngine) {
        let m = machine()
        signalling.startResult = { PlacedCall(callId: callId, exp: at(45_000), formTwo: true) }
        m.call("conn-1")
        await runCurrent()
        signalling.deliver(answerEvent().0)
        await runCurrent()
        #expect(try live(m).phase == .connecting)
        return (m, engines.last)
    }

    @Test func aPeerOfferWhileTheCallConnectsIsAnsweredOnceItIsActiveIfItsWindowIsOpen() async throws {
        let (m, e) = try await connectingCaller()
        let restart = Self.audioSdp + "a=ice-ufrag:RST\r\n"
        signalling.deliver(peer(.offer, 1, ahead: 30, sdp: restart))
        await advance(5000)
        #expect(signalling.updates.isEmpty && !e.calls.contains { $0.hasPrefix("prepareUpdate") })
        // Its restart's candidates (its ufrag) wait for it; the initial connection's go to the engine at once, so that the call
        // can become active; one with no ufrag goes on as usual.
        let before = e.remote.count
        signalling.deliver(.ice(callId: callId, candidates: [iceCandidate(5, ufrag: "RST")]))
        signalling.deliver(.ice(callId: callId, candidates: [iceCandidate(6, ufrag: "INI"), iceCandidate(7, ufrag: nil)]))
        await runCurrent()
        #expect(e.remote.count == before + 2, "the initial connection's candidates are not held")
        await connect(e)
        #expect(try live(m).phase == .active)
        #expect(roles(signalling) == ["answer 1"])
        #expect(e.calls.filter { $0.hasPrefix("prepareUpdateAnswer") || $0 == "addRemoteCandidates(1)" }.suffix(2)
            == ["prepareUpdateAnswer(audio)", "addRemoteCandidates(1)"])
        #expect(e.remote.count == before + 3)
    }

    @Test func aPeerOfferHeldWhileTheCallConnectsIsLetGoWhenItsWindowHasPassed() async throws {
        let (_, e) = try await connectingCaller()
        signalling.deliver(peer(.offer, 1, ahead: 5, sdp: Self.audioSdp + "a=ice-ufrag:RST\r\n"))
        signalling.deliver(.ice(callId: callId, candidates: [iceCandidate(5, ufrag: "RST")]))
        await advance(10_000)
        let before = e.remote.count
        await connect(e)
        #expect(signalling.updates.isEmpty && e.remote.count == before, "its candidates go with it")
        // Its seq counts: an older one is not taken afterwards.
        signalling.deliver(peer(.offer, 1))
        await runCurrent()
        #expect(signalling.updates.isEmpty)
    }

    // MARK: the form of the call

    @Test func aCallThatIsNotForm2AsTheSignallingHasItGetsNoUpdateEitherWay() async throws {
        let paths = FakePaths()
        let m = machine(network: paths)
        let e = try await activeCaller(m)
        signalling.callForm2 = false
        await networkChanged(paths)
        await advance(5000)
        signalling.deliver(peer(.offer, 1))
        await runCurrent()
        #expect(signalling.updates.isEmpty && !e.calls.contains { $0.hasPrefix("createUpdate") || $0.hasPrefix("prepareUpdate") })
    }

    // MARK: the rest of the branches

    @Test func aPeerOfferThatComesWhileTheOwnOneIsBeingMadeIsAnsweredAndTheOwnChangeGoesAfter() async throws {
        let paths = FakePaths()
        let m = machine(network: paths)
        let e = try await activeCallee(m)
        let gate = Gate()
        e.updateOfferGate = gate
        await networkChanged(paths)
        await advance(2001)
        signalling.deliver(peer(.offer, 1))
        await runCurrent()
        gate.open()
        gate.open()
        await runCurrent()
        // The offer made late is not sent as the old one; the change goes as a new one, after the peer's answer.
        #expect(roles(signalling) == ["answer 1", "offer 2"])
    }

    @Test func aRedeliveredOrOlderPeerOfferIsNotAnsweredAgain() async throws {
        let m = machine()
        let e = try await activeCallee(m)
        signalling.deliver(peer(.offer, 5))
        await runCurrent()
        for seq in [5, 4, 1] {
            signalling.deliver(peer(.offer, seq))
            await runCurrent()
        }
        #expect(roles(signalling) == ["answer 5"])
        #expect(e.calls.filter { $0.hasPrefix("prepareUpdateAnswer") }.count == 1)
        signalling.deliver(peer(.offer, 6))
        await runCurrent()
        #expect(roles(signalling) == ["answer 5", "answer 6"])
    }

    @Test func aCommitThatFailsAfterTheVaultAcceptedTheAnswerIsFollowedByARestoringOffer() async throws {
        let m = machine()
        let e = try await activeCallee(m)
        e.updateFails = ["commitUpdateAnswer"]
        signalling.deliver(peer(.offer, 1))
        await runCurrent()
        #expect(roles(signalling) == ["answer 1", "offer 2"])
        #expect(e.calls.suffix(3) == ["commitUpdateAnswer", "rollbackUpdate", "createUpdateOffer(audio, restart: true)"])
    }

    @Test func aSupersededOffersBadRequestIsCaughtUpAndItsBusyIsHeldThirtySeconds() async throws {
        for refusal in [CallUpdateRefused.badRequest(highest: 7), .busy] {
            let paths = FakePaths()
            let local = FakeSignalling()
            let eng = FakeEngines()
            let m = CallMachine(
                signalling: local, engines: eng, clock: clock, timings: CallTimings(), config: { MediaConfig() }, network: paths
            )
            local.startResult = { PlacedCall(callId: callId, exp: at(45_000), formTwo: true) }
            m.call("conn-1")
            await runCurrent()
            local.deliver(answerEvent().0)
            await runCurrent()
            await connect(eng.last)
            let gate = Gate()
            var first = true
            local.updateReply = { u in
                if u.role == .offer, first {
                    first = false
                    await gate.wait()
                    throw refusal
                }
                return u.role == .offer ? self.offerReply() : CallUpdateReply(exp: nil, now: nil)
            }
            await networkChanged(paths)
            await advance(2001)
            local.deliver(peer(.offer, 1))
            await runCurrent()
            gate.open()
            await runCurrent()
            let sent = roles(local)
            if case .busy = refusal {
                #expect(sent == ["offer 1", "answer 1"])
                await advance(29_000)
                #expect(roles(local).count == 2)
                await advance(1100)
                #expect(roles(local) == ["offer 1", "answer 1", "offer 2"])
            } else {
                #expect(sent == ["offer 1", "answer 1", "offer 8"], "caught up from highest 7")
            }
            m.stop()
            await runCurrent()
        }
    }

    @Test func onlyTheLastFourRolledBackOffersAreAnsweredWithARestoringOffer() async throws {
        let paths = FakePaths()
        let m = machine(network: paths)
        _ = try await activeCaller(m)
        // (The first path is the baseline: five changes take six paths.)
        for round in 1...6 {
            paths.send(round % 2 == 0 ? FakePaths.wifi : FakePaths.cellular)
            await advance(2001)
            await advance(36_000)
        }
        #expect(roles(signalling) == (1...5).map { "offer \($0)" })
        #expect(m.session?.update.failures == 5)
        signalling.deliver(peer(.answer, 1))
        await runCurrent()
        #expect(roles(signalling).count == 5, "the oldest is no longer remembered")
        signalling.deliver(peer(.answer, 2))
        await runCurrent()
        #expect(roles(signalling).last == "offer 6")
    }

    @Test func theCatchUpCountStartsAgainForTheNextChange() async throws {
        let paths = FakePaths()
        let m = machine(network: paths)
        _ = try await activeCaller(m)
        signalling.updateReply = { u in throw CallUpdateRefused.badRequest(highest: u.seq) }
        await networkChanged(paths)
        await advance(2001)
        #expect(try signalling.updates.count == 17 && m.session?.update.failures == 1)
        // The next change has its 16 again: stale twice, then accepted.
        var stale = 2
        signalling.updateReply = { u in
            if stale > 0 {
                stale -= 1
                throw CallUpdateRefused.badRequest(highest: u.seq)
            }
            return self.offerReply()
        }
        paths.send(FakePaths.wifi)
        await advance(2001)
        #expect(try signalling.updates.count == 20 && m.session?.update.failures == 1)
    }

    @Test func anOwnOffersRequestThatNeverReturnsIsRolledBackAndTheNextChangeCanGo() async throws {
        let paths = FakePaths()
        let m = machine(network: paths)
        let e = try await activeCaller(m)
        signalling.updateReply = { _ in
            await Gate().wait()
            throw CancellationError()
        }
        await networkChanged(paths)
        await advance(2001)
        await advance(59_000)
        #expect(m.session?.update.failures == 0)
        await advance(1500)
        #expect(m.session?.update.failures == 1 && e.calls.last == "rollbackUpdate")
        signalling.updateReply = { u in
            u.role == .offer ? self.offerReply() : CallUpdateReply(exp: nil, now: nil)
        }
        paths.send(FakePaths.wifi)
        await advance(2001)
        #expect(roles(signalling).count == 2)
        // The rolled-back request may have been accepted: the next change is not sent under its seq.
        #expect(roles(signalling) == ["offer 1", "offer 2"])
    }
}
