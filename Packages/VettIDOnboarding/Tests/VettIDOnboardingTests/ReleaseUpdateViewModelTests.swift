import Foundation
import Testing
import VettIDData
import VettIDDataTesting
@testable import VettIDOnboarding

/// The update screen and the update's own screens (owner decision 2026-10-09), and What's new on the unlock screen.
/// Mirrors vettid-android `ReleaseUpdateViewModelTest` and `UnlockViewModelTest.whatsNewIsLookedUpForTheOfferOnly`.
@MainActor
@Suite struct ReleaseUpdateViewModelTests {
    let vault = FakeVaultRepository(.unlocked)

    func rel(_ n: UInt64) -> ReleaseView { FakeVaultRepository.release(n) }

    var offer: ReleaseUpdateOffer { ReleaseUpdateOffer(current: rel(4), target: rel(5)) }

    let available = ReleaseNotes.available(
        host: "vettid.org",
        entry: ReleaseLogEntry(
            release: 5, summary: "Faster unlocks.", changes: ["Unlock takes one round trip."], security: .none, securityText: nil
        ),
        earlier: []
    )

    @Test func theUpdateStartsOnlyWithTheMembersApprovalAndPin() async {
        let updates = FakeReleaseUpdates(offer: offer)
        let vm = ReleaseUpdateViewModel(updates: updates, ownerCheck: vault, notes: FakeReleaseNotes())
        await vm.settle()
        #expect(updates.refreshed == 1)
        #expect(updates.calls.isEmpty)
        #expect(!vm.state.submitAllowed(pinTyped: 0))
        #expect(!vm.approve(pin: ""))
        #expect(updates.calls.isEmpty)
        #expect(vm.state.submitAllowed(pinTyped: 6))
        #expect(vm.approve(pin: "246802"))
        #expect(updates.calls == ["start:246802:5"])
    }

    @Test func whatsNewLoadsForTheOfferAndNeverHoldsTheApprovalUp() async {
        let updates = FakeReleaseUpdates(offer: offer)
        let notes = FakeReleaseNotes(available)
        let gate = TestDeferred<ReleaseNotes>()
        notes.gate = gate
        let vm = ReleaseUpdateViewModel(updates: updates, ownerCheck: vault, notes: notes)
        await vm.settle(refreshOnly: true)
        // Still loading: approving is possible all the same.
        #expect(vm.state.notes == nil)
        #expect(vm.state.submitAllowed(pinTyped: 6))
        gate.complete(available)
        await vm.settle()
        #expect(vm.state.notes == available)
        #expect(notes.asked == [5])
    }

    @Test func unavailableNotesStillAllowTheUpdate() async {
        let updates = FakeReleaseUpdates(offer: offer)
        let vm = ReleaseUpdateViewModel(updates: updates, ownerCheck: vault, notes: FakeReleaseNotes(.unavailable))
        await vm.settle()
        #expect(vm.state.notes == .unavailable)
        vm.approve(pin: "246802")
        #expect(updates.calls == ["start:246802:5"])
    }

    @Test func aNewerOfferLoadsItsOwnNotes() async {
        let updates = FakeReleaseUpdates(offer: offer)
        let notes = FakeReleaseNotes(available)
        let vm = ReleaseUpdateViewModel(updates: updates, ownerCheck: vault, notes: notes)
        await vm.settle()
        updates.offer = ReleaseUpdateOffer(current: rel(4), target: rel(5)) // the same release again: nothing new
        await vm.settle()
        notes.answer = .unavailable
        updates.offer = ReleaseUpdateOffer(current: rel(4), target: rel(6))
        #expect(await eventually { notes.asked == [5, 6] && vm.state.notes == .unavailable }, "\(notes.asked) \(vm.state.notes)")
    }

    @Test func theOwnerCheckComesFirst() async {
        let updates = FakeReleaseUpdates(offer: offer)
        vault.ownerCheck = OwnerCheckView(state: .held, deadline: Date().addingTimeInterval(-60))
        let vm = ReleaseUpdateViewModel(updates: updates, ownerCheck: vault, notes: FakeReleaseNotes())
        await vm.settle()
        #expect(vm.state.checkDue)
        vm.approve(pin: "246802")
        #expect(updates.calls.isEmpty)
    }

