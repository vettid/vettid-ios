import Foundation
import Testing
import VettIDCrypto
@testable import VettIDCalls
@testable import VettIDVault

/// (C4, VAULT-MESSAGING 0.98.0 §10.10 "Changing a call") The peer's offer: answered, refused, unanswered by the vault; and the
/// glare of two offers.
extension CallMachineTests {
    func roles(_ s: FakeSignalling) -> [String] { s.updates.map { "\($0.role.rawValue) \($0.seq)" } }

    @Test func aPeersOfferIsAnsweredAndTheLocalDescriptionIsSetOnlyAfterTheVaultsAnswer() async throws {
        let m = machine()
        let e = try await activeCallee(m)
        m.session?.iceMessages = 40
        let gate = Gate()
        signalling.updateReply = { _ in
            await gate.wait()
            return CallUpdateReply(exp: nil, now: nil)
        }
        signalling.deliver(peer(.offer, 1))
        await runCurrent()
        #expect(updateCalls(e) == ["prepareUpdateAnswer(audio)"])
        #expect(signalling.updates.count == 1)
        let sent = signalling.updates[0]
        #expect(sent.role == .answer && sent.seq == 1 && sent.media == "audio" && sent.callId == callId)
        #expect(sent.sdp.contains("update-answer") && sent.innerID != nil)
        #expect(m.session?.iceMessages == 40)
        gate.open()
        await runCurrent()
        #expect(updateCalls(e) == ["prepareUpdateAnswer(audio)", "commitUpdateAnswer"])
        #expect(m.session?.iceMessages == 0, "an accepted offer starts the count of call.ice again")
        #expect(try live(m).media == .audio && live(m).updateFailures == 0)
        // The peer's offers rise: this one is not above the last.
        signalling.updateReply = { _ in CallUpdateReply(exp: nil, now: nil) }
        signalling.deliver(peer(.offer, 1))
        await runCurrent()
        #expect(signalling.updates.count == 1)
        signalling.deliver(peer(.offer, 5))
        await runCurrent()
        #expect(roles(signalling) == ["answer 1", "answer 5"])
    }

    @Test func aRefusedAnswerRollsBackAndTheCallStaysAsItWas() async throws {
        let m = machine()
        let e = try await activeCallee(m)
        signalling.updateReply = { _ in throw CallUpdateRefused.badRequest(highest: nil) }
        signalling.deliver(peer(.offer, 1))
        await runCurrent()
        #expect(updateCalls(e) == ["prepareUpdateAnswer(audio)", "rollbackUpdate"])
        #expect(try live(m).phase == .active && live(m).updateFailures == 0)
        await advance(120_000)
        #expect(signalling.updates.count == 1, "no retransmission of a refusal")
        #expect(noEnd(signalling))
    }

    @Test func noAnswerFromTheVaultByExpRollsBackAndRetransmitsOnceWithTheSameId() async throws {
        let m = machine()
        let e = try await activeCallee(m)
        let gate = Gate()
        signalling.updateReply = { u in
            if u.role == .answer, signalling.updates.count == 1 { await gate.wait() }
            return u.role == .offer ? CallUpdateReply(exp: Self.vaultNow.addingTimeInterval(30), now: Self.vaultNow)
                : CallUpdateReply(exp: nil, now: nil)
        }
        // 12 s on the vault's clock, nowhere near the phone's.
        signalling.deliver(peer(.offer, 1, ahead: 12))
        await runCurrent()
        await advance(11_990)
        #expect(signalling.updates.count == 1)
        await advance(20)
        #expect(signalling.updates.count >= 2)
        #expect(signalling.maxSameIdInFlight == 1, "the first request is over before its retransmission goes")
        #expect(signalling.updates[0].innerID == signalling.updates[1].innerID && signalling.updates[0].innerID != nil)
        #expect(signalling.updates[0].sdp == signalling.updates[1].sdp)
        #expect(updateCalls(e).prefix(2) == ["prepareUpdateAnswer(audio)", "rollbackUpdate"])
        // The retransmission's `{}`: the answer was accepted after all, so an offer restores the current state.
        #expect(roles(signalling) == ["answer 1", "answer 1", "offer 2"])
        #expect(updateCalls(e).last == "createUpdateOffer(audio, restart: true)")
        gate.open()
        await runCurrent()
        #expect(roles(signalling).count == 3, "the first request's late reply changes nothing more")
        #expect(!e.calls.contains("commitUpdateAnswer"))
    }

