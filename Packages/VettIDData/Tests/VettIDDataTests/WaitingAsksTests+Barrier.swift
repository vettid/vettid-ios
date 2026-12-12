import Foundation
import Testing
@testable import VettIDData
import VettIDDataTesting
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

    /// The keys `pending.list` listed after the check go to the banner as the replay is asked for, before the full read and
    /// whether or not it succeeds; none with the window closed.
    @Test func theListedKeysGoOutBeforeTheFullRead() async throws {
        let ops = FakeFeedOps()
        let t = now
        let f = FeedManager(ops: { ops }, now: { t })
        var lists: [[String]] = []
        f.onWaitingList = { lists.append($0) }
        f.onWaitingAsk = { _ in }
        f.replayWaitingAsks([signIn("r0", exp: now.addingTimeInterval(200))])
        #expect(lists.isEmpty, "no window open")
        f.openWaitingAsks()
        ops.failing = ["list"]
        let listed = [signIn("r1", exp: now.addingTimeInterval(200)), signIn("r2", exp: nil)]
        f.replayWaitingAsks(listed)
        #expect(lists == [listed.map(\.key)], "before any full read")
        await #expect(throws: (any Error).self) { try await f.refresh() }
        #expect(lists.count == 1, "a failed read sends nothing more")
        ops.failing = []
        try await f.refresh()
        #expect(lists == [listed.map(\.key), listed.map(\.key)], "again with the full read, before the barrier comes down")
    }

    /// Read status decides nothing for the owed list (an item read elsewhere, Mark All Read); an ask that arrived live since
    /// the check was decided then, and is left out.
    @Test func theOwedListKeepsAReadItemsAskAndLeavesOutALiveArrival() async throws {
        let ops = FakeFeedOps()
        let t = now
        let f = FeedManager(ops: { ops }, now: { t })
        var lists: [[String]] = []
        var barrier: [Bool] = []
        f.onWaitingList = { lists.append($0) }
        f.onReplayBarrier = { barrier.append($0) }
        f.onWaitingAsk = { _ in }
        f.onArrival = { _ in }
        _ = ops.add(Self.signIn, at: now.addingTimeInterval(-60), ref: "r1", status: "read")
        try await f.refresh()
        f.openWaitingAsks()
        let live = ops.add(Self.signIn, at: now, ref: "r2")
        f.arrived(live)
        let listed = [signIn("r1", exp: nil), signIn("r2", exp: nil)]
        f.replayWaitingAsks(listed)
        try await f.refresh()
        #expect(lists.last == [listed[0].key], "the read item's ask stays; the live arrival is left out")
        #expect(barrier.last == false)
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

    /// The check's full read is in, then another full refresh starts and the approvals merge while it loads: the window and
    /// the approvals stay, and the asks are posted once, after that read.
    @Test func aMergeDuringASecondFullReadKeepsTheWindow() async throws {
        let ops = FakeFeedOps()
        let t = now
        let f = FeedManager(ops: { ops }, now: { t })
        var replayed: [String] = []
        f.onWaitingAsk = { replayed.append($0.itemID) }
        let ask = ops.add(Self.signIn, at: now.addingTimeInterval(-60), ref: "r1")
        f.openWaitingAsks()
        try await f.refresh()
        let gate = TestDeferred<Void>()
        // Released on any exit: a regression fails, never hangs.
        defer { gate.complete() }
        ops.listGate = gate
        let second = Task { try await f.refresh() }
        try #require(await eventually { f.load == .loading }, "the second read under way")
        f.replayWaitingAsks([signIn("r1", exp: now.addingTimeInterval(200))])
        #expect(replayed.isEmpty && f.arrivedSinceCheck != nil, "waits for the read under way")
        gate.complete()
        try await second.value
        #expect(replayed == [ask.itemID], "once, after it")
        ops.listGate = nil
        try await f.refresh()
        #expect(replayed == [ask.itemID], "the window closed")
    }

    /// The same with the second read failing before the merge: the window and the approvals stay for the next successful
    /// full read, and the barrier is down meanwhile.
    @Test func aMergeAfterAFailedSecondFullReadKeepsTheWindow() async throws {
        let ops = FakeFeedOps()
        let t = now
        let f = FeedManager(ops: { ops }, now: { t })
        var barrier: [Bool] = [], replayed: [String] = []
        f.onReplayBarrier = { barrier.append($0) }
        f.onWaitingAsk = { replayed.append($0.itemID) }
        let ask = ops.add(Self.signIn, at: now.addingTimeInterval(-60), ref: "r1")
        f.openWaitingAsks()
        try await f.refresh()
        ops.failing = ["list"]
        await #expect(throws: (any Error).self) { try await f.refresh() }
        f.replayWaitingAsks([signIn("r1", exp: now.addingTimeInterval(200))])
        #expect(replayed.isEmpty && f.arrivedSinceCheck != nil, "kept")
        #expect(barrier.last == false)
        ops.failing = []
        try await f.refresh()
        #expect(replayed == [ask.itemID], "once")
        try await f.refresh()
        #expect(replayed == [ask.itemID])
    }

    /// The release gate up as the full read would start (paused, so gated as well): no read, the barrier down; after the lift,
    /// one replay.
    @Test func aReadSkippedByTheReleaseGateBringsTheBarrierDown() async throws {
        let ops = FakeFeedOps()
        let t = now
        var paused = true
        let f = FeedManager(ops: { ops }, gated: { paused }, paused: { paused }, now: { t })
        var barrier: [Bool] = [], replayed: [String] = []
        f.onReplayBarrier = { barrier.append($0) }
        f.onWaitingAsk = { replayed.append($0.itemID) }
        let ask = ops.add(Self.signIn, at: now.addingTimeInterval(-60), ref: "r1")
        f.openWaitingAsks()
        f.replayWaitingAsks([signIn("r1", exp: now.addingTimeInterval(200))])
        try await f.refresh()
        #expect(barrier == [true, false] && replayed.isEmpty, "down, without a full read")
        #expect(!ops.calls.contains { $0.hasPrefix("list") })
        paused = false
        try await f.refresh()
        #expect(replayed == [ask.itemID])
    }
}