    /// (§11.14.9) A PIN or password change undecided: the PIN waits, with the gate's words, and nothing starts.
    @Test func anUndecidedChangeHoldsTheApproval() async {
        let updates = FakeReleaseUpdates(offer: offer)
        updates.changeHold = .changeChecking
        let vm = ReleaseUpdateViewModel(updates: updates, ownerCheck: vault, notes: FakeReleaseNotes())
        await vm.settle()
        #expect(vm.state.changeHold == .changeChecking && !vm.state.pinAllowed)
        #expect(!vm.approve(pin: "246802"))
        #expect(updates.calls.isEmpty)
        updates.changeHold = nil
        await vm.settle()
        #expect(vm.state.pinAllowed)
    }

    @Test func noOfferNothingToApprove() async {
        let updates = FakeReleaseUpdates(offer: nil)
        let vm = ReleaseUpdateViewModel(updates: updates, ownerCheck: vault, notes: FakeReleaseNotes())
        await vm.settle()
        #expect(!vm.state.loading)
        vm.approve(pin: "246802")
        #expect(updates.calls.isEmpty)
    }

    @Test func aWrongPinWaitsOutTheBackoffBeforeTryingAgain() async {
        let updates = FakeReleaseUpdates(offer: offer)
        let ticker = StepTicker()
        let vm = ReleaseUpdateFlowViewModel(updates: updates, tick: ticker.tick)
        updates.progress = UpdateProgress(step: .badPin, from: rel(4), to: rel(5), failure: .backoff, waitSeconds: 3)
        await ticker.settle()
        #expect(vm.state.waitSeconds == 3)
        #expect(!vm.retry(pin: "246802"))
        #expect(updates.calls.isEmpty)
        for _ in 0..<3 { await ticker.advance() }
        #expect(vm.state.waitSeconds == 0)
        #expect(vm.retry(pin: "246802"))
        #expect(updates.calls == ["retry:246802"])
    }

    @Test func returningToTheOldReleaseAsksFirst() async {
        let updates = FakeReleaseUpdates(offer: offer)
        let vm = ReleaseUpdateFlowViewModel(updates: updates)
        updates.progress = UpdateProgress(step: .newReleaseFailed, from: rel(4), to: rel(5), failure: .noResponse, canAbandon: true)
        await vm.settle()
        vm.askAbandon()
        #expect(vm.state.abandonConfirm)
        #expect(updates.calls.isEmpty)
        #expect(vm.confirmAbandon(pin: "246802"))
        #expect(!vm.state.abandonConfirm)
        #expect(updates.calls == ["abandon:246802"])
    }

    @Test func noWayBackIsAskedWhereThereIsNone() async {
        let updates = FakeReleaseUpdates(offer: offer)
        let vm = ReleaseUpdateFlowViewModel(updates: updates)
        updates.progress = UpdateProgress(step: .newReleaseFailed, from: rel(4), to: rel(5), failure: .noResponse, canAbandon: false)
        await vm.settle()
        vm.askAbandon()
        #expect(!vm.state.abandonConfirm)
    }

    @Test func finishingLeavesTheOutcome() async {
        let updates = FakeReleaseUpdates(offer: offer)
        let vm = ReleaseUpdateFlowViewModel(updates: updates)
        updates.progress = UpdateProgress(step: .failed, from: rel(4), to: rel(5), failure: .network)
        await vm.settle()
        vm.finish()
        #expect(updates.calls == ["finish"])
        #expect(updates.progress == nil)
    }

