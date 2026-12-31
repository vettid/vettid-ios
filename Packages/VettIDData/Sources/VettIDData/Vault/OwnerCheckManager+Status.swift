import Foundation
import VettIDVault

/// What the manager knew when a `vault.status` read was sent, or when the newest one applied was: the checks passed, the
/// times the vault said it is held or due, and the changes to the tries.
struct StatusKnown: Equatable {
    var passes = 0
    var gates = 0
    var spends = 0
}

// Which `vault.status` answer the view takes (VAULT-MESSAGING §3.6.3, §3.6.5), when answers cross with passed checks,
// `vault.held`, spent tries and each other. As vettid-android `StatusOrder`; the iPhone re-reads once, after the event that
// made an answer stale, and never in a loop.
extension OwnerCheckManager {
    enum StatusVerdict {
        /// Show it.
        case take
        /// Show its state, and leave its count: it answers a gated vault, and only a try spent since may not be in its count.
        case takeState
        /// Drop it: a read sent later is shown already and knew every pass, gate and spent try.
        case superseded
        /// Drop it, and read again: nothing says the state since.
        case again
    }

    /// A check passed on another device at [ts]. One from before the newest `vault.held` or refusal (messages come in no order)
    /// ended an earlier hold: the pass is known, and what is shown stays until the status is read. One at the same time ends it.
    /// The event may be older than a try spent here since: it gives none back, in the estimate or on screen (the failures stay),
    /// until the status, read after it, says the count.
    func passedElsewhere(at ts: Date, deadline: Date?) {
        notePass(at: ts)
        if ownerCheck != nil, ![heldTs, refusedAt].contains(where: { $0.map { $0 > ts } == true }) {
            update(pass: .elsewhere) { v in
                v.state = .ok
                v.deadline = deadline
                v.waiting = nil
                v.idleLockAt = nil
            }
        }
    }

    /// Whether the newest read applied whole knew every pass, gate and spent try there is.
    var appliedIsCurrent: Bool { appliedKnew == StatusKnown(passes: checkPasses, gates: gates, spends: spends) }

    /// An answer is dropped when it was asked for before
    /// - a check that passed since, here or on another device, whatever it says (it tells the state the pass ended);
    /// - the vault said it is held or due, if it says the check is not due (judged by what the vault said, not by this phone's
    ///   clock: a hold begins at the deadline, so an open answer that crosses a `vault.held` mostly comes after it);
    /// - a try spent since, or a count begun anew: its count may not know of it (a held or due answer is shown all the same,
    ///   with the count shown, and the count is read again);
    /// - a read shown that was sent later.
    func statusVerdict(seq: Int, sent: StatusKnown, gated: Bool) -> StatusVerdict {
        let now = StatusKnown(passes: checkPasses, gates: gates, spends: spends)
        let outdated = now.passes != sent.passes || now.spends != sent.spends || (now.gates != sent.gates && !gated)
        let older = seq < readsApplied
        if !outdated, !older { return .take }
        // It answers held or due, and it knew every pass and every gate: only its count may lack a try spent since.
        if gated, !older, now.passes == sent.passes, now.spends != sent.spends { return .takeState }
        return older && appliedKnew == now ? .superseded : .again
    }

