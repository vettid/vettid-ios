import Foundation
import Testing
import VettIDCrypto
@testable import VettIDCalls
@testable import VettIDVault

/// The default network's paths, given by the test.
@MainActor
final class FakePaths: NetworkPathMonitor {
    private let stream: AsyncStream<NetworkPath>
    private let cont: AsyncStream<NetworkPath>.Continuation

    init() { (stream, cont) = AsyncStream.makeStream(of: NetworkPath.self) }

    func paths() -> AsyncStream<NetworkPath> { stream }

    func send(_ p: NetworkPath) { cont.yield(p) }

    static let wifi = NetworkPath(satisfied: true, link: .wifi)
    static let cellular = NetworkPath(satisfied: true, link: .cellular)
    static let offline = NetworkPath(satisfied: false, link: .none)
}

/// (C4, VAULT-MESSAGING 0.98.0 §10.10 "Changing a call") This device's own offer: an ICE restart after a change of network.
extension CallMachineTests {
    /// The vault's clock in these tests is nowhere near the test clock's: a timer that compared `exp` with the phone's own
    /// clock would be wrong by decades.
    static let vaultNow = Date(timeIntervalSince1970: 4_000_000_000)

    nonisolated static let audioSdp = "v=0\r\nm=audio 9 UDP/TLS/RTP/SAVPF 111\r\na=rtpmap:111 opus/48000/2\r\n"
    nonisolated static let videoSection = "m=video 9 UDP/TLS/RTP/SAVPF 96\r\na=rtpmap:96 VP8/90000\r\n"

    func peer(
        _ role: CallUpdateRole, _ seq: Int, media: String = "audio", ahead: TimeInterval = 30, sdp: String = audioSdp
    ) -> SignalEvent {
        .update(CallUpdate(
            callId: callId, seq: seq, role: role, media: media, sdp: sdp, deviceIk: filled(32, 7),
            exp: role == .offer ? Self.vaultNow.addingTimeInterval(ahead) : nil, now: role == .offer ? Self.vaultNow : nil
        ))
    }

    func connect(_ e: FakeEngine) async {
        e.emit(.connection(.connected))
        e.emit(.cryptor(.receive, .ok))
        await runCurrent()
    }

    /// An incoming form 2 call, answered and active.
    func activeCallee(_ m: CallMachine) async throws -> FakeEngine {
        signalling.deliver(offer(formTwo: true))
        await runCurrent()
        m.answer()
        await runCurrent()
        let e = engines.last
        await connect(e)
        #expect(try live(m).phase == .active)
        return e
    }

    /// An outgoing form 2 call, answered and active.
    func activeCaller(_ m: CallMachine) async throws -> FakeEngine {
        signalling.startResult = { PlacedCall(callId: callId, exp: at(45_000), formTwo: true) }
        m.call("conn-1")
        await runCurrent()
        signalling.deliver(answerEvent().0)
        await runCurrent()
        let e = engines.last
        await connect(e)
        #expect(try live(m).phase == .active)
        return e
    }

    func updateCalls(_ e: FakeEngine) -> [String] { e.calls.filter { $0.contains("pdate") || $0.contains("ollback") } }

    /// A change of network: the paths wifi, then cellular, seen by an active call.
    func networkChanged(_ paths: FakePaths) async {
        paths.send(FakePaths.wifi)
        await runCurrent()
        paths.send(FakePaths.cellular)
        await runCurrent()
    }

    @Test func aChangeOfNetworkSendsAnIceRestartAfterTwoSecondsWithNoFurtherChange() async throws {
        let paths = FakePaths()
        let m = machine(network: paths)
        let e = try await activeCaller(m)
        // The first reading is the baseline, not a change; a change, then another a second later: one offer, 2 s after the last.
        paths.send(FakePaths.wifi)
        await runCurrent()
        paths.send(FakePaths.cellular)
        await advance(1000)
        paths.send(FakePaths.wifi)
        await advance(1999)
        #expect(signalling.updates.isEmpty)
        await advance(2)
        #expect(signalling.updates.count == 1)
        #expect(signalling.updates[0].role == .offer && signalling.updates[0].seq == 1 && signalling.updates[0].media == "audio")
        #expect(signalling.updates[0].callId == callId && signalling.updates[0].innerID == nil)
        #expect(updateCalls(e) == ["createUpdateOffer(audio, restart: true)"])
        // The same path again is no change.
        paths.send(FakePaths.wifi)
        await advance(5000)
        #expect(signalling.updates.count == 1)
    }

