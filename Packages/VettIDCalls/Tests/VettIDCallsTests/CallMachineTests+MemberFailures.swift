import Foundation
import Testing
@testable import VettIDCalls
@testable import VettIDVault

/// (ANDROID-PLAN §4 "Video in calls (C4)") "Couldn't change the call. It's still going." is for a change the member made: video on,
/// or the final failure of a drop. The restart after a change of network fails silently: the call goes on.
extension CallMachineTests {
    @Test func theFailureOfTheRestartAfterAChangeOfNetworkIsNotCounted() async throws {
        let paths = FakePaths()
        let m = machine(network: paths)
        _ = try await activeCaller(m)
        signalling.updateReply = { _ in throw CallUpdateRefused.notFound }
        await networkChanged(paths)
        await advance(2001)
        #expect(signalling.updates.count == 1)
        #expect(try live(m).updateFailures == 0 && live(m).phase == .active, "silent: the call goes on")
    }

    @Test func theFailureOfAVideoRequestIsCountedOnce() async throws {
        let m = machine()
        _ = try await activeCaller(m)
        signalling.updateReply = { _ in throw CallUpdateRefused.notFound }
        m.requestVideo()
        await runCurrent()
        #expect(try live(m).updateFailures == 1 && live(m).media == .audio)
        await advance(120_000)
        #expect(try live(m).updateFailures == 1, "once for the change")
    }

    @Test func aRestartThatCarriesTheMembersVideoRequestIsTheMembersChange() async throws {
        let paths = FakePaths()
        let m = machine(network: paths)
        let e = try await activeCaller(m)
        e.updateFails = ["createUpdateOffer"]
        m.requestVideo()
        await networkChanged(paths)
        await advance(2001)
        #expect(try live(m).updateFailures >= 1, "the video request was in it: the member is told")
    }

    /// A late refusal of an earlier offer that was lost is judged by that offer's change, not by the latest offer sent.
    @Test func aLostVideoRequestRefusedAfterARestartWasSentIsTheMembersFailure() async throws {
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
        m.requestVideo()
        await advance(100)
        signalling.deliver(peer(.offer, 1))
        await runCurrent()
        await networkChanged(paths)
        await advance(2001)
        #expect(roles(signalling).contains("offer 2"), "the restart was the latest offer sent")
        gate.open()
        await advance(100)
        #expect(try live(m).updateFailures == 1, "the lost offer was the member's video request")
    }

    @Test func aLostRestartRefusedAfterAVideoRequestWasSentIsNotTheMembersFailure() async throws {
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
        m.requestVideo()
        await advance(100)
        #expect(roles(signalling).contains("offer 2"), "the video request was the latest offer sent")
        gate.open()
        await advance(100)
        #expect(try live(m).updateFailures == 0, "the lost offer was the restart: silent")
    }

    // MARK: a drop that is sent again keeps whose it is

    @Test func theDropFollowingALostAnswerIsNotTheMembersWhateverItsRetriesDo() async throws {
        let m = machine()
        let e = try await activeVideoCaller(m)
        let s = try #require(m.session)
        // The member said no to the peer's video question and the answer was lost: the drop is the machine's follow-up.
        e.updateFails = ["createUpdateOffer"]
        m.answerLost(s, PeerUpdate(seq: 1, answerMedia: .audio, offeredMedia: .video, innerID: "x"))
        m.servicePending(s)
        await runCurrent()
        #expect(updateCalls(e).filter { $0.hasPrefix("createUpdateOffer(audio") }.count == 3, "the attempt and two retries")
        #expect(s.update.failures == 3 && s.update.memberFailures == 0)
        #expect(try live(m).updateFailures == 0, "nothing is said to the member")
    }

    @Test func aMembersOwnDropThatFailsForGoodIsCountedOnce() async throws {
        let m = machine()
        let e = try await activeVideoCaller(m)
        e.updateFails = ["createUpdateOffer"]
        m.dropVideo()
        await runCurrent()
        #expect(try live(m).updateFailures == 1 && m.session?.update.failures == 3, "the retries are not counted")
    }

    @Test(arguments: [true, false]) func aRestartFailingWhileADropIsPendingQueuesTheDropWithItsOwnFlag(dropAsked: Bool) async throws {
        let paths = FakePaths()
        let m = machine(network: paths)
        let e = try await activeVideoCaller(m)
        let s = try #require(m.session)
        // A drop that is pending: sent before and not applied by the peer (the peer is still in video).
        s.update.media = .audio
        s.update.dropAsked = dropAsked
        e.updateFails = ["createUpdateOffer"]
        await networkChanged(paths)
        await advance(2001)
        #expect(s.update.failures >= 2, "the restart and the drop attempts failed")
        #expect(try live(m).updateFailures == (dropAsked ? 1 : 0), "the restart is never the member's; the drop's final failure once")
    }
}

extension CallMachineTests {
    /// The member's drop is refused while a restart is queued behind it: the restart carries the drop (it says audio), so the drop is
    /// counted at that offer's outcome, once, and not at once.
    @Test(arguments: [true, false])
    func aDropThatFailsWithAnotherChangeQueuedCountsAtTheQueuedOffersOutcome(queuedFails: Bool) async throws {
        let paths = FakePaths()
        let m = machine(network: paths)
        _ = try await activeVideoCaller(m)
        let gate = Gate()
        var offers = 0
        signalling.updateReply = { u in
            guard u.role == .offer else { return CallUpdateReply(exp: nil, now: nil) }
            offers += 1
            if offers == 1 {
                await gate.wait()
                throw CallUpdateRefused.notFound
            }
            if queuedFails { throw CallUpdateRefused.notFound }
            return CallUpdateReply(exp: Self.vaultNow.addingTimeInterval(30), now: Self.vaultNow)
        }
        m.dropVideo()
        await runCurrent()
        await networkChanged(paths)
        await advance(2001)
        #expect(offers == 1, "the restart waits behind the open drop")
        gate.open()
        await advance(100)
        #expect(offers == 2, "the queued offer is sent, carrying audio")
        #expect(try live(m).updateFailures == (queuedFails ? 1 : 0), "counted at the queued offer's outcome, once")
        if !queuedFails {
            // The peer answers it: the drop is applied, and nothing is said.
            let seq = try #require(signalling.updates.last?.seq)
            signalling.deliver(peer(.answer, seq, media: "audio"))
            await runCurrent()
        }
        await advance(120_000)
        #expect(try live(m).updateFailures == (queuedFails ? 1 : 0))
    }

    @Test func aDropThatFailsWithNothingQueuedStillCountsAtOnce() async throws {
        let m = machine()
        _ = try await activeVideoCaller(m)
        signalling.updateReply = { _ in throw CallUpdateRefused.notFound }
        m.dropVideo()
        await runCurrent()
        #expect(try live(m).updateFailures == 1)
    }
}
