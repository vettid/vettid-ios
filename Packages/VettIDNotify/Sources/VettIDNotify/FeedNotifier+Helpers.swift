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
}
