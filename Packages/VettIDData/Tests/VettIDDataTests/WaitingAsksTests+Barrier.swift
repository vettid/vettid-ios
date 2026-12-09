import Foundation
import Testing
@testable import VettIDData
@testable import VettIDVault

/// The replay barrier while the replay waits for the feed's full read (IOS-PLAN 0.1.96 §4.12): a full read that fails, or
/// a release pause that defers the replay, brings it down, the window staying open for the read that succeeds.
extension WaitingAsksTests {
    @Test func aFailedFullReadBringsTheBarrierDownAndTheReplayStillComes() async throws {
        let ops = FakeFeedOps()
        let t = now
        let f = FeedManager(ops: { ops }, now: { t })
        var barrier: [Bool] = [], replayed: [String] = []
        f.onReplayBarrier = { barrier.append($0) }
        f.onWaitingAsk = { replayed.append($0.itemID) }
        let ask = ops.add(Self.signIn, at: now.addingTimeInterval(-60), ref: "r1")
        f.openWaitingAsks()
        f.replayWaitingAsks([signIn("r1", exp: now.addingTimeInterval(200))])
        #expect(barrier == [true])
        ops.failing = ["list"]
        await #expect(throws: (any Error).self) { try await f.refresh() }
        #expect(barrier == [true, false], "the read failed: an owed banner no longer waits")
        ops.failing = []
        try await f.refresh()
        #expect(replayed == [ask.itemID], "the window stayed open")
    }

    @Test func aPausedReplayBringsTheBarrierDown() async throws {
        let ops = FakeFeedOps()
        let t = now
        var paused = true
        let f = FeedManager(ops: { ops }, paused: { paused }, now: { t })
        var barrier: [Bool] = [], replayed: [String] = []
        f.onReplayBarrier = { barrier.append($0) }
        f.onWaitingAsk = { replayed.append($0.itemID) }
        let ask = ops.add(Self.signIn, at: now.addingTimeInterval(-60), ref: "r1")
        f.openWaitingAsks()
        f.replayWaitingAsks([signIn("r1", exp: now.addingTimeInterval(200))])
        try await f.refresh()
        #expect(barrier == [true, false] && replayed.isEmpty, "paused: down, the replay waiting")
        paused = false
        try await f.refresh()
        #expect(replayed == [ask.itemID])
    }
}
