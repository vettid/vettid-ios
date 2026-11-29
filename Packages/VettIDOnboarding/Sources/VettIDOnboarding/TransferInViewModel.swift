import Foundation
import Observation
import VettIDData

/// The new phone's side of a direct transfer (VAULT-MESSAGING §6.7.1), as vettid-vault's `vaultctl pair`: scan the old
/// phone's QR (or paste its link), send the attested `hs.init`, show the SAS once the handshake checked out (or, without
/// the vault's `hs.resp` within 60 seconds, say that the code may have been used or this phone could not be verified, and
/// offer a new code, §6.7.1 step 2) and wait for the old phone's approval, which completes the transfer
/// (`device.paired{transfer: true}`), or its rejection (`device.pair.rejected`). Then the credential the vault kept is
/// fetched and confirmed. Mirrors vettid-android `TransferInViewModel`; the clock and the waits are injected (a virtual
/// clock in the tests).
@MainActor
@Observable
public final class TransferInViewModel: TransferInActions {
    /// The one deadline: 11 minutes after the `hs.init` was started (VAULT-MESSAGING §11.14.10 rule 5; owner decision,
    /// 2026-10-23): the vault's 10 minutes (§6.7, 0.10.4) plus about a minute of grace.
    static let window: TimeInterval = 660
    /// The vault's 10 minutes (VAULT-MESSAGING §11.14.10 rule 5): from the stored start on, no abandon and no new code.
    static let abandonWindow: TimeInterval = 600

    public private(set) var state = TransferInState()

    @ObservationIgnored private let move: any MoveRepository
    @ObservationIgnored private let vault: any VaultRepository
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void
    @ObservationIgnored private let work = Work()
    @ObservationIgnored private var waiter: Task<Void, Never>?
    @ObservationIgnored private var ticker: Task<Void, Never>?
    /// The take-up of a transfer not finished as the screen opens (``resume()``).
    @ObservationIgnored private var resumer: Task<Void, Never>?
    /// Follows the end of a transfer waited for in the background (``TransferEndNotice/transferEnd``), from after the start.
    @ObservationIgnored private var ends: Task<Void, Never>?
    @ObservationIgnored private var followsEnds = false
    /// Closes "Cancel the move?" for a different code at minute 10, when no abandon is offered any more.
    @ObservationIgnored private var pendingCloser: Task<Void, Never>?
    /// The step a different code waiting behind "Cancel the move?" came from (scan or paste), to start from there.
    @ObservationIgnored private var pendingFrom = TransferInStep.scan
    /// A read of the transfer for Cancel while connecting is under way.
    @ObservationIgnored private var cancelReading = false

    public init(
        move: any MoveRepository,
        vault: any VaultRepository,
        now: @escaping @Sendable () -> Date = { Date() },
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.move = move
        self.vault = vault
        self.now = now
        self.sleep = sleep
        resume()
        ends = follow(self, read: { $0.vault.transferEnd }, apply: { $0.backgroundEnded($1) })
        followsEnds = true
    }

    deinit {
        work.cancelAll()
        resumer?.cancel()
        ends?.cancel()
        pendingCloser?.cancel()
        waiter?.cancel()
        ticker?.cancel()
    }

    /// A transfer to this phone that is not finished (a restart, or the screen left): its code again, waiting, or the
    /// settlement's check, counted from its stored start; or "The move stopped on this phone" once. Only while the screen is
    /// still at its start: a scan begun meanwhile is the member's. A wait not taken up (the screen went, or the member left
    /// the start without a scan of their own running), and a take-up that failed, leave the transfer to the background's
    /// wait, started again if it is not running. A stop the screen cannot show stays the repository's notice
    /// (``TransferEndNotice/transferEnd``). Mirrors vettid-android `TransferInViewModel`'s `init`.
    private func resume() {
        resumer = Task { @MainActor [weak self, move, vault] in
            let found: TransferInWaiting?
            do {
                found = try await move.transferInWaiting()
            } catch {
                // The take-up failed: the background waits for the transfer again (nothing if it still does), unless the
                // member's own scan began meanwhile (its transfer is the screen's).
                if self?.waiter == nil { move.waitForTransferInBackground() }
                return
            }
            guard let found else { return }
            guard !Task.isCancelled, let vm = self, vm.state.step == .intro, vm.waiter == nil else {
                // Never while the member's own scan runs: its transfer is waited for by the screen.
                if case .waiting = found, self?.waiter == nil { move.waitForTransferInBackground() }
                return
            }
            switch found {
            case .stopped:
                vm.state.step = .stopped
                // Told here: not again on the welcome screen.
                vault.acknowledgeTransferEnd()
            case .waiting(let sas, let startedAt):
                vm.takeUp(sas: sas, startedAt: startedAt)
            }
        }
    }