    /// (VAULT-MESSAGING §11.14.9 step 2; chosen; not in the spec) Which PIN the vault expects is read when the keypad
    /// becomes usable: at once when it is, else when the hold lifts; not when the PIN is handed over.
    @Test func thePinsGenerationIsReadWhenTheKeypadOpens() async {
        let first = FakeReleaseUpdates(offer: offer)
        first.pinGeneration = 3
        let open = ReleaseUpdateViewModel(updates: first, ownerCheck: vault, notes: FakeReleaseNotes())
        await open.settle()
        first.pinGeneration = 4
        #expect(open.approve(pin: "246802"))
        #expect(first.generations == [3])
        let updates = FakeReleaseUpdates(offer: offer)
        updates.pinGeneration = 3
        updates.changeHold = .changeChecking
        let held = ReleaseUpdateViewModel(updates: updates, ownerCheck: vault, notes: FakeReleaseNotes())
        await held.settle()
        #expect(!held.state.pinAllowed)
        updates.pinGeneration = 4
        updates.changeHold = nil
        await held.settle()
        #expect(held.state.pinAllowed)
        #expect(held.approve(pin: "135791"))
        #expect(updates.generations == [4] && updates.calls == ["start:135791:5"])
    }

    /// A change decided while the member types the PIN on the update screen: nothing is sent with it, and the update's
    /// screen asks for the PIN again, read anew when its keypad opens.
    @Test func aChangeWhileThePinIsTypedSendsNothingAndAsksAgain() async throws {
        let updates = FakeReleaseUpdates(offer: offer)
        let vm = ReleaseUpdateViewModel(updates: updates, ownerCheck: vault, notes: FakeReleaseNotes())
        await vm.settle()
        updates.pinGeneration = 1
        #expect(vm.approve(pin: "246802"))
        #expect(updates.calls == ["refused:246802"])
        let p = try #require(updates.progress)
        #expect(p.step == .failed && p.failureCode == VaultManager.codePinTakenBefore)
        let flow = ReleaseUpdateFlowViewModel(updates: updates)
        await flow.settle()
        #expect(flow.state.pinAllowed)
        #expect(flow.retry(pin: "135791"))
        #expect(updates.calls == ["refused:246802", "retry:135791"])
        #expect(updates.generations == [0, 1])
    }

    /// The update's own keypad: read when a step waits for the PIN; a change while the member types it there is refused
    /// too, for "Try again" and for "Return to release N".
    @Test func theUpdatesKeypadIsReadWhenAStepWaitsForThePin() async {
        let updates = FakeReleaseUpdates(offer: offer)
        let vm = ReleaseUpdateFlowViewModel(updates: updates)
        updates.progress = UpdateProgress(step: .approving, from: rel(4), to: rel(5))
        await vm.settle()
        #expect(!vm.state.pinAllowed)
        updates.pinGeneration = 2
        updates.progress = UpdateProgress(step: .newReleaseFailed, from: rel(4), to: rel(5), failure: .noResponse, canAbandon: true)
        await vm.settle()
        updates.pinGeneration = 3
        #expect(vm.retry(pin: "246802"))
        // Read again as the keypad empties; another change while the PIN is typed for the return.
        updates.pinGeneration = 4
        vm.askAbandon()
        #expect(vm.confirmAbandon(pin: "246802"))
        #expect(updates.generations == [2, 3])
        #expect(updates.calls == ["refused:246802", "refused:246802"])
    }

    /// A change after the keypad opened but before the first digit: the reading is taken again as typing starts, and the
    /// approval goes; a change after the first digit is refused.
    @Test func theReadingIsRenewedAtTheFirstDigit() async {
        let updates = FakeReleaseUpdates(offer: offer)
        updates.pinGeneration = 3
        let vm = ReleaseUpdateViewModel(updates: updates, ownerCheck: vault, notes: FakeReleaseNotes())
        await vm.settle()
        updates.pinGeneration = 4
        vm.pinTypingStarted()
        #expect(vm.approve(pin: "246802"))
        #expect(updates.calls == ["start:246802:5"] && updates.generations == [4])
        let late = FakeReleaseUpdates(offer: offer)
        let typed = ReleaseUpdateViewModel(updates: late, ownerCheck: vault, notes: FakeReleaseNotes())
        await typed.settle()
        typed.pinTypingStarted()
        late.pinGeneration = 1
        #expect(typed.approve(pin: "246802"))
        #expect(late.calls == ["refused:246802"])
    }