    @Test func theAnswerIsAppliedAndTheNextOfferTakesTheNextSeq() async throws {
        let paths = FakePaths()
        let m = machine(network: paths)
        let e = try await activeCaller(m)
        m.session?.iceMessages = 40
        await networkChanged(paths)
        await advance(2001)
        #expect(m.session?.iceMessages == 0, "an accepted offer starts the count of call.ice again")
        // A wrong `seq` is no answer to it; the right one is applied.
        signalling.deliver(peer(.answer, 2))
        await runCurrent()
        #expect(!e.calls.contains { $0.hasPrefix("acceptUpdateAnswer") })
        signalling.deliver(peer(.answer, 1))
        await runCurrent()
        #expect(e.calls.last == "acceptUpdateAnswer(audio)")
        #expect(try live(m).media == .audio && m.session?.update.failures == 0)
        // Nothing is open any more: the next change is sent at once, with the next `seq`.
        paths.send(FakePaths.wifi)
        await advance(2001)
        #expect(signalling.updates.map(\.seq) == [1, 2])
        // The first offer's rollback is gone with its answer: only the second's, unanswered, rolls back.
        signalling.deliver(peer(.answer, 2))
        await runCurrent()
        await advance(60_000)
        #expect(!e.calls.contains("rollbackUpdate"))
    }

    // The rollback counts exp − now + 5 s from the receipt of {exp, now}, whatever the phone's own clock says.
    @Test(arguments: [4_000_000_000.0, 1_000.0]) func theRollbackIsOnTheVaultsClockFromReceipt(vault: Double) async throws {
        let paths = FakePaths()
        let m = machine(network: paths)
        let e = try await activeCaller(m)
        signalling.updateReply = { _ in
            CallUpdateReply(exp: Date(timeIntervalSince1970: vault + 20), now: Date(timeIntervalSince1970: vault))
        }
        await networkChanged(paths)
        await advance(2001)
        #expect(signalling.updates.count == 1)
        await advance(24_990)
        #expect(!e.calls.contains("rollbackUpdate"), "20 s + 5 s are not over")
        #expect(m.session?.update.failures == 0)
        await advance(20)
        #expect(e.calls.last == "rollbackUpdate")
        #expect(m.session?.update.failures == 1)
        #expect(try live(m).phase == .active, "the call goes on")
        #expect(noEnd(signalling))
    }

    @Test(arguments: [
        CallUpdateRefused.notFound, .badRequest(highest: nil), .limit(max: 10), .unsupportedType, .formOneCall,
    ]) func aRefusedOfferIsRolledBackAndTheCallGoesOn(refusal: CallUpdateRefused) async throws {
        let paths = FakePaths()
        let m = machine(network: paths)
        let e = try await activeCaller(m)
        signalling.updateReply = { _ in throw refusal }
        await networkChanged(paths)
        await advance(2001)
        #expect(e.calls.last == "rollbackUpdate")
        #expect(try m.session?.update.failures == 1 && live(m).phase == .active)
        // Not worked around: no retry, whatever the time.
        await advance(120_000)
        #expect(signalling.updates.count == 1)
        #expect(noEnd(signalling))
    }

    @Test func anAnswerWithVideoToAnAudioOfferIsNotUsed() async throws {
        let paths = FakePaths()
        let m = machine(network: paths)
        let e = try await activeCaller(m)
        await networkChanged(paths)
        await advance(2001)
        signalling.deliver(peer(.answer, 1, media: "video"))
        await runCurrent()
        #expect(!e.calls.contains { $0.hasPrefix("acceptUpdateAnswer") })
        // Rolled back, and an offer restoring the state follows: the peer has applied its side of the answer.
        #expect(e.calls.suffix(2) == ["rollbackUpdate", "createUpdateOffer(audio, restart: true)"])
        #expect(roles(signalling) == ["offer 1", "offer 2"])
        #expect(try m.session?.update.failures == 1 && live(m).media == .audio)
    }

