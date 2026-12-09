import Foundation
import VettIDData

// A backoff's countdown (VAULT-MESSAGING §3.6.5): counted to the wait's deadline (``WaitDeadline``), one tick at a time.
extension OwnerCheckViewModel {
    /// Counts a backoff of [seconds] from now down.
    func startBackoff(_ seconds: Int64) {
        guard seconds > 0 else { return }
        startBackoff(until: WaitDeadline(seconds: seconds, now: waitNow()))
    }

    /// Counts down to [deadline], at most ``VaultFailures/maxRetryAfterSeconds`` from now (a wait that long is not the
    /// vault's: defense in depth, chosen; not in the spec). None once the vault locked: the lock text stands alone.
    func startBackoff(until deadline: WaitDeadline) {
        let waitNow = waitNow
        let now = waitNow()
        let wait = deadline.remaining(now: now) > VaultFailures.maxRetryAfterSeconds
            ? WaitDeadline(seconds: VaultFailures.maxRetryAfterSeconds, now: now) : deadline
        let seconds = wait.remaining(now: now)
        guard seconds > 0, !state.locked else { return }
        ticker?.cancel()
        state.waitSeconds = seconds
        let tick = tick
        ticker = Task { @MainActor [weak self] in
            while (self?.state.waitSeconds ?? 0) > 0 {
                do {
                    try await tick()
                } catch {
                    return
                }
                // Replaced or ended while this tick was returning: a newer countdown's seconds are not this deadline's.
                guard let self, !Task.isCancelled else { return }
                state.waitSeconds = wait.left(after: state.waitSeconds, now: waitNow())
            }
        }
    }
}
