extension BannerChoices {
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