    @Test func anOfferTheEngineCannotMakeOrAnAnswerItCannotApplyFailsTheChangeNotTheCall() async throws {
        let paths = FakePaths()
        let m = machine(network: paths)
        let e = try await activeCaller(m)
        e.updateFails = ["createUpdateOffer"]
        await networkChanged(paths)
        await advance(2001)
        #expect(signalling.updates.isEmpty)
        #expect(try m.session?.update.failures == 1 && live(m).phase == .active)

        e.updateFails = ["acceptUpdateAnswer"]
        paths.send(FakePaths.wifi)
        await advance(2001)
        signalling.deliver(peer(.answer, 1))
        await runCurrent()
        #expect(try m.session?.update.failures == 2 && live(m).phase == .active)
        // The peer applied the answer: an offer restoring the state follows the rollback.
        #expect(e.calls.suffix(3) == ["acceptUpdateAnswer(audio)", "rollbackUpdate", "createUpdateOffer(audio, restart: true)"])
        #expect(roles(signalling) == ["offer 1", "offer 2"])

        // An answer with media outside the frame encryption is a failure of the call, as the call's own answer is.
        e.updateFails = []
        paths.send(FakePaths.cellular)
        await advance(2001)
        e.onRemoteSdp = { throw MediaNotEncryptedError("2 media sections") }
        signalling.deliver(peer(.answer, 2))
        await runCurrent()
        #expect(try ended(m).reason == .notEncrypted)
    }

    @Test func staleSeqsInARowAreCaughtUpEachTimeWhileTheyRaiseTheSeq() async throws {
        let paths = FakePaths()
        let m = machine(network: paths)
        let e = try await activeCaller(m)
        var refused = 0
        signalling.updateReply = { _ in
            refused += 1
            if refused == 1 { throw CallUpdateRefused.badRequest(highest: 7) }
            if refused == 2 { throw CallUpdateRefused.badRequest(highest: 12) }
            return CallUpdateReply(exp: Self.vaultNow.addingTimeInterval(30), now: Self.vaultNow)
        }
        await networkChanged(paths)
        await advance(2001)
        #expect(signalling.updates.map(\.seq) == [1, 8, 13])
        #expect(m.session?.update.failures == 0)
        #expect(e.calls.filter { $0 == "rollbackUpdate" }.count == 2)
        signalling.deliver(peer(.answer, 13))
        await runCurrent()
        paths.send(FakePaths.wifi)
        await advance(2001)
        #expect(signalling.updates.map(\.seq) == [1, 8, 13, 14])
    }

    @Test func theSeventeenthStaleReplyInARowFailsTheChange() async throws {
        let paths = FakePaths()
        let m = machine(network: paths)
        _ = try await activeCaller(m)
        // Every offer is answered stale with `highest` = the seq it sent: each retry raises the seq by one.
        signalling.updateReply = { u in throw CallUpdateRefused.badRequest(highest: u.seq) }
        await networkChanged(paths)
        await advance(2001)
        #expect(signalling.updates.map(\.seq) == Array(1...17))
        #expect(m.session?.update.failures == 1)
        await advance(120_000)
        #expect(signalling.updates.count == 17)
    }

    @Test func aStaleReplyThatDoesNotRaiseTheSeqFailsTheChange() async throws {
        let paths = FakePaths()
        let m = machine(network: paths)
        _ = try await activeCaller(m)
        signalling.updateReply = { _ in throw CallUpdateRefused.badRequest(highest: 0) }
        await networkChanged(paths)
        await advance(120_000)
        #expect(signalling.updates.map(\.seq) == [1])
        #expect(m.session?.update.failures == 1)
    }

