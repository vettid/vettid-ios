import Foundation
import VettIDVault

/// A passed check's replay of the asks still waiting (owner decisions of 2026-11-15; IOS-PLAN §6.7, 0.1.96 §4.12): its window,
/// its run after the feed's first usable full read, and the barrier that holds owed in-app banners meanwhile.
extension FeedManager {
    /// A passed check ended the held or due state (owner decisions of 2026-11-15; ANDROID-PLAN 0.1.132 Notifications 7,
    /// IOS-PLAN §6.7): from now until the replay (``replayWaitingAsks(_:)``, ``closeWaitingAsks()`` or a ``clear()``), the
    /// items that arrive are noted, so that an ask notified live is not replayed as well.
    public func openWaitingAsks() {
        arrivedSinceCheck = []
        fullReadSinceCheck = false
        waitingReplay = nil
        onReplayBarrier(true)
    }

    /// No replay (none to make, or no longer: a hold, a lock).
    public func closeWaitingAsks() {
        closeWindow()
        onReplayBarrier(false)
    }

    /// The read of the waiting asks failed: the window stays open for the next read, but an owed banner no longer waits.
    public func waitingAsksReadFailed() {
        guard arrivedSinceCheck != nil else { return }
        onReplayBarrier(false)
    }

    private func closeWindow() {
        arrivedSinceCheck = nil
        fullReadSinceCheck = false
        waitingReplay = nil
    }

    /// Each ask still waiting (``WaitingAsks``, against [approvals] as `pending.list` listed them after the check) and not
    /// arrived since ``openWaitingAsks()`` is passed once to ``onWaitingAsk``, as a new arrival, after the feed's first
    /// full read since then (at once if it is in); nothing else of that read notifies. Closes the window; nothing when it
    /// is not open, or while held or due. Their keys go to ``onWaitingList`` first, and again once the replay has run
    /// (``owedKeys(_:since:)``).
    public func replayWaitingAsks(_ approvals: [PendingApproval]) {
        guard let since = arrivedSinceCheck else { return }
        onWaitingList(owedKeys(approvals, since: since))
        waitingReplay = approvals
        if fullReadSinceCheck { runWaitingReplay() }
    }

    func fullReadForWaitingAsks() {
        guard arrivedSinceCheck != nil else { return }
        fullReadSinceCheck = true
        runWaitingReplay()
    }

    private func runWaitingReplay() {
        guard let since = arrivedSinceCheck, let approvals = waitingReplay else { return }
        // Rule 3: while the release gate pauses the vault's work, the replay waits with its window open for the feed's full
        // read at the lift (``VaultManager/refreshListsQuietly(onAnswered:)``), and runs after it.
        if paused() {
            fullReadSinceCheck = false
            // The pause can last (an update required): an owed banner does not wait for it.
            onReplayBarrier(false)
            return
        }
        // A full read under way or failed since the one that set this (another refresh): the window and the approvals stay
        // for the next usable full read; with none under way, an owed banner no longer waits for it.
        guard load == .loaded else {
            fullReadSinceCheck = false
            if load != .loading { onReplayBarrier(false) }
            return
        }
        closeWindow()
        defer {
            // Sent again once the asks were posted or held, before the barrier comes down.
            onWaitingList(owedKeys(approvals, since: since))
            // Down after the asks were posted (each then waited for on its own), or at once with none to post.
            onReplayBarrier(false)
        }
        guard !gated() else { return }
        for item in WaitingAsks.of(byID.values, approvals: approvals, now: now()) where !since.contains(item.itemID) {
            guard let onWaitingAsk else { return assertionFailure("onWaitingAsk is not set") }
            // While the release is checked it waits with the arrivals (``FeedManager+Held``).
            if !FeedKinds.isHidden(item), !holdsArrival(item, replayed: true) {
                lastNotified[item.itemID] = item.seq
                onWaitingAsk(item)
            }
        }
    }

    /// The keys of [approvals] an owed in-app banner is judged by (IOS-PLAN 0.1.96 §4.12): every ask listed after the check,
    /// read status aside, but those that arrived live since it ([since]: their banner was decided then). One whose replay the
    /// release check holds stays, its banner waiting (``onHeldReplays``).
    private func owedKeys(_ approvals: [PendingApproval], since: Set<String>) -> [String] {
        let out = Set(since.compactMap { byID[$0] }.compactMap { FeedAsks.approvalKey($0.kind, ref: $0.ref) })
        return approvals.map(\.key).filter { !out.contains($0) }
    }

    /// The span of [item]'s batch of asks (VAULT-MESSAGING §10.4.1), by the asks' `received_at`: from its `at` to the `at` of
    /// the connection's next item of its kind (a deleted item ends a batch), open with none. Nil for a single ask, or when a
    /// time cannot be read: then its banner answers for its own ask only.
    public func batchSpan(of item: FeedItem) -> Range<Date>? {
        guard (item.count ?? 0) > 1, let from = Self.at(item) else { return nil }
        var end = Date.distantFuture
        for n in byID.values where n.kind == item.kind && n.connectionID == item.connectionID && n.itemID != item.itemID {
            guard let t = Self.at(n) else { return nil }
            if t > from { end = min(end, t) }
        }
        return from..<end
    }

    /// A read skipped held, due or paused. Paused by the release gate, a replay waiting for it waits for the lift, but an
    /// owed banner does not wait for it.
    func gatedRead() {
        if paused(), arrivedSinceCheck != nil { onReplayBarrier(false) }
    }
}
