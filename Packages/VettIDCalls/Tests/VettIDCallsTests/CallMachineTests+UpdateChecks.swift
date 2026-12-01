import Foundation
import Testing
import VettIDCrypto
@testable import VettIDCalls
@testable import VettIDVault

/// (C4, VAULT-MESSAGING 0.98.0 §10.10 "Changing a call") "Sections" on an update's SDP, the grace after an own offer's `exp`, the
/// order of the restart's candidates, a signalling refusal that is a security failure, and the paths of a change of network.
extension CallMachineTests {
    func offerReply() -> CallUpdateReply { CallUpdateReply(exp: Self.vaultNow.addingTimeInterval(30), now: Self.vaultNow) }

    @Test(arguments: [
        "v=0\r\nm=audio 9 UDP/TLS/RTP/SAVPF 111\r\na=rtpmap:111 opus/48000/2\r\nm=application 9 UDP/DTLS/SCTP webrtc-datachannel\r\n",
        "v=0\r\nm=audio 9 UDP/TLS/RTP/SAVPF 111\r\na=rtpmap:111 opus/48000/2\r\nm=audio 9 UDP/TLS/RTP/SAVPF 111\r\n",
        CallMachineTests.audioSdp + CallMachineTests.videoSection,
        "v=0\r\nm=audio 9 UDP/TLS/RTP/SAVPF 111\r\na=rtpmap:111 opus/48000/2\r\na=simulcast:send 1;2\r\n",
        "v=0\r\nm=audio 9 UDP/TLS/RTP/SAVPF 0\r\na=rtpmap:0 PCMU/8000\r\n",
    ]) func aPeerOfferBeyondSectionsIsNotAnsweredAndNothingReachesTheEngine(sdp: String) async throws {
        let m = machine()
        let e = try await activeCallee(m)
        signalling.deliver(peer(.offer, 1, sdp: sdp))
        await runCurrent()
        await advance(60_000)
        #expect(signalling.updates.isEmpty && !e.calls.contains { $0.hasPrefix("prepareUpdate") })
        #expect(try live(m).phase == .active && live(m).updateFailures == 0)
        // The next one, valid, with a higher seq, is answered.
        signalling.deliver(peer(.offer, 2))
        await runCurrent()
        #expect(roles(signalling) == ["answer 2"])
    }

    @Test func aPeerAnswerBeyondSectionsIsRefusedBeforeTheEngineAndTheChangeFails() async throws {
        let paths = FakePaths()
        let m = machine(network: paths)
        let e = try await activeCaller(m)
        await networkChanged(paths)
        await advance(2001)
        signalling.deliver(peer(.answer, 1, sdp: Self.audioSdp + "m=application 9 UDP/DTLS/SCTP webrtc-datachannel\r\n"))
        await runCurrent()
        #expect(!e.calls.contains { $0.hasPrefix("acceptUpdateAnswer") })
        #expect(e.calls.suffix(2) == ["rollbackUpdate", "createUpdateOffer(audio, restart: true)"])
        #expect(try live(m).updateFailures == 0 && live(m).phase == .active)
    }

    // A peer offer that reaches the caller was accepted by its vault, which drops a glare itself: the caller rolls its own offer
    // back and answers, before the own offer's exp as after it, and an answer for the own one restores the state.
    @Test(arguments: [29_000, 31_500]) func theCallerAnswersAPeerOfferWheneverItComes(afterMs: Int64) async throws {
        let paths = FakePaths()
        let m = machine(network: paths)
        let e = try await activeCaller(m)
        await networkChanged(paths)
        await advance(2001)
        await advance(afterMs)
        signalling.deliver(peer(.offer, 1))
        await runCurrent()
        #expect(roles(signalling).prefix(2) == ["offer 1", "answer 1"])
        #expect(updateCalls(e).contains("prepareUpdateAnswer(audio)"))
        #expect(updateCalls(e).filter { $0 == "rollbackUpdate" }.count >= 1)
        // Its own offer is abandoned: the peer's answer for it, if it comes, is met with an offer restoring the state.
        signalling.deliver(peer(.answer, 1))
        await runCurrent()
        #expect(!e.calls.contains { $0.hasPrefix("acceptUpdateAnswer") })
        #expect(roles(signalling).filter { $0.hasPrefix("offer") }.count >= 2)
    }

