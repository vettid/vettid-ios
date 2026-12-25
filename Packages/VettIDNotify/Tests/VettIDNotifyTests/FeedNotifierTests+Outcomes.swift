import Foundation
import Testing
import VettIDData
import VettIDVault
@testable import VettIDNotify

/// What an add's answer, and a votes list read still under way, mean for a later posting of the same item.
extension FeedNotifierTests {
    private func entry(_ id: String, kind: String) -> FeedItem {
        FeedItem(itemID: id, seq: 1, kind: kind, at: "2026-10-09T12:00:00Z", status: "active", connectionID: "c1", ref: "p1")
    }

    /// An alerting add still under way when a passive notification of the item is posted in its place: the add's answer is not the
    /// passive posting's, so it sets no mark for the banner and does not hold up a hide ask (nor does the passive add's own,
    /// which is not a `vote.result`'s).
    @Test(arguments: [true, false]) func anOlderAddsAnswerIsNotTakenForAPassivePostings(_ took: Bool) async {
        let w = World()
        w.poster.held = true
        w.arrive(entry("r1", kind: "connection.authenticate.requested"))
        #expect(w.poster.answers.count == 1)
        // The same item replayed, now posted passively (a kind of Vault activity).
        _ = w.notifier.replayed(entry("r1", kind: "vote.open"))
        #expect(w.poster.answers.count == 2)
        // The real poster answers false for an add that was replaced; either answer is the older posting's.
        w.poster.answers[0](took)
        #expect(!w.notifier.alerted.contains("r1"), "the older add alerts nothing of the passive posting")
        #expect(await !w.notifier.takeAlerted("r1"))
        #expect(w.notifier.isPosted("r1"), "the passive posting stands")
        // The passive posting's own add stays unanswered: a passive post other than a `vote.result`'s is not waited for.
        let started = ContinuousClock.now
        let hidden = await w.notifier.hides(itemID: "r1", kind: nil, ref: nil, connectionID: nil, wait: .seconds(5))
        #expect(hidden && ContinuousClock.now - started < .seconds(2), "the hide ask is not held up")
    }

    /// A `vote.result`'s hide ask waits for the list read and the posting after it, as one for an arrival waiting for the ledger does.
    @Test func aHideAskWaitsForAVoteResultsListRead() async {
        let w = World()
        w.votesSlow = .milliseconds(100)
        w.arrive(entry("v1", kind: "vote.result"))
        let started = ContinuousClock.now
        let hidden = await w.notifier.hides(itemID: "v1", kind: nil, ref: nil, connectionID: nil, wait: .seconds(5))
        #expect(hidden, "posted after the read")
        #expect(ContinuousClock.now - started < .seconds(2), "not by timing out")
        #expect(w.poster.shown["v1"] != nil)
        // The read is released once it ended: after the item goes, a hide ask does not wait for it.
        w.notifier.itemsChanged([])
        let again = ContinuousClock.now
        let hiddenAgain = await w.notifier.hides(itemID: "v1", kind: nil, ref: nil, connectionID: nil, wait: .seconds(5))
        #expect(!hiddenAgain)
        #expect(ContinuousClock.now - again < .seconds(2), "no read left to wait for")
    }
}