    @Test func aBusyOfferIsRetriedThirtySecondsAfterAndThePeersIsAnsweredFirst() async throws {
        let paths = FakePaths()
        let m = machine(network: paths)
        let e = try await activeCaller(m)
        var first = true
        signalling.updateReply = { u in
            if u.role == .offer, first {
                first = false
                throw CallUpdateRefused.busy
            }
            return u.role == .offer ? CallUpdateReply(exp: Self.vaultNow.addingTimeInterval(30), now: Self.vaultNow)
                : CallUpdateReply(exp: nil, now: nil)
        }
        await networkChanged(paths)
        await advance(2001)
        #expect(m.session?.update.failures == 0, "busy is not a failure")
        // The peer's offer came first: it is answered.
        signalling.deliver(peer(.offer, 1))
        await runCurrent()
        #expect(signalling.updates.map { "\($0.role.rawValue) \($0.seq)" } == ["offer 1", "answer 1"])
        #expect(e.calls.last == "commitUpdateAnswer")
        await advance(29_900)
        #expect(signalling.updates.count == 2, "not before 30 s")
        await advance(200)
        #expect(signalling.updates.map { "\($0.role.rawValue) \($0.seq)" } == ["offer 1", "answer 1", "offer 2"])
    }

    @Test func noOfferForAForm1CallOrACallThatIsNotActive() async throws {
        let paths = FakePaths()
        let m = machine(network: paths)
        // Form 1: placed as the S10 vault does.
        signalling.startResult = { PlacedCall(callId: callId, exp: at(45_000)) }
        m.call("conn-1")
        await runCurrent()
        signalling.deliver(answerEvent().0)
        await runCurrent()
        await connect(engines.last)
        await networkChanged(paths)
        await advance(10_000)
        #expect(signalling.updates.isEmpty && !engines.last.calls.contains { $0.hasPrefix("createUpdate") })
        m.hangUp()
        await runCurrent()
        m.dismiss()

        // Form 2, but still connecting (the media is not up).
        signalling.startResult = { PlacedCall(callId: callId, exp: at(45_000), formTwo: true) }
        m.call("conn-1")
        await runCurrent()
        signalling.deliver(answerEvent().0)
        await runCurrent()
        #expect(try live(m).phase == .connecting)
        paths.send(FakePaths.wifi)
        await runCurrent()
        paths.send(FakePaths.cellular)
        await advance(10_000)
        #expect(signalling.updates.isEmpty)
    }

    @Test func aSettledOfflinePathSendsNothingAndTheNetworkComingBackIsAChangeOfItsOwn() async throws {
        let paths = FakePaths()
        let m = machine(network: paths)
        _ = try await activeCaller(m)
        paths.send(FakePaths.wifi)
        await runCurrent()
        paths.send(FakePaths.offline)
        await advance(10_000)
        #expect(signalling.updates.isEmpty)
        paths.send(FakePaths.cellular)
        await advance(2001)
        #expect(signalling.updates.count == 1)
        _ = m
    }

    @Test func theCallShowsReconnectingWhileTheMediaIsDown() async throws {
        let m = machine()
        let e = try await activeCaller(m)
        e.emit(.connection(.disconnected))
        await runCurrent()
        #expect(try live(m).reconnecting)
        e.emit(.connection(.connected))
        await runCurrent()
        #expect(try !live(m).reconnecting)
    }

    @Test func aRestartWantedWhileAPeerOfferIsHeldGoesAfterItIsAnswered() async throws {
        let paths = FakePaths()
        let m = machine(network: paths)
        let e = try await activeCaller(m)
        let gate = Gate()
        signalling.updateReply = { u in
            if u.role == .answer { await gate.wait() }
            return u.role == .offer ? CallUpdateReply(exp: Self.vaultNow.addingTimeInterval(30), now: Self.vaultNow)
                : CallUpdateReply(exp: nil, now: nil)
        }
        signalling.deliver(peer(.offer, 1))
        await runCurrent()
        await networkChanged(paths)
        await advance(2001)
        #expect(signalling.updates.map(\.role) == [.answer], "never an offer while the peer's is unanswered")
        gate.open()
        await runCurrent()
        #expect(signalling.updates.map { "\($0.role.rawValue) \($0.seq)" } == ["answer 1", "offer 2"])
        #expect(e.calls.suffix(2) == ["commitUpdateAnswer", "createUpdateOffer(audio, restart: true)"])
    }
}
