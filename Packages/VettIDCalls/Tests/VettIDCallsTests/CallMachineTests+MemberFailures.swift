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
}
