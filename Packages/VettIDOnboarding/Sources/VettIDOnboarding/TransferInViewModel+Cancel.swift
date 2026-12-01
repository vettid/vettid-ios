import Foundation
import VettIDData

/// (ANDROID-PLAN 0.1.141, 0.1.142) "Cancel the move?": Back, Cancel and a different code while a transfer to this phone waits,
/// and the abandon behind a confirmed answer. A transfer that cannot be read back is never taken for one that is gone.
extension TransferInViewModel {
    /// What reading the waiting transfer back gave: its answer (none included), or the failure of the read.
    typealias WaitingRead = Result<TransferInWaiting?, any Error>

    static func readWaiting(_ move: any MoveRepository) async -> WaitingRead {
        do {
            return .success(try await move.transferInWaiting())
        } catch {
            return .failure(error)
        }
    }

    /// A different valid code with a transfer stored: if one waits (its code shown) before minute 10, "Cancel the move?" opens
    /// first and the code starts only once the transfer is abandoned. From minute 10 the repository refuses it (busy text),
    /// nothing dropped. A transfer that cannot be read back is not known to be gone: it asks first as well (its start is
    /// stored), and a code never starts unasked, since a new code drops a stored, unpaired transfer (``VaultManager``'s
    /// `startTransferIn`).
    func beginUnlessAnotherWaits(_ text: String) {
        state.busy = true
        work.launch { [weak self, move] in
            let read = await Self.readWaiting(move)
            guard let self else { return }
            state.busy = false
            guard state.step == .scan || state.step == .paste else { return } // left meanwhile
            if move.abandonClosed {
                begin(text) // refused by the repository with the busy text; nothing is dropped
                return
            }
            switch read {
            case .success(.waiting(_, let startedAt)?):
                askBeforeAnotherCode(text, startedAt: startedAt)
            case .success:
                begin(text) // none waits
            case .failure:
                if let startedAt = move.transferStartedAt {
                    askBeforeAnotherCode(text, startedAt: startedAt)
                } else {
                    state.error = .network // not known to be gone, and no start to count from: the code is left unused
                }
            }
        }
    }

    /// "Cancel the move?" for [text], closed by itself at minute 10 (no abandon from then on).
    func askBeforeAnotherCode(_ text: String, startedAt: Date) {
        pendingFrom = state.step
        state.pendingCode = text
        state.confirmCancel = true
        state.error = nil
        closeQuestion(atMinuteTenOf: startedAt)
    }

    /// The open question closes by itself at minute 10 of the transfer started at [startedAt] (no abandon from then on): as
    /// Keep waiting, nothing dropped.
    func closeQuestion(atMinuteTenOf startedAt: Date?) {
        pendingCloser?.cancel()
        guard let startedAt else { return }
        let delay = startedAt.addingTimeInterval(Self.abandonWindow).timeIntervalSince(now())
        pendingCloser = Task { @MainActor [weak self, sleep] in
            do {
                try await sleep(.seconds(max(delay, 0)))
            } catch {
                return
            }
            self?.dismissCancel()
        }
    }

    /// The question is over (an ending, an answer, or minute 10): closed, with a different code held behind it forgotten.
    func endQuestion() {
        pendingCloser?.cancel()
        state.confirmCancel = false
        state.pendingCode = nil
    }

    /// Cancel on the comparison, or Back there: before minute 10 it asks "Cancel the move?" first (ANDROID-PLAN 0.1.141); the
    /// abandon is ``confirmCancel()``'s. While a code is connecting, nothing was shown or approved yet: it is dropped.
    public func cancel() {
        // No abandon from the end of the vault's 10 minutes (§11.14.10 rule 5): the button is gone then.
        guard !closesNow, !state.abandoning, !state.confirmCancel else { return }
        switch state.step {
        case .compare: state.confirmCancel = true
        case .connecting: cancelConnecting()
        default: break
        }
    }