    @Test func aRetransmissionThatIsRefusedLeavesTheCallAsItWas() async throws {
        let m = machine()
        let e = try await activeCallee(m)
        let gate = Gate()
        signalling.updateReply = { _ in
            if signalling.updates.count == 1 {
                await gate.wait()
                return CallUpdateReply(exp: nil, now: nil)
            }
            throw CallUpdateRefused.notFound
        }
        signalling.deliver(peer(.offer, 1))
        await advance(30_001)
        #expect(roles(signalling) == ["answer 1", "answer 1"])
        #expect(!e.calls.contains("commitUpdateAnswer"))
        await advance(120_000)
        #expect(roles(signalling).count == 2)
        #expect(try live(m).phase == .active)
        _ = gate
    }

    @Test func aVideoOfferIsAnsweredAsAudioLikeNotNow() async throws {
        let m = machine()
        let e = try await activeCallee(m)
        signalling.deliver(peer(.offer, 1, media: "video", sdp: Self.audioSdp + Self.videoSection))
        await runCurrent()
        #expect(updateCalls(e) == ["prepareUpdateAnswer(audio)", "commitUpdateAnswer"])
        #expect(signalling.updates.map(\.media) == ["audio"])
        #expect(try live(m).media == .audio)
    }

    @Test func anAnswerTheEngineCannotMakeIsNotSentAndTheCallGoesOn() async throws {
        let m = machine()
        let e = try await activeCallee(m)
        e.updateFails = ["prepareUpdateAnswer"]
        signalling.deliver(peer(.offer, 1))
        await runCurrent()
        #expect(signalling.updates.isEmpty)
        #expect(updateCalls(e) == ["prepareUpdateAnswer(audio)", "rollbackUpdate"])
        #expect(try live(m).phase == .active)
        // Unusable media in the offer ends the call, as the call's own offer does.
        e.updateFails = []
        e.onRemoteSdp = { throw MediaNotEncryptedError("2 media sections") }
        signalling.deliver(peer(.offer, 2))
        await runCurrent()
        #expect(try ended(m).reason == .notEncrypted)
    }

    @Test func aPeerOfferIsNotAnsweredWhileAnotherIsHeldOrForAFormOneCallOrBeforeTheCallIsActive() async throws {
        let m = machine()
        let e = try await activeCallee(m)
        let gate = Gate()
        signalling.updateReply = { _ in
            await gate.wait()
            return CallUpdateReply(exp: nil, now: nil)
        }
        signalling.deliver(peer(.offer, 1))
        await runCurrent()
        signalling.deliver(peer(.offer, 2))
        await runCurrent()
        #expect(e.calls.filter { $0.hasPrefix("prepareUpdateAnswer") }.count == 1)
        gate.open()
        await runCurrent()
        m.hangUp()
        await runCurrent()
        m.dismiss()

        // Form 1, and one while connecting: nothing is applied.
        signalling.deliver(offer("01JB2Z6V9K3M4N5P6Q7R8S9T70"))
        await runCurrent()
        m.answer()
        await runCurrent()
        let early = engines.last
        await connect(early)
        let before = signalling.updates.count
        signalling.deliver(.update(CallUpdate(
            callId: "01JB2Z6V9K3M4N5P6Q7R8S9T70", seq: 1, role: .offer, media: "audio", sdp: Self.audioSdp, deviceIk: filled(32, 7),
            exp: Self.vaultNow.addingTimeInterval(30), now: Self.vaultNow
        )))
        await runCurrent()
        #expect(signalling.updates.count == before && !early.calls.contains { $0.hasPrefix("prepareUpdate") })
    }

