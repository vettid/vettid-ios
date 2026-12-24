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
    /// passive posting's, so it sets no mark for the banner and does not hold up a hide ask.
    @Test func anOlderAddsAnswerIsNotTakenForAPassivePostings() async {
        let w = World()
        w.poster.held = true
        w.arrive(entry("r1", kind: "connection.authenticate.requested"))
        #expect(w.poster.answers.count == 1)
        // The same item replayed, now posted passively (a kind of Vault activity).
        _ = w.notifier.replayed(entry("r1", kind: "vote.open"))
        #expect(w.poster.answers.count == 2)
        w.poster.answers[0](true)
        #expect(!w.notifier.alerted.contains("r1"), "the older add alerts nothing of the passive posting")
        #expect(await !w.notifier.takeAlerted("r1"))
    }
}