    /// (The Android `cancelConnecting`) Cancel or Back while a code connects: a transfer that already waits, or that cannot be
    /// read back, is never dropped unasked. It is read first: one waiting shows its code and asks (before minute 10), one that
    /// cannot be read asks, and only when none waits is the connection dropped.
    func cancelConnecting() {
        guard !cancelReading else { return }
        cancelReading = true
        work.launch { [weak self, move] in
            let read = await Self.readWaiting(move)
            guard let self else { return }
            cancelReading = false
            // A confirmed cancel is on its way: its abandon owns the screen, and no question reopens over it.
            guard !state.abandoning else { return }
            switch state.step {
            case .compare: // reached its comparison meanwhile
                if !closesNow { state.confirmCancel = true }
            case .connecting: answerCancelConnecting(read)
            default: break
            }
        }
    }

    private func answerCancelConnecting(_ read: WaitingRead) {
        switch read {
        case .success(.waiting(let sas, let startedAt)?):
            state.step = .compare
            state.sas = sas
            state.deadline = startedAt.addingTimeInterval(Self.window)
            takeUp(sas: sas, startedAt: startedAt)
            if !move.abandonClosed {
                state.confirmCancel = true
                closeQuestion(atMinuteTenOf: startedAt)
            }
        case .success:
            drop()
        case .failure:
            guard !move.abandonClosed else { return }
            state.confirmCancel = true
            closeQuestion(atMinuteTenOf: move.transferStartedAt)
        }
    }

    func drop() {
        waiter?.cancel()
        ticker?.cancel()
        state.step = .intro
        state.busy = false
        state.checking = false
        state.closing = false
        state.sas = nil
        state.deadline = nil
        work.launch { [weak self] in await self?.abandon() }
    }

    /// The app leaves the foreground (IOS-PLAN §6.3): the typed code is forgotten, and "Cancel the move?" closes as Keep waiting
    /// (the different code held behind it is forgotten too).
    public func forgetCode() {
        setInput("")
        dismissCancel()
    }

    public func confirmCancel() {
        guard state.confirmCancel, !state.abandoning else { return }
        let next = state.pendingCode
        let step = state.step
        endQuestion()
        // An ending (or a move to another step) since the question was asked leaves nothing to cancel.
        guard step == .compare || step == .connecting || (next != nil && step == pendingFrom) else { return }
        guard !move.abandonClosed else {
            // Minute 10 passed as the button was pressed: nothing is dropped, and the waiting or checking screen stays. Said
            // on the comparison only: a code still connecting has no screen for a notice, and it ends in its own step
            // (chosen; not in the spec).
            work.launch { [weak self] in
                if next != nil { await self?.backToWaiting() }
                if self?.state.step == .compare { self?.state.cancelNotice = .refused }
            }
            return
        }
        // Also a connecting code's (its transfer not known to be gone): through the same abandon, never a drop that ignores its result.
        abandonThen(next)
    }

    public func dismissCancel() {
        guard state.confirmCancel else { return }
        let waited = state.pendingCode != nil
        endQuestion()
        if waited {
            state.input = ""
            work.launch { [weak self] in await self?.backToWaiting() }
        }
    }