    /// `vault.status`: the view it gives, and whether it is a fresh one (one read sent after everything that happened: a read
    /// answering after a later one that knew it all gives that one's view). False: the answer was dropped (a wipe, a check that
    /// passed, a try spent or a `vault.held` after the read was sent), or the vault sent no `owner_check`; the view is then the
    /// one held. An answer dropped for what happened since starts one more read, sent after
    /// it. A read that was answered is no failure, whatever became of its answer (a probe finds the vault open).
    /// [starter]: the ``clears`` of whoever asked for the read (nil: now); after a sign-out or a wipe since, nothing is sent.
    /// [rereadOnce]: an answer dropped for what happened since is read once more here (within the caller's wait), not only by
    /// the read started after it; that second read is not repeated.
    func readStatus(starter: Int? = nil, rereadOnce: Bool = false) async throws -> (view: OwnerCheckView?, fresh: Bool) {
        let since = mark()
        let cleared = starter ?? clears
        guard cleared == clears else { return (ownerCheck, false) }
        let sent = StatusKnown(passes: checkPasses, gates: gates, spends: spends)
        let noticesAtSend = heldNotices
        readsSent += 1
        let seq = readsSent
        let (st0, recovery) = try await vault { try await self.ops().statusAndRecovery() }
        // A wipe meanwhile: nothing of the old vault is kept.
        guard cleared == clears else { return (ownerCheck, false) }
        readsHandled += 1
        presenceFromStatus(recovery)
        onRecoveryStatus(recovery, since)
        guard let st = st0 else { return (ownerCheck, false) }
        let state: OwnerCheckState = switch st.state {
        case "held": .held
        case "due": .due
        default: .ok
        }
        let verdict = statusVerdict(seq: seq, sent: sent, gated: state != .ok)
        switch verdict {
        case .take, .takeState: break
        // A read sent later is shown and knew everything this one could: its view is the answer (a failed check's follow-up that
        // crossed a re-read still has its count).
        case .superseded: return (ownerCheck, true)
        case .again: return try await readAgain(cleared, once: rereadOnce)
        }
        let v = applied(st, state: state, verdict: verdict, seq: seq, noticesAtSend: noticesAtSend)
        // Only its state was shown (the count shown stays): the count is the next read's, within the caller's wait if it has one.
        if verdict == .takeState { return try await readAgain(cleared, once: rereadOnce) }
        return (ownerCheck ?? v, true)
    }

    /// The next read, inside the call ([once]) or started after it; not the answer of this call.
    private func readAgain(_ cleared: Int, once: Bool) async throws -> (view: OwnerCheckView?, fresh: Bool) {
        if once { return try await readStatus(starter: cleared) }
        refreshQuietly()
        return (ownerCheck, false)
    }

    /// Shows the answer [st] a read sent before gave, which the verdict took.
    private func applied(
        _ st: OwnerCheckStatus, state: OwnerCheckState, verdict: StatusVerdict, seq: Int, noticesAtSend: Int
    ) -> OwnerCheckView {
        var v = OwnerCheckView(
            state: state,
            deadline: Self.instant(st.deadline),
            intervalSeconds: st.intervalSeconds ?? OwnerCheckView.maxIntervalSeconds,
            failures: st.failures ?? 0,
            hold: st.hold ?? true,
            holdOffUntil: Self.instant(st.holdOffUntil),
            // 0.19.0: the status says what is waiting; from an older vault only `vault.held` does.
            waiting: state == .ok ? nil : Self.counts(st.waiting) ?? ownerCheck?.waiting,
            // (Release L) As the vault computes it now; absent before L.
            idleLockAt: Self.instant(st.idleLockAt)
        )
        // A `vault.held` that came since the read was sent is newer in all it says. (A refusal says none of it.) Its state is the
        // answer's own (a notice may come with the hold off: `due`); the notice says the counts, the deadline and the idle lock's
        // time.
        if heldNotices != noticesAtSend, let shown = ownerCheck {
            v = v.withNotice(shown)
            v.state = v.holdOff(now()) ? .due : .held
        }
        readsApplied = seq
        if verdict == .takeState {
            // The count it says may not know of a try spent since: the count shown stays.
            if let shown = ownerCheck { v.failures = shown.failures }
        } else {
            appliedKnew = StatusKnown(passes: checkPasses, gates: gates, spends: spends)
            estimate = max(OwnerCheckView.maxFailures - (st.failures ?? 0), 0)
        }
        set(v)
        return v
    }

    /// The checks left as a read sent now says them; nil when none could be shown (never a count from before).
    func freshChecksLeft() async -> Int? {
        guard let r = try? await readStatus(rereadOnce: true), r.fresh else { return nil }
        return r.view?.checksLeft
    }
}

extension OwnerCheckView {
    /// This view of a held or due vault, with what [notice] (the view a later `vault.held` made) says newer: the counts, the
    /// deadline and the idle lock's time. (The state is the answer's own: the hold it says is on or off.)
    func withNotice(_ notice: OwnerCheckView) -> OwnerCheckView {
        var v = self
        v.waiting = notice.waiting ?? waiting
        v.deadline = notice.deadline ?? deadline
        v.idleLockAt = notice.idleLockAt ?? idleLockAt
        return v
    }
}