    @Test func theRestartsLocalCandidatesWaitForTheVaultsAcceptanceAndTheOtherSidesForTheAnswer() async throws {
        let paths = FakePaths()
        let m = machine(network: paths)
        let e = try await activeCaller(m)
        let gate = Gate()
        signalling.updateReply = { _ in
            await gate.wait()
            return self.offerReply()
        }
        await networkChanged(paths)
        await advance(2001)
        e.emit(.localCandidate(candidate(1)))
        await advance(2000)
        #expect(signalling.ice.isEmpty, "not before the vault accepted the offer")
        gate.open()
        await advance(1000)
        #expect(signalling.ice.map(\.count) == [1])
        // The other side's candidates wait for its answer, and are added after it is applied.
        signalling.deliver(.ice(callId: callId, candidates: [candidate(5)]))
        await runCurrent()
        let before = e.remote.count
        signalling.deliver(peer(.answer, 1))
        await runCurrent()
        #expect(e.calls.suffix(2) == ["acceptUpdateAnswer(audio)", "addRemoteCandidates(1)"])
        #expect(e.remote.count == before + 1)
    }

    @Test func candidatesHeldForAnOfferThatIsRolledBackAreDropped() async throws {
        let paths = FakePaths()
        let m = machine(network: paths)
        let e = try await activeCaller(m)
        await networkChanged(paths)
        await advance(2001)
        signalling.deliver(.ice(callId: callId, candidates: [candidate(5)]))
        await runCurrent()
        let before = e.remote.count
        await advance(36_000)
        #expect(e.calls.last == "rollbackUpdate")
        #expect(e.remote.count == before)
        // A later candidate goes straight to the engine.
        signalling.deliver(.ice(callId: callId, candidates: [candidate(6)]))
        await runCurrent()
        #expect(e.remote.count == before + 1)
    }

    @Test func theAnswerersCandidatesGoOnlyAfterItsAnswerIsTheLocalDescription() async throws {
        let m = machine()
        let e = try await activeCallee(m)
        let gate = Gate()
        signalling.updateReply = { _ in
            await gate.wait()
            return CallUpdateReply(exp: nil, now: nil)
        }
        signalling.deliver(peer(.offer, 1))
        await runCurrent()
        e.emit(.localCandidate(candidate(1)))
        await advance(3000)
        #expect(signalling.ice.isEmpty)
        gate.open()
        await advance(1000)
        #expect(e.calls.last == "commitUpdateAnswer" && signalling.ice.map(\.count) == [1])
    }

    @Test func aSecurityRefusalOfAnUpdateEndsTheCallLikeTheLanesOwn() async throws {
        let paths = FakePaths()
        let m = machine(network: paths)
        _ = try await activeCaller(m)
        signalling.updateReply = { _ in throw CallSecurityError("the connection's key is not the one shown") }
        await networkChanged(paths)
        await advance(2001)
        #expect(try ended(m).reason == .notEncrypted)
    }

    @Test func aSecurityRefusalOfAnAnswerEndsTheCallToo() async throws {
        let m = machine()
        _ = try await activeCallee(m)
        signalling.updateReply = { _ in throw CallSecurityError("the connection's key is not the one shown") }
        signalling.deliver(peer(.offer, 1))
        await runCurrent()
        #expect(try ended(m).reason == .notEncrypted)
    }

    @Test func aChangeOfInterfaceOrGatewayOfTheSameKindOfNetworkIsAChange() async throws {
        let paths = FakePaths()
        let m = machine(network: paths)
        _ = try await activeCaller(m)
        let home = NetworkPath(satisfied: true, link: .wifi, interface: "en0", gateways: ["192.0.2.1"])
        paths.send(home)
        await runCurrent()
        paths.send(home)
        await advance(5000)
        #expect(signalling.updates.isEmpty, "the same path again is no change")
        paths.send(NetworkPath(satisfied: true, link: .wifi, interface: "en0", gateways: ["198.51.100.1"]))
        await advance(2001)
        #expect(signalling.updates.count == 1, "another Wi-Fi network")
        signalling.deliver(peer(.answer, 1))
        await runCurrent()
        paths.send(NetworkPath(satisfied: true, link: .wifi, interface: "en1", gateways: ["198.51.100.1"]))
        await advance(2001)
        #expect(signalling.updates.count == 2, "another interface")
    }

