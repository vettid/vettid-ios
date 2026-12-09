import Foundation
import VettIDData

// A backoff's countdown (VAULT-MESSAGING §3.6.5): counted on the wait's deadline (``WaitDeadline``), one tick at a time.
extension OwnerCheckViewModel {
    /// Counts a backoff of [seconds] down; none once the vault locked (the lock text stands alone).
    func startBackoff(_ seconds: Int64) {
        guard seconds > 0, !state.locked else { return }
        ticker?.cancel()
        state.waitSeconds = seconds
        let tick = tick
        let waitNow = waitNow
        let deadline = WaitDeadline(seconds: seconds, now: waitNow())
        ticker = Task { @MainActor [weak self] in
            while (self?.state.waitSeconds ?? 0) > 0 {
                do {
                    try await tick()
                } catch {
                    return
                }
                guard let self else { return }
                state.waitSeconds = deadline.left(after: state.waitSeconds, now: waitNow())
            }
        }
    }
}
