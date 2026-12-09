extension BannerChoices {
    /// Time-critical from arrival by its key (ANDROID-PLAN §4 "The approvals indicator" 5 (a)): a challenge, a session request
    /// or an `approval.pending` request. An entry of these that is not (``ApprovalArrivals/kind(of:)``) is chosen
    /// ``Choice/system`` when it is kept.
    static func critical(_ key: String) -> Bool { key.hasPrefix("auth:") || key.hasPrefix("device:") }

    /// The key of a batch change's count: its item and the count.
    static func laterID(_ itemID: String, _ count: Int) -> String { "\(itemID)#\(count)" }

    /// The key under which a later ask's choice is kept while its change is not taken: never an approval key.
    static func claimKey(_ laterID: String) -> String { "later:\(laterID)" }

    /// Whether [key] is the claim of a count within [change].
    static func claim(_ key: String, in change: LaterChange) -> Bool {
        let prefix = "later:\(change.itemID)#"
        guard key.hasPrefix(prefix), let n = Int(key.dropFirst(prefix.count)) else { return false }
        return change.counts.contains(n)
    }

    /// How a wait ended: by the choice, by its deadline, or by the cancellation of the call waiting.
    enum WaitEnd: Equatable {
        case chosen
        case timedOut
        case cancelled
    }

    /// A wait, ended once: by the choice, by the time, or by a cancellation. Its answer is decided as it ends, after it left
    /// its key's waiters.
    @MainActor
    final class Waiter {
        /// The key it waits for (it may move to the key of the ask whose banner answers for a batch change, ``laterTaken(_:banner:)``).
        var key: String
        let deadline: ContinuousClock.Instant
        var decide: ((WaitEnd) -> Answer)?
        var continuation: CheckedContinuation<Answer, Never>?
        var timer: Task<Void, Never>?
        var onEnd: ((Waiter) -> Void)?

        init(key: String, deadline: ContinuousClock.Instant, decide: @escaping (WaitEnd) -> Answer) {
            self.key = key
            self.deadline = deadline
            self.decide = decide
        }

        func end(_ how: WaitEnd) {
            guard let continuation else { return }
            self.continuation = nil
            timer?.cancel()
            timer = nil
            onEnd?(self)
            onEnd = nil
            let answer = decide?(how) ?? .usual
            decide = nil
            continuation.resume(returning: answer)
        }
    }
}