    /// The update's own keypad as well: "Try again" goes with the reading taken at its first digit.
    @Test func theUpdatesKeypadIsRenewedAtTheFirstDigit() async {
        let updates = FakeReleaseUpdates(offer: offer)
        let vm = ReleaseUpdateFlowViewModel(updates: updates)
        updates.progress = UpdateProgress(step: .failed, from: rel(4), to: rel(5), failure: .network)
        await vm.settle()
        updates.pinGeneration = 1
        vm.pinTypingStarted()
        #expect(vm.retry(pin: "246802"))
        vm.pinTypingStarted()
        updates.pinGeneration = 2
        #expect(vm.retry(pin: "246802"))
        #expect(updates.calls == ["retry:246802", "refused:246802"] && updates.generations == [1, 1])
    }

    /// A reading is used once: after a PIN taken before a change is refused without the keypad ever closing (the step
    /// fails at once), the PIN typed again on the same screen goes with a fresh reading.
    @Test func aReadingIsUsedOnce() async {
        let updates = FakeReleaseUpdates(offer: offer)
        let vm = ReleaseUpdateFlowViewModel(updates: updates)
        updates.progress = UpdateProgress(step: .failed, from: rel(4), to: rel(5), failure: .network)
        await vm.settle()
        updates.pinGeneration = 1
        #expect(vm.retry(pin: "246802"))
        #expect(vm.retry(pin: "246802"))
        #expect(updates.calls == ["refused:246802", "retry:246802"])
        #expect(updates.generations == [0, 1])
    }

    /// (§11.14.9; chosen; not in the spec) While a PIN or password change is undecided the unlock screen does not offer
    /// the approval and none goes with the unlock, even one turned on before.
    @Test func noApprovalWithTheUnlockWhileAChangeIsUndecided() async {
        let locked = FakeVaultRepository(.locked)
        locked.preflightInfo = PreflightInfo(routed: rel(4), lastNumber: 4, softwareUpdated: false, rollback: false, offer: rel(5))
        let vm = UnlockViewModel(vault: locked, account: locked)
        await vm.settle()
        vm.setApproveOffer(true)
        locked.releaseUpdateHeld = true
        await vm.settle()
        #expect(vm.state.updateHeld)
        vm.setPin("40281795")
        vm.submit()
        await vm.settle()
        #expect(locked.lastApproved == nil)
        // Without the hold the approval goes.
        locked.releaseUpdateHeld = false
        try? await locked.lock()
        let again = UnlockViewModel(vault: locked, account: locked)
        await again.settle()
        again.setApproveOffer(true)
        again.setPin("40281795")
        again.submit()
        await again.settle()
        #expect(locked.lastApproved == rel(5))
    }

    /// (RELEASE-UPDATES §2 step 2) The approval is not gated on the notes: with the notes still loading or unavailable,
    /// ticking it sends the same approval with the unlock as ever.
    @Test func theApprovalDoesNotWaitForTheNotes() async {
        for notes in [nil, FakeReleaseNotes(.unavailable)] {
            let locked = FakeVaultRepository(.locked)
            locked.preflightInfo = PreflightInfo(routed: rel(4), lastNumber: 4, softwareUpdated: false, rollback: false, offer: rel(5))
            let vm = UnlockViewModel(vault: locked, account: locked, releaseNotes: notes)
            await vm.settle()
            #expect(!vm.state.updateHeld)
            vm.setApproveOffer(true)
            vm.setPin("40281795")
            vm.submit()
            await vm.settle()
            #expect(locked.lastApproved == rel(5))
        }
        // A repository that never answers leaves the notes loading, and the approval still goes.
        let locked = FakeVaultRepository(.locked)
        locked.preflightInfo = PreflightInfo(routed: rel(4), lastNumber: 4, softwareUpdated: false, rollback: false, offer: rel(5))
        let vm = UnlockViewModel(vault: locked, account: locked)
        await vm.settle()
        #expect(vm.state.notes == nil)
        vm.setApproveOffer(true)
        #expect(vm.state.approveOffer)
    }

