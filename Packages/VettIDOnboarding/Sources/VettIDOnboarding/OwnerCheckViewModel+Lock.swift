import Foundation
import VettIDData

// The member's Lock vault on the owner check (ANDROID-PLAN 0.1.124): a check out is dropped, a failure is never silent.
extension OwnerCheckViewModel {
    public func lockVault() {
        guard !state.locking, !state.passedTick else { return }
        // (ANDROID-PLAN 0.1.124) Lock vault stays enabled while a gated check is with the vault: that check's answer, when it
        // comes, is dropped (the member chose to lock).
        checkSeq += 1
        // The check no longer counts as with the vault: the lock is what the screen waits for now (as vettid-android).
        state.busy = false
        state.locking = true
        lockSeq += 1
        let lock = lockSeq
        droppingLock = lock
        // The kept PIN goes with the lock; a lock that fails leaves the screen asking for both again.
        dropKeptPin()
        // The member's lock ends the reads: a result that came after it must not say the vault locked for another reason.
        stopReads()
        let watching = state.watch != .none
        launch { [self] in
            do {
                try await vault.lock()
            } catch {
                // A lock from before a new start or a cancel: the screen it was pressed on is gone.
                guard lock == lockSeq else { return }
                // One change of the state (the shell is told once).
                var s = state
                // The lines that went with the kept PIN go too: the screen asks for both, with "Check" on once they are typed.
                s.locking = false
                s.unlockedWrong = nil
                // (ANDROID-PLAN 0.1.124: "A vault.lock that fails shows today's notice and retry") Never silent: the failure's
                // notice, with Lock vault offered again.
                let f = error as? VaultFailure
                s.message = .failed(f?.kind ?? .other, code: f?.code)
                // A check still out (its answer dropped) holds back a second one until it returns.
                s.awaitingDropped = checksOut > 0
                state = s
                failedLock = lock
                holdAfterDroppedPass()
                // Still probably locked: the reads go on.
                if watching, !state.locked, !state.passedLockFailed { runReads() }
            }
        }
    }

    /// A check that passed had its answer dropped for the member's Lock vault, and that same lock failed (in either order):
    /// the vault recorded the pass and is open. The screen no longer asks for the PIN and the password the vault does not
    /// need, and keeps the lock's failure in view, with Lock vault again and Continue to go on; never closed by itself, so
    /// the failure is never silent. No tick: the member asked to lock, not to be told the check passed. (chosen; not in the
    /// spec)
    func holdAfterDroppedPass() {
        guard let lock = passDroppedBy, lock == failedLock, !state.locking, !state.locked else { return }
        passDroppedBy = nil
        stopReads()
        var s = state
        s.awaitingDropped = false
        s.watch = .none
        s.passedLockFailed = true
        state = s
    }
}
