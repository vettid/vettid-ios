import Foundation
import VettIDData

extension FeedNotifier {
    /// [work]'s answer, or false when it takes longer than [wait]. The first of the two wins and the caller does not wait
    /// for the other: a read queued behind earlier reads (or one that ignores cancellation) cannot hold the cap past [wait].
    static func within(_ wait: Duration, _ work: @escaping @MainActor () async -> Bool) async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let race = Race(continuation)
            Task { @MainActor in race.finish(await work()) }
            Task { @MainActor in
                try? await Task.sleep(for: wait)
                race.finish(false)
            }
        }
    }

    /// A continuation resumed once, by whichever answer comes first.
    @MainActor
    private final class Race {
        private var continuation: CheckedContinuation<Bool, Never>?

        init(_ continuation: CheckedContinuation<Bool, Never>) { self.continuation = continuation }

        func finish(_ answer: Bool) {
            continuation?.resume(returning: answer)
            continuation = nil
        }
    }

    /// How much a choice lets a notification show: a narrower choice ranks lower.
    static func rank(_ p: NotificationPreviews) -> Int {
        switch p {
        case .nothing: 0
        case .names: 1
        case .namesAndText: 2
        }
    }

    /// Whether this process's notification [id] may still show: posted, and not removed since (its item read, archived or
    /// deleted, the feed cleared, or the app answered it with no presentation). Read when a request's notification ends its
    /// wait (IOS-PLAN 0.1.95 §4.12).
    public func isPosted(_ id: String) -> Bool { posted.contains(id) }

    /// Removes the notification [id] only while it is still [posting]: an answer for a notification replaced in place since
    /// leaves the new one.
    public func remove(_ id: String, posting: Int) {
        guard self.posting(id) == posting else { return }
        remove(id)
    }

    /// Whether the feed lists [id] as read, archived or (lately) deleted: an extension notification of it no longer stands.
    public func leftUnread(_ id: String) -> Bool { lastInactive.contains(id) || deleted.contains(id) }
}