    /// The waiting transfer's comparison code and countdown (from its stored start) on the screen, and the wait for its approval.
    private func takeUp(sas: String, startedAt: Date) {
        waiter?.cancel()
        waiter = Task { @MainActor [weak self, move, vault] in
            await Self.awaitApproval(Weak(self), move, vault, sas: sas, deadline: startedAt.addingTimeInterval(Self.window))
        }
    }

    /// (§11.14.10 rule 5) The background's wait for a transfer this screen did not take up ended without completing, while
    /// the screen is at its start: its end here, as the screen's own wait shows it (vettid-android's screen waits itself),
    /// and not again on the welcome screen. An end already noted when the screen opened is the welcome screen's.
    private func backgroundEnded(_ end: TransferEnd?) {
        guard followsEnds, let end, state.step == .intro, waiter == nil else { return }
        state.sas = nil
        state.step = switch end {
        case .timedOut: .timedOut
        case .declined: .rejected
        case .stopped: .stopped
        }
        vault.acknowledgeTransferEnd()
    }

    public func scan() {
        state.step = .scan
        state.inputProblem = nil
        state.error = nil
    }

    public func paste() {
        state.step = .paste
        state.inputProblem = nil
        state.error = nil
    }

    @discardableResult
    public func back() -> Bool {
        // (ANDROID-PLAN 0.1.141) The question is open, or the abandon is on its way: Back stays.
        if state.confirmCancel || state.abandoning { return true }
        switch state.step {
        case .scan, .paste:
            state.step = .intro
            state.inputProblem = nil
            return true
        case .compare where closesNow:
            // No abandon now (§11.14.10 rule 5): Back stays (the screen says the app can be left), as vettid-android does.
            return true
        case .connecting, .compare:
            cancel()
            return true
        default:
            return false
        }
    }

    public func scanned(_ text: String) {
        // A repeated camera frame while a code is checked, or while it waits behind "Cancel the move?".
        guard state.step == .scan, !state.busy, !state.confirmCancel else { return }
        start(text)
    }

    public func setInput(_ v: String) {
        state.input = v
        state.inputProblem = nil
    }

    public func submitInput() {
        guard !state.busy, !state.confirmCancel else { return }
        start(state.input)
    }

    /// Checks the code locally first: nothing is fetched for a code of another kind or an expired one.
    private func start(_ text: String) {
        // The open transfer's own code goes to the repository whatever its expiry (VAULT-MESSAGING 0.88.4 §11.14.10 rule 5):
        // it gives the move back. It expires 10 minutes after the old phone made it, before the transfer ends.
        let sameCode = move.isOpenTransferCode(text)
        let problem: FailureKind? = switch InviteLinks.parseTransfer(text, now: now()) {
        case .ok: nil
        case .expired: sameCode ? nil : .inviteExpired
        case .notATransfer, .invalid: .inviteInvalid
        }
        if let problem {
            state.inputProblem = problem
            return
        }
        // (ANDROID-PLAN 0.1.142) A different code while a transfer to this phone waits asks first; the open transfer's own
        // code goes to the repository, which gives the move back, as before.
        if !sameCode, move.transferStartedAt != nil {
            beginUnlessAnotherWaits(text)
            return
        }
        begin(text)
    }

    /// What reading the waiting transfer back gave: its answer (none included), or the failure of the read.
    private typealias WaitingRead = Result<TransferInWaiting?, any Error>