    // The caller's offer wins. As the callee, the own open offer is rolled back, the caller's answered, and the change sent again
    // with a higher seq, whatever the two seqs are.
    @Test func theCalleeRollsItsOwnOfferBackAnswersTheCallersAndSendsItsChangeAgain() async throws {
        let paths = FakePaths()
        let m = machine(network: paths)
        let e = try await activeCallee(m)
        await networkChanged(paths)
        await advance(2001)
        #expect(roles(signalling) == ["offer 1"])
        // The caller's offer, with the same seq: a glare.
        signalling.deliver(peer(.offer, 1))
        await runCurrent()
        #expect(roles(signalling) == ["offer 1", "answer 1", "offer 2"])
        #expect(updateCalls(e) == [
            "createUpdateOffer(audio, restart: true)", "rollbackUpdate", "prepareUpdateAnswer(audio)", "commitUpdateAnswer",
            "createUpdateOffer(audio, restart: true)",
        ])
        // The own offer's rollback is gone: only the new one's counts.
        await advance(34_900)
        #expect(!e.calls.dropLast().contains("rollbackUpdate") || e.calls.filter { $0 == "rollbackUpdate" }.count == 1)
        #expect(try live(m).updateFailures == 0)
    }

    @Test func theCallerAnswersThePeersOfferWhileItsOwnIsOpenAndItsOwnOffersAnswerRestoresTheState() async throws {
        let paths = FakePaths()
        let m = machine(network: paths)
        let e = try await activeCaller(m)
        await networkChanged(paths)
        await advance(2001)
        signalling.deliver(peer(.offer, 1))
        await runCurrent()
        #expect(roles(signalling).prefix(2) == ["offer 1", "answer 1"])
        // Its own offer 1 is abandoned and the change went out again as offer 2; the peer's answer for offer 1 is met with a restoring
        // offer, which waits until offer 2 is over.
        #expect(roles(signalling) == ["offer 1", "answer 1", "offer 2"])
        signalling.deliver(peer(.answer, 1))
        await runCurrent()
        #expect(!e.calls.contains { $0.hasPrefix("acceptUpdateAnswer") })
        #expect(roles(signalling) == ["offer 1", "answer 1", "offer 2"])
        signalling.deliver(peer(.answer, 2))
        await runCurrent()
        #expect(roles(signalling) == ["offer 1", "answer 1", "offer 2", "offer 3"], "the restoring offer")
    }

    @Test func aCallersOfferThatTheVaultRefusedBusyWhileThePeersWasFirstIsSentAgainAfterThirtySeconds() async throws {
        let paths = FakePaths()
        let m = machine(network: paths)
        let e = try await activeCaller(m)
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
        // The peer's offer is delivered while the own is with the vault: its vault took the peer's first.
        signalling.deliver(peer(.offer, 1))
        await runCurrent()
        #expect(updateCalls(e).suffix(3) == ["rollbackUpdate", "prepareUpdateAnswer(audio)", "commitUpdateAnswer"])
        gate.open()
        await runCurrent()
        #expect(roles(signalling) == ["offer 1", "answer 1"])
        await advance(29_990)
        #expect(roles(signalling).count == 2)
        await advance(20)
        #expect(roles(signalling) == ["offer 1", "answer 1", "offer 2"])
        #expect(try live(m).updateFailures == 0)
    }

    @Test func anAnswerForAnOfferAlreadyRolledBackIsMetWithAnOfferThatRestoresTheState() async throws {
        let paths = FakePaths()
        let m = machine(network: paths)
        let e = try await activeCaller(m)
        await networkChanged(paths)
        await advance(2001)
        await advance(35_000)
        #expect(try live(m).updateFailures == 1)
        #expect(e.calls.last == "rollbackUpdate")
        // Late, within the vault's grace: the peer applied the rolled-back offer.
        signalling.deliver(peer(.answer, 1))
        await runCurrent()
        #expect(!e.calls.contains { $0.hasPrefix("acceptUpdateAnswer") })
        #expect(roles(signalling) == ["offer 1", "offer 2"])
        #expect(updateCalls(e).last == "createUpdateOffer(audio, restart: true)")
        // Once only.
        signalling.deliver(peer(.answer, 1))
        await runCurrent()
        #expect(roles(signalling).count == 2)
    }
}
