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
}