    private static func readWaiting(_ move: any MoveRepository) async -> WaitingRead {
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
    private func beginUnlessAnotherWaits(_ text: String) {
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
    private func askBeforeAnotherCode(_ text: String, startedAt: Date) {
        pendingFrom = state.step
        state.pendingCode = text
        state.confirmCancel = true
        state.error = nil
        closeQuestion(atMinuteTenOf: startedAt)
    }

    /// The open question closes by itself at minute 10 of the transfer started at [startedAt] (no abandon from then on): as
    /// Keep waiting, nothing dropped.
    private func closeQuestion(atMinuteTenOf startedAt: Date?) {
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
    private func endQuestion() {
        pendingCloser?.cancel()
        state.confirmCancel = false
        state.pendingCode = nil
    }

    private func begin(_ text: String) {
        let startedBefore = move.transferStartedAt
        let from = state.step
        state.step = .connecting
        state.busy = true
        state.inputProblem = nil
        state.error = nil
        state.sas = nil
        waiter?.cancel()
        // The task holds the model weakly and never across an await, so a dropped model can deinit (and cancel it); and
        // after every await it stops if it was cancelled: Swift cannot interrupt an await, and a repository that returns
        // normally after `cancel()` must not move the state.
        let scan = Scan(text: text, startedBefore: startedBefore)
        waiter = Task { @MainActor [weak self, move, vault, now, sleep] in
            let scanned = now()
            guard let sas = await Self.connect(Weak(self), move, sleep, scan, from: from) else { return }
            // Counted from the stored start of the `hs.init`, as the manager's deadline is (the scan's moment without it).
            let started = move.transferStartedAt ?? scanned
            await Self.awaitApproval(Weak(self), move, vault, sas: sas, deadline: started.addingTimeInterval(Self.window))
        }
    }

    /// What was scanned or pasted, and the open transfer's start before it: a scan the repository answered with the
    /// open transfer (its own code, VAULT-MESSAGING 0.88.4 §11.14.10 rule 5) did not start it, and never abandons it.
    private struct Scan: Sendable {
        let text: String
        /// The stored start of the open transfer when the scan began: a scan the repository handled as a new one writes
        /// a new start.
        let startedBefore: Date?

        /// The repository gave an open transfer back rather than start one: the stored start is the one before.
        func gaveTheMoveBack(now: Date?) -> Bool { startedBefore != nil && now == startedBefore }
    }

    /// The model, held weakly (a task's frame must not keep it alive across an await).
    private struct Weak {
        weak var model: TransferInViewModel?
        init(_ model: TransferInViewModel?) { self.model = model }
    }

    /// The SAS, or nil when the step ended (a failure, no `hs.resp` within 60 s, or cancelled; the state says which).
    private static func connect(
        _ w: Weak, _ move: any MoveRepository, _ sleep: @escaping @Sendable (Duration) async throws -> Void, _ scan: Scan,
        from: TransferInStep
    ) async -> String? {
        let sas: String?
        do {
            sas = try await sasWithin(move, sleep, scan.text)
        } catch {
            if !Task.isCancelled { w.model?.connectFailed(from, failure(of: error)) }
            return nil
        }
        guard !Task.isCancelled else { return nil }
        guard let sas else {
            // §6.7.1 step 2: stop waiting for hs.resp after 60 s; the handshake state is dropped.
            w.model?.state.step = .notAnswered
            w.model?.state.busy = false
            // Nothing to drop when it fails; nothing of this scan's own when the repository gave the open transfer back
            // (0.88.4): decided by what it did (the stored start unchanged), not by what the screen thought before.
            if !scan.gaveTheMoveBack(now: move.transferStartedAt) { try? await move.abandonTransferIn() }
            return nil
        }
        return sas
    }

    /// Shows the SAS, then waits for the old phone's approval and takes the credential over.
    private static func awaitApproval(
        _ w: Weak, _ move: any MoveRepository, _ vault: any VaultRepository, sas: String, deadline: Date
    ) async {
        do {
            // Held only here, never across the await below.
            guard let vm = w.model else { return }
            vm.state.step = .compare
            vm.state.busy = false
            vm.state.sas = sas
            vm.state.deadline = deadline
            vm.startTicker(deadline)
        }
        // The pairing message's hold by a relay quota, while the approval is awaited; holds the model weakly.
        let busy = Task { @MainActor [move] in
            for await held in move.transferInRelayBusyUpdates() {
                if Task.isCancelled { return }
                w.model?.setRelayBusy(held)
            }
        }
        defer { busy.cancel() }
        do {
            // (§6.7.1) Always true once completed: a transfer without a valid `user_guid` fails instead.
            _ = try await move.awaitTransferIn()
        } catch {
            if !Task.isCancelled { w.model?.approvalFailed(failure(of: error)) }
            return
        }
        guard !Task.isCancelled, let vm = w.model else { return }
        vm.ticker?.cancel()
        vm.endQuestion()
        vm.state.relayBusy = false
        vm.state.step = .done
        vm.state.sas = nil
        vm.state.phoneSecret = vault.usesPhoneSecret
    }

    /// A failure as a ``VaultFailure``: any other error is ``FailureKind/other``, so the screen never freezes in a step.
    private static func failure(of error: any Error) -> VaultFailure {
        (error as? VaultFailure) ?? VaultFailure(.other)
    }

    /// The relay's hold of the pairing message, shown only in the comparison step and before the deadline's check.
    private func setRelayBusy(_ held: Bool) {
        state.relayBusy = held && state.step == .compare && !state.checking
    }

    private func approvalFailed(_ e: VaultFailure) {
        ticker?.cancel()
        endQuestion()
        state.relayBusy = false
        state.sas = nil
        // (§6.7.1, decision of 2026-11-18) A transfer that cannot complete for want of a `user_guid` stopped on this phone.
        if e.code == VaultManager.codeTransferSessionEnded || UnlockAttempt.isNoUserGuid(e.kind, e.code) {
            state.step = .stopped
            return
        }
        switch e.kind {
        case .rejected: state.step = .rejected
        case .noResponse: state.step = .timedOut
        default:
            state.step = .intro
            state.error = e.kind
            state.errorCode = e.code
        }
    }

    /// The SAS the vault's `hs.resp` gave, or nil when none came within ``MoveCodes/hsRespWait`` (the late answer, if any,
    /// is cancelled and changes nothing). Relies on ``MoveRepository/transferIn(code:)`` honouring cancellation.
    private static func sasWithin(
        _ move: any MoveRepository, _ sleep: @escaping @Sendable (Duration) async throws -> Void, _ code: String
    ) async throws -> String? {
        try await withThrowingTaskGroup(of: String?.self) { group in
            group.addTask { () async throws -> String? in try await move.transferIn(code: code) }
            group.addTask { try await sleep(MoveCodes.hsRespWait); return nil }
            defer { group.cancelAll() }
            return try await group.next() ?? nil
        }
    }

    /// The transfer could not start: a bad code, no `hs.resp` within 60 s (§6.7.1 step 2), or another failure.
    private func connectFailed(_ from: TransferInStep, _ e: VaultFailure) {
        endQuestion()
        state.busy = false
        if e.kind == .inviteInvalid || e.kind == .inviteExpired {
            state.step = from
            state.inputProblem = e.kind
        } else if e.code == MoveCodes.hsUnanswered {
            state.step = .notAnswered
        } else {
            state.step = from
            state.error = e.kind
            state.errorCode = e.code
        }
    }

    private func startTicker(_ deadline: Date) {
        ticker?.cancel()
        ticker = Task { @MainActor [weak self, sleep] in
            // The model is held only inside `tickOnce`, never across the sleep.
            while !Task.isCancelled, self?.tickOnce(deadline) == true {
                do {
                    try await sleep(.seconds(1))
                } catch {
                    return
                }
            }
        }
    }

    /// Shows the seconds left; false when the window is over.
    private func tickOnce(_ deadline: Date) -> Bool {
        let left = max(Int64(deadline.timeIntervalSince(now()).rounded(.down)), 0)
        state.secondsLeft = left
        // From the end of the vault's 10 minutes the old phone can no longer approve: the code goes, and the screen checks
        // (as vettid-android does). The repository decides both moments, as for Back (``closesNow``): both agree to the
        // second. A start adopted with its real start unknown closes the abandon at once, yet its code is still compared
        // until the old phone can no longer approve (§11.14.10 rule 5).
        state.closing = move.abandonClosed
        state.checking = move.transferChecking
        // A confirmation of the comparison's Cancel still open at minute 10 closes, nothing dropped.
        if state.closing, state.pendingCode == nil { state.confirmCancel = false }
        return left > 0
    }

    /// Leaves a transfer in progress: nothing was approved, so nothing changes; the handshake state is dropped.
    /// No abandon now (§11.14.10 rule 5), as the repository decides it (``TransferInBackground/abandonClosed``): the
    /// ticker's ``TransferInState/closing`` only hides the button.
    public var closesNow: Bool { state.step == .compare && move.abandonClosed }

    /// The screen hands its wait to the background (``TransferInScreen/leave``): its own wait stops first, so that the two
    /// never wait at once; nothing is abandoned.
    public func handOver() {
        pendingCloser?.cancel()
        state.confirmCancel = false
        state.pendingCode = nil
        resumer?.cancel()
        waiter?.cancel()
        waiter = nil
        ticker?.cancel()
    }

    /// Cancel on the comparison, or Back there: before minute 10 it asks "Cancel the move?" first (ANDROID-PLAN 0.1.141); the
    /// abandon is ``confirmCancel()``'s. While a code is connecting, nothing was shown or approved yet: it is dropped.
    public func cancel() {
        // No abandon from the end of the vault's 10 minutes (§11.14.10 rule 5): the button is gone then.
        guard !closesNow, !state.abandoning, !state.confirmCancel else { return }
        switch state.step {
        case .compare: state.confirmCancel = true
        case .connecting: cancelConnecting()
        default: drop()
        }
    }

    /// (The Android `cancelConnecting`) Cancel or Back while a code connects: a transfer that already waits, or that cannot be
    /// read back, is never dropped unasked. It is read first: one waiting shows its code and asks (before minute 10), one that
    /// cannot be read asks, and only when none waits is the connection dropped.
    private func cancelConnecting() {
        guard !cancelReading else { return }
        cancelReading = true
        work.launch { [weak self, move] in
            let read = await Self.readWaiting(move)
            guard let self else { return }
            cancelReading = false
            switch state.step {
            case .compare: // reached its comparison meanwhile
                if !closesNow { state.confirmCancel = true }
            case .connecting:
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
            default: break
            }
        }
    }

    private func drop() {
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
            // Minute 10 passed as the button was pressed: nothing is dropped, and the waiting or checking screen stays.
            if next != nil { work.launch { [weak self] in await self?.backToWaiting() } }
            return
        }
        if next == nil, step == .connecting { return drop() }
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
    private func abandonThen(_ next: String?) {
        waiter?.cancel()
        ticker?.cancel()
        state.busy = true
        state.abandoning = true
        // Not the model's own work: the abandon is not cut short when the screen goes meanwhile (``TransferInRoute/leave``).
        Task { @MainActor [weak self, move, vault] in
            do {
                try await move.abandonTransferIn()
            } catch {
                // Refused (minute 10) or failed: the read below says what is left.
            }
            // Returning normally does not say it is gone (no session, or its drop could not be saved): the transfer is read
            // back, and one that cannot be read is not known to be gone.
            let read = await Self.readWaiting(move)
            guard let self else {
                // The screen went meanwhile: whatever is not known to be gone is waited for in the background.
                if case .success(nil) = read {} else { move.waitForTransferInBackground() }
                return
            }
            if case .success(nil) = read {
                if vault.movedIn {
                    // Approved while the abandon ran: the repository kept the paired transfer; the move goes on to its end.
                    state.abandoning = false
                    state.step = .done
                    state.busy = false
                    state.sas = nil
                    state.phoneSecret = vault.usesPhoneSecret
                } else {
                    state.abandoning = false
                    afterAbandon(next)
                }
            } else {
                apply(read)
            }
        }
    }

    /// The abandon is done: the first step, or the different code that waited, from the step it came from.
    private func afterAbandon(_ next: String?) {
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
    private func backToWaiting() async {
        let read = await Self.readWaiting(move)
        guard !Task.isCancelled else { return }
        apply(read)
    }

    /// The screen for what reading the waiting transfer gave, once its question or abandon is over. One that cannot be read is
    /// not known to be gone: the background waits for it, and the screen keeps the code it showed (or says so), never the
    /// first step.
    private func apply(_ read: WaitingRead) {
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
                state.error = .network
            }
        }
    }

    private func abandon() async {
        // Nothing to drop when it fails.
        try? await move.abandonTransferIn()
    }

    public func again() {
        state = TransferInState(step: .scan)
    }

    public func finish() {
        work.launch { [vault] in try? await vault.finishSetup() }
    }

    /// TEST ONLY: returns once what the model started has run as far as it can without a wait of the repository's or the
    /// clock's.
    func settle() async {
        for _ in 0..<100 { await Task.yield() }
    }
}