    /// A tick belongs to the offer it was given on: a new check (a retry) clears it, so it never carries to another
    /// release or PCR0, and nothing is approved with the next unlock unless it is ticked again.
    @Test func theTickDoesNotCarryToAnotherOffer() async {
        let locked = FakeVaultRepository(.locked)
        locked.preflightInfo = PreflightInfo(routed: rel(4), lastNumber: 4, softwareUpdated: false, rollback: false, offer: rel(5))
        let vm = UnlockViewModel(vault: locked, account: locked)
        await vm.settle()
        vm.setApproveOffer(true)
        locked.preflightInfo = PreflightInfo(routed: rel(4), lastNumber: 4, softwareUpdated: false, rollback: false, offer: rel(6))
        vm.retryPreflight()
        await vm.settle()
        #expect(vm.state.preflight?.offer == rel(6) && !vm.state.approveOffer)
        vm.setPin("40281795")
        vm.submit()
        await vm.settle()
        #expect(locked.lastApproved == nil)
        // The same offer read again keeps its tick.
        vm.setApproveOffer(true)
        vm.retryPreflight()
        await vm.settle()
        #expect(vm.state.approveOffer)
        // The same release with another PCR0 does not.
        var other = rel(6)
        other.pcr0 = String(repeating: "cd", count: 48)
        locked.preflightInfo = PreflightInfo(routed: rel(4), lastNumber: 4, softwareUpdated: false, rollback: false, offer: other)
        vm.retryPreflight()
        await vm.settle()
        #expect(vm.state.preflight?.offer == other && !vm.state.approveOffer)
    }

    /// The tick is also cleared by a failed check, a rollback and an offer that is gone after a new check.
    @Test func theTickIsClearedByAFailedCheckARollbackAndNoOffer() async {
        func ticked() async -> (FakeVaultRepository, UnlockViewModel) {
            let locked = FakeVaultRepository(.locked)
            locked.preflightInfo = PreflightInfo(routed: rel(4), lastNumber: 4, softwareUpdated: false, rollback: false, offer: rel(5))
            let vm = UnlockViewModel(vault: locked, account: locked)
            await vm.settle()
            vm.setApproveOffer(true)
            return (locked, vm)
        }
        let (failing, a) = await ticked()
        failing.fail["preflight"] = FakeVaultRepository.failure(.enclave, code: "enclave")
        a.retryPreflight()
        await a.settle()
        #expect(a.state.preflightError == .enclave && !a.state.approveOffer)

        let (older, b) = await ticked()
        older.preflightInfo = PreflightInfo(routed: rel(2), lastNumber: 4, softwareUpdated: false, rollback: true, offer: rel(5))
        b.retryPreflight()
        await b.settle()
        #expect(b.state.preflight?.rollback == true && !b.state.approveOffer)

        let (gone, c) = await ticked()
        gone.preflightInfo = PreflightInfo(routed: rel(5), lastNumber: 5, softwareUpdated: false, rollback: false, offer: nil)
        c.retryPreflight()
        await c.settle()
        #expect(c.state.preflight?.offer == nil && !c.state.approveOffer)
    }

    @Test func whatsNewIsLookedUpForTheUnlockOfferOnly() async {
        let notes = FakeReleaseNotes(.unavailable)
        let locked = FakeVaultRepository(.locked)
        let first = UnlockViewModel(vault: locked, account: locked, releaseNotes: notes)
        await first.settle()
        #expect(notes.asked.isEmpty) // no offer
        locked.preflightInfo = PreflightInfo(
            routed: rel(4), lastNumber: 4, softwareUpdated: false, rollback: false, offer: rel(6), between: [rel(5)]
        )
        let vm = UnlockViewModel(vault: locked, account: locked, releaseNotes: notes)
        await vm.settle()
        #expect(notes.asked == [6])
        #expect(vm.state.notes == .unavailable)
        // An older release: the PIN is not sent, and nothing is offered.
        locked.preflightInfo = PreflightInfo(routed: rel(2), lastNumber: 4, softwareUpdated: false, rollback: true, offer: rel(6))
        let rollback = UnlockViewModel(vault: locked, account: locked, releaseNotes: notes)
        await rollback.settle()
        #expect(notes.asked == [6])
    }