    /// (ANDROID-PLAN 0.1.141, 0.1.142) The confirmed cancel: the screen leaves the transfer only once its abandon is done.
    /// One refused (minute 10 reached meanwhile) or that failed starts nothing and drops nothing: back to the waiting or
    /// checking screen. An approval that landed meanwhile goes on to its end. [next] is the different code that waited: it
    /// starts only after the abandon is done.
    func abandonThen(_ next: String?) {
        waiter?.cancel()
        ticker?.cancel()
        state.busy = true
        state.abandoning = true
        state.cancelNotice = nil
        // Not the model's own work: the abandon is not cut short when the screen goes meanwhile (``TransferInRoute/leave``).
        Task { @MainActor [weak self, move, vault] in
            // A refused abandon (minute 10 reached meanwhile) or one that failed (no session, or its drop could not be saved)
            // is not done: the transfer is read back below, and what is left is shown.
            let done: Bool
            var refused = false
            do {
                try await move.abandonTransferIn()
                done = true
            } catch {
                done = false
                // Told apart by the repository's refusal code (minute 10 or later); any other failure did not reach the vault.
                // A lock during the abandon can remap the `transfer_waiting` code: that refusal then reads as not reached.
                refused = (error as? VaultFailure)?.code == VaultManager.codeTransferWaiting
            }
            let read = await Self.readWaiting(move)
            // Nothing left to read, done or not: an approval that landed meanwhile may already have paired the transfer (a
            // refresh settles a paired device), and the move then goes on to its end. Read before the model is held again, so
            // that a screen that went meanwhile starts nothing.
            var paired = false
            if case .success(nil) = read {
                paired = await move.transferPairedMeanwhile() || vault.movedIn
            }
            guard let self else {
                // The screen went meanwhile: whatever is not known to be gone is waited for in the background.
                if case .success(nil) = read, done || paired {} else { move.waitForTransferInBackground() }
                return
            }
            guard case .success(nil) = read else {
                apply(read)
                noteUnfinishedCancel(refused: refused)
                return
            }
            if paired {
                // The repository kept the paired transfer.
                state.abandoning = false
                endQuestion()
                state.step = .done
                state.busy = false
                state.sas = nil
                state.phoneSecret = vault.usesPhoneSecret
            } else if done {
                state.abandoning = false
                endQuestion()
                afterAbandon(next)
            } else {
                // Not done and nothing to read back (its drop could not be saved, or the device was cleared in memory): not known
                // to be gone, so the background waits and the first step says so; the different code is not started.
                move.waitForTransferInBackground()
                apply(read)
                state.error = .network
            }
        }
    }

    /// Still on the comparison after a confirmed cancel: it did not take effect, and the member is told why. A refusal, or
    /// minute 10 reached meanwhile (no Cancel is left), says it cannot be stopped; anything else (a failed abandon, a failed
    /// read-back, or a clean abandon whose transfer still reads as waiting) says it was not reached.
    private func noteUnfinishedCancel(refused: Bool) {
        guard state.step == .compare else { return }
        state.cancelNotice = refused || move.abandonClosed ? .refused : .notReached
    }

    /// The abandon is done: the first step, or the different code that waited, from the step it came from.
    func afterAbandon(_ next: String?) {
        state.busy = false
        state.checking = false
        state.closing = false
        state.sas = nil
        state.deadline = nil
        guard let next else {
            state.step = .intro
            return
        }
        state.step = pendingFrom
        begin(next)
    }

    /// The waiting transfer again (its code and countdown, or the checking screen from minute 10); the first step if none.
    func backToWaiting() async {
        let read = await Self.readWaiting(move)
        guard !Task.isCancelled else { return }
        apply(read)
    }

    /// The screen for what reading the waiting transfer gave, once its question or abandon is over. One that cannot be read is
    /// not known to be gone: the background waits for it, and the screen keeps the code it showed (or says so), never the
    /// first step.
    func apply(_ read: WaitingRead) {
        state.busy = false
        state.abandoning = false
        endQuestion()
        switch read {
        case .success(.waiting(let sas, let startedAt)?):
            state.step = .compare
            state.sas = sas
            state.deadline = startedAt.addingTimeInterval(Self.window)
            takeUp(sas: sas, startedAt: startedAt)
        case .success(.stopped?):
            state.step = .stopped
            state.sas = nil
            vault.acknowledgeTransferEnd()
        case .success:
            state.step = .intro
            state.sas = nil
            state.deadline = nil
        case .failure:
            move.waitForTransferInBackground()
            if let sas = state.sas, let deadline = state.deadline {
                state.step = .compare
                takeUp(sas: sas, startedAt: deadline.addingTimeInterval(-Self.window))
            } else {
                if state.step == .connecting { state.step = .intro } // not known to be gone: the first step says so
                state.error = .network
            }
        }
    }

    func abandon() async {
        // A drop that fails leaves a stored start that nothing waits for: the background does.
        do { try await move.abandonTransferIn() } catch { move.waitForTransferInBackground() }
    }
}