    @Test func aRollbackTheEngineCannotDoEndsTheCall() async throws {
        let paths = FakePaths()
        let m = machine(network: paths)
        let e = try await activeCaller(m)
        e.updateFails = ["rollbackUpdate"]
        signalling.updateReply = { _ in throw CallUpdateRefused.notFound }
        await networkChanged(paths)
        await advance(2001)
        #expect(try ended(m).reason == .failed)
    }

    @Test func aNewerPeerOfferIsAnsweredWhileTheOlderOnesRetransmissionIsOutstanding() async throws {
        let m = machine()
        let e = try await activeCallee(m)
        signalling.updateReply = { u in
            if u.seq == 1 { await Gate().wait() }
            return CallUpdateReply(exp: nil, now: nil)
        }
        signalling.deliver(peer(.offer, 1))
        await advance(30_001)
        #expect(roles(signalling) == ["answer 1", "answer 1"])
        signalling.deliver(peer(.offer, 2))
        await runCurrent()
        #expect(roles(signalling).last == "answer 2")
        #expect(updateCalls(e).suffix(2) == ["prepareUpdateAnswer(audio)", "commitUpdateAnswer"])
    }

    // An answer that cannot be applied is rolled back in the lane before a peer's offer queued behind it is applied, so that the
    // rollback does not undo the peer's offer.
    @Test func aFailedApplyDoesNotRollBackThePeerOfferQueuedBehindIt() async throws {
        let paths = FakePaths()
        let m = machine(network: paths)
        let e = try await activeCaller(m)
        await networkChanged(paths)
        await advance(2001)
        let gate = Gate()
        e.applyGate = gate
        e.updateFails = ["acceptUpdateAnswer"]
        signalling.deliver(peer(.answer, 1))
        await runCurrent()
        signalling.deliver(peer(.offer, 2))
        await runCurrent()
        gate.open()
        await runCurrent()
        #expect(updateCalls(e).suffix(5) == [
            "acceptUpdateAnswer(audio)", "rollbackUpdate", "prepareUpdateAnswer(audio)", "commitUpdateAnswer",
            "createUpdateOffer(audio, restart: true)",
        ])
        #expect(try live(m).updateFailures == 0 && live(m).phase == .active)
    }

    @Test func aCalleeThatGetsBusySendsItsOfferAgainAtOnce() async throws {
        let paths = FakePaths()
        let m = machine(network: paths)
        _ = try await activeCallee(m)
        var first = true
        signalling.updateReply = { _ in
            if first {
                first = false
                throw CallUpdateRefused.busy
            }
            return self.offerReply()
        }
        await networkChanged(paths)
        await advance(2001)
        #expect(roles(signalling) == ["offer 1", "offer 1"], "no 30 s for the callee")
    }

    @Test func theRestartsCandidatesAreSentWhenTheAnswerComesBeforeTheVaultsReply() async throws {
        let paths = FakePaths()
        let m = machine(network: paths)
        let e = try await activeCaller(m)
        let gate = Gate()
        signalling.updateReply = { _ in
            await gate.wait()
            return self.offerReply()
        }
        await networkChanged(paths)
        await advance(2001)
        e.emit(.localCandidate(candidate(1)))
        await advance(1000)
        #expect(signalling.ice.isEmpty)
        signalling.deliver(peer(.answer, 1))
        await advance(1000)
        #expect(signalling.ice.map(\.count) == [1], "held candidates go once the answer is being applied")
        gate.open()
        await runCurrent()
    }

    @Test func theChangeOfAnOfferRolledBackForThePeersIsNotDroppedWhenItsReplyFails() async throws {
        let paths = FakePaths()
        let m = machine(network: paths)
        _ = try await activeCaller(m)
        let gate = Gate()
        var first = true
        signalling.updateReply = { u in
            if u.role == .offer, first {
                first = false
                await gate.wait()
                throw MediaEngineTestError()
            }
            return u.role == .offer ? self.offerReply() : CallUpdateReply(exp: nil, now: nil)
        }
        await networkChanged(paths)
        await advance(2001)
        signalling.deliver(peer(.offer, 1))
        await runCurrent()
        gate.open()
        await runCurrent()
        #expect(roles(signalling) == ["offer 1", "answer 1", "offer 2"])
    }

    @Test func anAddedIpv6GatewayAloneIsNoChangeOfPath() async throws {
        let paths = FakePaths()
        let m = machine(network: paths)
        _ = try await activeCaller(m)
        paths.send(NetworkPath(satisfied: true, link: .wifi, interface: "en0", gateways: ["192.0.2.1"]))
        await runCurrent()
        paths.send(NetworkPath(satisfied: true, link: .wifi, interface: "en0", gateways: ["fe80::1", "192.0.2.1", "fe80::2"]))
        await advance(5000)
        #expect(signalling.updates.isEmpty)
        paths.send(NetworkPath(satisfied: true, link: .wifi, interface: "en0", gateways: ["fe80::1", "198.51.100.1"]))
        await advance(2001)
        #expect(signalling.updates.count == 1, "another IPv4 gateway is")
    }

    @Test func theChangeOfAnOfferRolledBackForThePeersIsNotSentAgainWhenItsReplyIsALimit() async throws {
        let paths = FakePaths()
        let m = machine(network: paths)
        _ = try await activeCaller(m)
        let gate = Gate()
        var first = true
        signalling.updateReply = { u in
            if u.role == .offer, first {
                first = false
                await gate.wait()
                throw CallUpdateRefused.limit(max: 10)
            }
            return u.role == .offer ? self.offerReply() : CallUpdateReply(exp: nil, now: nil)
        }
        await networkChanged(paths)
        await advance(2001)
        signalling.deliver(peer(.offer, 1))
        await runCurrent()
        gate.open()
        await advance(60_000)
        #expect(roles(signalling) == ["offer 1", "answer 1"])
        #expect(try live(m).updateFailures == 0)
    }

    @Test func onAnIpv6OnlyNetworkTheFirstIpv6GatewayIsTheIdentityAndAddedOnesBesideAnIpv4OneAreNot() async throws {
        let paths = FakePaths()
        let m = machine(network: paths)
        _ = try await activeCaller(m)
        func v6(_ g: [String]) -> NetworkPath { NetworkPath(satisfied: true, link: .cellular, interface: "pdp_ip0", gateways: g) }
        paths.send(v6(["fe80::1"]))
        await runCurrent()
        paths.send(v6(["fe80::1", "fe80::2"]))
        await advance(5000)
        #expect(signalling.updates.isEmpty, "the same first gateway")
        paths.send(v6(["fe80::9"]))
        await advance(2001)
        #expect(signalling.updates.count == 1, "another IPv6 gateway on an IPv6-only network")
    }

    // The peer's candidates that come while an own answer is being applied belong to the peer's offer now being answered: a failed
    // apply does not drop them.
    @Test func theCandidatesOfAPeerOfferAnsweredWhileAnAnswerIsBeingAppliedSurviveItsFailure() async throws {
        let paths = FakePaths()
        let m = machine(network: paths)
        let e = try await activeCaller(m)
        await networkChanged(paths)
        await advance(2001)
        let gate = Gate()
        e.applyGate = gate
        e.updateFails = ["acceptUpdateAnswer"]
        signalling.deliver(peer(.answer, 1))
        await runCurrent()
        signalling.deliver(peer(.offer, 2))
        await runCurrent()
        signalling.deliver(.ice(callId: callId, candidates: [candidate(5)]))
        await runCurrent()
        let before = e.remote.count
        gate.open()
        await runCurrent()
        #expect(e.remote.count == before + 1)
        #expect(e.calls.contains("addRemoteCandidates(1)"))
    }

    // MARK: a peer offer set aside while another is being answered

    func answerGate() -> Gate {
        let gate = Gate()
        signalling.updateReply = { u in
            if u.role == .answer, u.seq == 1 { await gate.wait() }
            return u.role == .offer ? self.offerReply() : CallUpdateReply(exp: nil, now: nil)
        }
        return gate
    }

    @Test func aPeerOfferThatComesWhileTheEngineIsPreparingTheEarlierAnswerIsAnsweredAfterIt() async throws {
        let m = machine()
        let e = try await activeCallee(m)
        let gate = Gate()
        e.prepareGate = gate
        signalling.deliver(peer(.offer, 1))
        await runCurrent()
        signalling.deliver(peer(.offer, 2))
        await runCurrent()
        #expect(signalling.updates.isEmpty)
        gate.open()
        gate.open()
        await runCurrent()
        #expect(roles(signalling) == ["answer 1", "answer 2"])
        #expect(e.calls.filter { $0 == "commitUpdateAnswer" }.count == 2)
    }

    @Test func aPeerOfferThatComesWhileTheVaultHasTheEarlierAnswerIsAnsweredAfterIt() async throws {
        let m = machine()
        let e = try await activeCallee(m)
        let gate = answerGate()
        signalling.deliver(peer(.offer, 1))
        await runCurrent()
        signalling.deliver(peer(.offer, 2))
        signalling.deliver(.ice(callId: callId, candidates: [candidate(5)]))
        await runCurrent()
        #expect(roles(signalling) == ["answer 1"])
        #expect(!e.remote.contains { _ in true }, "its candidates wait for its offer")
        gate.open()
        await runCurrent()
        #expect(roles(signalling) == ["answer 1", "answer 2"])
        #expect(e.calls.suffix(4) == ["commitUpdateAnswer", "prepareUpdateAnswer(audio)", "addRemoteCandidates(1)", "commitUpdateAnswer"])
    }

    @Test(arguments: ["refused", "prepareFails", "commitFails"])
    func aPeerOfferSetAsideIsAnsweredWhateverBecomesOfTheEarlierExchange(how: String) async throws {
        let m = machine()
        let e = try await activeCallee(m)
        let gate = Gate()
        if how == "prepareFails" {
            e.prepareGate = gate
            var first = true
            e.onRemoteSdp = {
                if first {
                    first = false
                    throw MediaEngineTestError()
                }
            }
        } else {
            signalling.updateReply = { u in
                if how == "refused", u.seq == 1 {
                    await gate.wait()
                    throw CallUpdateRefused.badRequest(highest: 1)
                }
                if u.seq == 1 { await gate.wait() }
                return CallUpdateReply(exp: nil, now: nil)
            }
            if how == "commitFails" { e.updateFails = ["commitUpdateAnswer"] }
        }
        signalling.deliver(peer(.offer, 1))
        await runCurrent()
        signalling.deliver(peer(.offer, 2))
        await runCurrent()
        e.updateFails = how == "commitFails" ? ["commitUpdateAnswer"] : []
        gate.open()
        gate.open()
        await runCurrent()
        #expect(roles(signalling).contains("answer 2"), "\(roles(signalling))")
    }

    @Test func aPeerOfferSetAsideIsAnsweredWhenTheEarlierAnswerGetsNoResponseByExp() async throws {
        let m = machine()
        _ = try await activeCallee(m)
        signalling.updateReply = { u in
            if u.seq == 1 { await Gate().wait() }
            return CallUpdateReply(exp: nil, now: nil)
        }
        signalling.deliver(peer(.offer, 1))
        await runCurrent()
        signalling.deliver(peer(.offer, 2, ahead: 60))
        await advance(30_001)
        #expect(roles(signalling).contains("answer 2"), "\(roles(signalling))")
    }

    // Only an offer whose own exp has passed is let go; otherwise it is answered whatever happened to the rest.
    @Test func aSetAsideOfferWhoseExpHasPassedIsLetGoAndOneInsideItsWindowIsAnswered() async throws {
        let m = machine()
        let e = try await activeCallee(m)
        let gate = answerGate()
        signalling.deliver(peer(.offer, 1))
        await runCurrent()
        signalling.deliver(peer(.offer, 2, ahead: 5))
        await runCurrent()
        await advance(10_000)
        gate.open()
        await runCurrent()
        #expect(roles(signalling) == ["answer 1"], "its exp passed while it waited")
        #expect(e.calls.filter { $0.hasPrefix("prepareUpdateAnswer") }.count == 1)
    }
}