    /// (§6.7.1) A step that failed for want of a usable `user_guid`, with the vault open: no PIN and no "Try again", which
    /// could never work (vettid-android #14199). Another `notSupported`, or the code alone, still allows them.
    @Test func noTryAgainOnAPhoneWithoutAUserGuid() async {
        let updates = FakeReleaseUpdates(offer: offer)
        let vm = ReleaseUpdateFlowViewModel(updates: updates)
        var p = UpdateProgress(step: .failed, from: rel(4), to: rel(5), failure: .notSupported, waitSeconds: 0)
        p.failureCode = UnlockAttempt.codeNoUserGuid
        p.vaultOpen = true
        updates.progress = p
        await vm.settle()
        #expect(p.noUserGuid && !vm.state.pinAllowed && !vm.state.retryAllowed(pinTyped: 6))
        #expect(!vm.retry(pin: "246802") && updates.calls.isEmpty)

        for (kind, code) in [(FailureKind.notSupported, "other"), (.other, UnlockAttempt.codeNoUserGuid)] {
            p.failure = kind
            p.failureCode = code
            updates.progress = p
            await vm.settle()
            #expect(!p.noUserGuid && vm.state.retryAllowed(pinTyped: 6), "\(kind) \(code)")
        }
    }

    /// (§6.7.1) On a phone without a usable `user_guid`, no update could reopen the vault: no PIN is asked on the offer,
    /// nothing is approved, and the update's own screens open no keypad (the way back and a retry after the move included).
    @Test func noPinIsAskedOnAPhoneWithoutAUserGuid() async {
        let updates = FakeReleaseUpdates(offer: offer)
        updates.userGuidUsable = false
        let vm = ReleaseUpdateViewModel(updates: updates, ownerCheck: vault, notes: FakeReleaseNotes())
        await vm.settle()
        #expect(vm.state.noUserGuid && !vm.state.pinAllowed && !vm.state.submitAllowed(pinTyped: 6))
        #expect(!vm.approve(pin: "246802") && updates.calls.isEmpty)

        let flow = ReleaseUpdateFlowViewModel(updates: updates)
        updates.progress = UpdateProgress(step: .newReleaseFailed, from: rel(4), to: rel(5), failure: .network, canAbandon: true)
        await flow.settle()
        #expect(flow.state.noUserGuid && !flow.state.pinAllowed && !flow.retry(pin: "246802"))
        #expect(updates.calls.isEmpty)
    }
}

/// One second of a countdown at a time, moved on only by the test.
@MainActor
final class StepTicker {
    private var waiters: [CheckedContinuation<Void, any Error>] = []

    /// Isolated to the main actor, as the view model's countdowns are: a countdown's waiter is added before it suspends, with
    /// no hop off the main actor between, so a second the test gives right after is never one it was not yet waiting for.
    var tick: @Sendable () async throws -> Void {
        { @MainActor [weak self] in try await self?.wait() }
    }

    private func wait() async throws {
        try await withCheckedThrowingContinuation { waiters.append($0) }
    }

    func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }

    /// One second passes.
    func advance() async {
        await settle()
        let w = waiters
        waiters = []
        for c in w { c.resume() }
        await settle()
    }
}

extension ReleaseUpdateViewModelTests {
    /// The countdown follows the wait's deadline on a monotonic clock, not a count of ticks: when a tick comes ten seconds of
    /// that clock late (the app was suspended), the wait shows ten seconds less, and it ends when the deadline passes.
    @Test func theBackoffFollowsItsDeadline() async {
        let updates = FakeReleaseUpdates(offer: offer)
        let ticker = StepTicker()
        let wait = FakeWaitClock()
        let step = ticker.tick
        let vm = ReleaseUpdateFlowViewModel(
            updates: updates, tick: { try await step(); wait.advance(seconds: 10) }, waitNow: { wait.now() }
        )
        updates.progress = UpdateProgress(step: .badPin, from: rel(4), to: rel(5), failure: .backoff, waitSeconds: 30)
        await ticker.settle()
        #expect(vm.state.waitSeconds == 30)
        await ticker.advance()
        #expect(vm.state.waitSeconds == 20)
        await ticker.advance()
        await ticker.advance()
        #expect(vm.state.waitSeconds == 0)
    }
}
