import Foundation
import VettIDData

/// Judging the owner check's times again as time passes (vettid-android #460).
extension UnlockViewModel {
    /// The longest wait before the owner check's times are judged again while the screen is shown: the judgment compares
    /// the wall clock with the times, so a deadline that passed while the phone slept is seen within a step; the step only
    /// bounds the delay. (chosen; not in the spec: Android's step is 30 s, the iPhone's earlier 15 s is kept)
    public nonisolated static let judgeStepSeconds: Double = 15

    /// The screen is shown (on screen and the app active) or not. While it is not, nothing is judged again by the clock;
    /// each time it is shown again the times are judged at once.
    public func setVisible(_ shown: Bool) {
        guard shown != visible else { return }
        visible = shown
        // Judged before the next frame is drawn, so a screen shown again never shows the PIN alone for a check now due.
        if shown, let repo = ownerRepo { _ = judgeNow(repo) }
        startJudging()
    }

    /// At an unlock tap ([kind]), with the screen's last judgment [s]: the judgment now when the check came due since
    /// (the password first, nothing sent); nil otherwise. The earlier keys' send carries the PIN alone either way, so its tap
    /// asks for nothing more.
    func dueAtTap(_ kind: Kind, _ s: UnlockState) -> OwnerCheckFlags? {
        guard case .unlock = kind, !s.checkDue, let repo = ownerRepo else { return nil }
        let j = Self.judged(repo, at: now())
        return j.due || j.locked || j.idle != nil ? j : nil
    }

    /// (Re)starts the loop that judges again as time passes; ends it when the screen is not shown.
    func startJudging() {
        judging?.cancel()
        judging = nil
        guard visible, let repo = ownerRepo else { return }
        judging = Task { @MainActor [weak self, weak repo, recheck] in
            while !Task.isCancelled {
                guard let repo, let wait = self?.judgeNow(repo) else { return }
                do {
                    try await recheck(.seconds(wait))
                } catch {
                    return
                }
            }
        }
    }

    /// Judges now; the wait until the next judgment (nil: no time is ahead, nothing more changes with time).
    private func judgeNow(_ repo: any OwnerCheckRepository) -> Double? {
        let t = now()
        let j = Self.judged(repo, at: t)
        ownerCheck(due: j.due, lockedByChecks: j.locked, idleLocked: j.idle)
        guard let next = Self.nextJudgement(repo.ownerCheck, after: t) else { return nil }
        // Only bounds the delay: the judgment itself compares the wall clock.
        return min(max(next.timeIntervalSince(t), 0.001), Self.judgeStepSeconds)
    }

    /// The owner check's state at [now]: the deadline passed, the vault locked by the checks, or the idle lock's time passed.
    static func judged(_ repo: any OwnerCheckRepository, at now: Date) -> OwnerCheckFlags {
        OwnerCheckFlags(
            due: repo.ownerCheck?.gated(now) == true, locked: repo.lockedByChecks, idle: repo.idleLockedNow(now),
            deadline: repo.ownerCheck?.deadline, idleLockAt: repo.ownerCheck?.idleLockAt
        )
    }

    /// The earlier of the deadline and the idle lock's time still ahead of [now]; nil when neither is.
    static func nextJudgement(_ v: OwnerCheckView?, after now: Date) -> Date? {
        [v?.deadline, v?.idleLockAt].compactMap { $0 }.filter { $0 > now }.min()
    }
}

/// What the unlock screen follows of the owner check.
struct OwnerCheckFlags: Equatable, Sendable {
    let due: Bool
    let locked: Bool
    let idle: IdleLocked?
    /// The times the loop waits for; a change of either starts it again.
    let deadline: Date?
    let idleLockAt: Date?
}
