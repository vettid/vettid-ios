import Foundation
import Testing
@testable import VettIDData
import VettIDDataTesting

/// A passed check's replay barrier (IOS-PLAN 0.1.96 §4.12): up as the check passes, before the approvals and the feed are
/// read again, and down once the replay has posted its asks, or when its read failed, is closed or the feed is cleared.
extension VaultManagerWaitingAsksTests {
    /// Records the barrier's changes, each with the number of asks replayed by then.
    final class BarrierLog {
        var steps: [String] = []
    }

    func barrierLog() -> BarrierLog {
        let log = BarrierLog()
        m.feed.onReplayBarrier = { [phone] up in log.steps.append("\(up ? "up" : "down") after \(phone.notified.replays.count)") }
        return log
    }

    /// The real order: the check passes (up), the approvals are merged, then the feed's full read replays the asks, and the
    /// barrier comes down only after they were posted.
    @Test func theBarrierIsUpFromTheCheckUntilTheReplayPosted() async throws {
        defer { phone.close() }
        let id = try await connected()
        service.advanceVaultClock(86_401)
        try await m.ownerChecks.refreshOwnerCheck()
        let expected = try asksWhileHeld(id)
        let log = barrierLog()
        #expect(try await m.ownerChecks.check(pin: pin, password: password) == .passed)
        #expect(await eventually { replays == expected }, "\(replays)")
        try await settled()
        let lastUp = try #require(log.steps.lastIndex { $0.hasPrefix("up") }, "\(log.steps)")
        #expect(Array(log.steps[(lastUp + 1)...]) == ["down after \(expected.count)"], "down only once posted: \(log.steps)")
    }

    /// This phone's check passes while the release gate already holds the features: no list is read until the lift, so the
    /// barrier comes down at once (an owed banner does not wait for the pause), and the lift's reads replay the asks once.
    @Test func aCheckPassedWhileTheReleaseGateHoldsLowersTheBarrierUntilTheLift() async throws {
        defer { phone.close() }
        let id = try await connected()
        service.advanceVaultClock(86_401)
        try await m.ownerChecks.refreshOwnerCheck()
        let expected = try asksWhileHeld(id)
        await failReleaseCheck()
        let log = barrierLog()
        #expect(try await m.ownerChecks.check(pin: pin, password: password) == .passed)
        let lastUp = try #require(log.steps.lastIndex { $0.hasPrefix("up") }, "\(log.steps)")
        #expect(Array(log.steps[(lastUp + 1)...]) == ["down after 0"], "down at once: \(log.steps)")
        #expect(m.asksToNotify && m.feed.arrivedSinceCheck != nil, "the replay waits for the lift")
        #expect(replays.isEmpty)
        await passReleaseCheck()
        #expect(await eventually { replays == expected }, "\(replays)")
        try await settled()
        #expect(replays == expected && live.isEmpty, "once, and nothing else")
        #expect(log.steps.last == "down after \(expected.count)", "\(log.steps)")
    }

    /// A failed `pending.list` read brings the barrier down (an owed banner no longer waits), the window staying open.
    @Test func aFailedReadBringsTheBarrierDown() async throws {
        defer { phone.close() }
        _ = try await connected()
        let log = barrierLog()
        m.replayDue(.here, stateEnded: true)
        #expect(log.steps.last == "up after 0")
        m.openAsksRead(.failed(stamp: m.asksFrom - 1))
        #expect(log.steps.last == "up after 0", "a read begun before the check does not count")
        m.openAsksRead(.failed(stamp: m.asksFrom))
        #expect(log.steps.last == "down after 0", "\(log.steps)")
        #expect(m.asksToNotify && m.feed.arrivedSinceCheck != nil, "the next read still replays")
    }

    /// A read with no `pending.list`, or a lock: down.
    @Test func anUnsupportedReadOrALockBringsTheBarrierDown() async throws {
        defer { phone.close() }
        _ = try await connected()
        let log = barrierLog()
        m.replayDue(.here, stateEnded: true)
        m.openAsksRead(.unsupported)
        #expect(log.steps.last == "down after 0", "\(log.steps)")
        m.replayDue(.here, stateEnded: true)
        #expect(log.steps.last == "up after 0")
        m.feed.clear(.lock)
        #expect(log.steps.last == "down after 0", "\(log.steps)")
    }

    /// The check's feed read fails (absorbed by `openNow`), then the approvals read succeeds with no further feed event: the
    /// barrier is down, so the owed banner shows; the replay still waits for the next full read.
    @Test func aFailedFeedReadThenAMergedReadLeavesTheBarrierDown() async throws {
        defer { phone.close() }
        let id = try await connected()
        let auth = try service.peerAsksAuthentication(id)
        #expect(await eventually { live == ["connection.authenticate.requested:\(auth)"] }, "arrived before the check")
        let log = barrierLog()
        m.replayDue(.here, stateEnded: true)
        #expect(log.steps.last == "up after 0")
        service.refuse("feed.list", with: "retry", times: 1)
        await m.feed.openNow()
        #expect(log.steps.last == "down after 0", "\(log.steps)")
        try await m.approvals.refreshApprovals(quietly: true, requests: false)
        #expect(!m.asksToNotify, "merged")
        #expect(log.steps.last == "down after 0", "still down: \(log.steps)")
        // The next full read replays: the replay's postings, then the barrier down after them.
        await m.feed.openNow()
        #expect(replays == ["connection.authenticate.requested:\(auth)"], "\(replays)")
        #expect(log.steps.last == "down after 1", "\(log.steps)")
    }
}
