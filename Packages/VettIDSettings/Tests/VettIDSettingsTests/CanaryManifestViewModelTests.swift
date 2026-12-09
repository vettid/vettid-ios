import Foundation
import Observation
import Testing
import VettIDData
import VettIDDataTesting
@testable import VettIDSettings

/// The canary manifest dialog's view model (VAULT-RELEASES §10.1 step 9): a document from the inbox is checked, shown, and
/// installed only on the member's confirmation; a refusal installs nothing; Attestation shows and removes the installed
/// one. Mirrors vettid-android `CanaryManifestViewModelTest`.
@MainActor
@Suite struct CanaryManifestViewModelTests {
    let inbox = CanaryManifestInbox()
    let repo = FakeCanaryRepository()
    let doc = Array(#"{"manifest":"…"}"#.utf8)
    static let view = CanaryManifestView(
        serial: 8, keyID: "1edbb48b6669decd", sha256: String(repeating: "ab", count: 32),
        releases: [ReleaseView(number: 3, pcr0: String(repeating: "a3", count: 48), status: "active", endsAt: nil, notes: "https://x/3")]
    )

    @Test func aDocumentIsCheckedShownAndInstalledOnlyWhenConfirmed() async {
        let m = CanaryManifestViewModel(inbox: inbox, repo: repo)
        m.receive()
        #expect(m.prompt == nil && repo.checked.isEmpty)
        inbox.offer(doc)
        m.receive()
        #expect(inbox.document == nil, "taken from the inbox")
        await m.settle()
        #expect(m.prompt == .confirm(Self.view))
        #expect(repo.checked == [doc] && repo.installed.isEmpty)
        m.confirm()
        #expect(m.prompt == nil)
        await m.settle()
        #expect(m.prompt == .installed(Self.view) && repo.installed == [doc])
        m.dismiss()
        #expect(m.prompt == nil)
        // Nothing left to confirm.
        m.confirm()
        await m.settle()
        #expect(repo.installed.count == 1)
    }

    @Test func cancellingInstallsNothing() async {
        let m = CanaryManifestViewModel(inbox: inbox, repo: repo)
        inbox.offer(doc)
        m.receive()
        await m.settle()
        m.dismiss()
        m.confirm()
        await m.settle()
        #expect(m.prompt == nil && repo.installed.isEmpty)
    }

    @Test func aRefusalSaysWhyAndInstallsNothing() async {
        repo.refusal = VaultFailure(.manifest, code: CanaryManifestCodes.older)
        let m = CanaryManifestViewModel(inbox: inbox, repo: repo)
        inbox.offer(doc)
        m.receive()
        await m.settle()
        #expect(m.prompt == .refused(code: CanaryManifestCodes.older))
        m.confirm()
        await m.settle()
        #expect(repo.installed.isEmpty)
    }

    /// A wipe of this phone while the dialog asks: it closes, and the document is not installed.
    @Test func aWipeWhileTheDialogIsPendingClosesIt() async {
        let m = CanaryManifestViewModel(inbox: inbox, repo: repo)
        inbox.offer(doc)
        m.inboxChanged()
        await m.settle()
        #expect(m.prompt == .confirm(Self.view))
        inbox.reset()
        m.inboxChanged()
        #expect(m.prompt == nil)
        m.confirm()
        await m.settle()
        #expect(m.prompt == nil && repo.installed.isEmpty)
    }

    /// A wipe while the installation runs: its answer is not shown.
    @Test func aWipeDuringTheInstallationShowsNothing() async {
        let m = CanaryManifestViewModel(inbox: inbox, repo: repo)
        inbox.offer(doc)
        m.inboxChanged()
        await m.settle()
        m.confirm()
        inbox.reset()
        m.inboxChanged()
        await m.settle()
        #expect(m.prompt == nil)
    }

    /// The vault locks while a confirmed installation runs: nothing is shown while it is locked, and its result is said
    /// once it is open again, not dropped. A document still asked about at a lock is dropped, nothing installed.
    @Test func aLockDuringTheInstallationSaysItsResultOnceOpen() async {
        let gate = TestDeferred<Void>()
        repo.installGate = gate
        let m = CanaryManifestViewModel(inbox: inbox, repo: repo)
        inbox.offer(doc)
        m.inboxChanged()
        await m.settle()
        m.confirm()
        m.closeForLock()
        gate.complete(())
        await m.settle()
        #expect(m.prompt == nil && repo.installed == [doc], "installed, nothing shown over the locked vault")
        m.inboxChanged()
        #expect(m.prompt == .installed(Self.view))
        m.dismiss()
        // Opened again before it ends: the result is shown at once.
        repo.refusal = nil
        let second = TestDeferred<Void>()
        repo.installGate = second
        inbox.offer(doc)
        m.inboxChanged()
        await m.settle()
        m.confirm()
        m.closeForLock()
        m.inboxChanged()
        second.complete(())
        await m.settle()
        #expect(m.prompt == .installed(Self.view))
        // Asked about at a lock: dropped.
        m.dismiss()
        repo.installGate = nil
        inbox.offer(doc)
        m.inboxChanged()
        await m.settle()
        #expect(m.prompt == .confirm(Self.view))
        m.closeForLock()
        m.inboxChanged()
        m.confirm()
        await m.settle()
        #expect(m.prompt == nil && repo.installed.count == 2)
    }

    /// "Finish the move" (VAULT-MESSAGING §11.14.10): its lock takes the real phase to locked while the root keeps showing the
    /// open app. The dialog follows the real phase: the document asked about closes, and after the unlock it is gone and
    /// nothing can be confirmed.
    @Test func theMovesLockClosesTheDialogThoughTheOpenAppStaysShown() async {
        let m = CanaryManifestViewModel(inbox: inbox, repo: repo)
        let follow = { (phase: AppPhase, finishingMove: Bool) in
            m.follow(ready: CanaryManifestViewModel.vaultOpen(phase: phase, finishingMove: finishingMove))
        }
        follow(.unlocked, false)
        inbox.offer(doc)
        follow(.unlocked, false)
        await m.settle()
        #expect(m.prompt == .confirm(Self.view))
        // The move begins, then locks: the phase shown is still the open app's.
        follow(.unlocked, true)
        follow(.locked, true)
        #expect(m.prompt == nil)
        // The move's unlock, then its end.
        follow(.unlocked, true)
        follow(.unlocked, false)
        await m.settle()
        #expect(m.prompt == nil)
        m.confirm()
        await m.settle()
        #expect(m.prompt == nil && repo.installed.isEmpty)
        #expect(!CanaryManifestViewModel.vaultOpen(phase: .locked, finishingMove: false))
        #expect(!CanaryManifestViewModel.vaultOpen(phase: .unlocked, finishingMove: true))
        #expect(CanaryManifestViewModel.vaultOpen(phase: .unlocked, finishingMove: false))
    }

    /// An installation runs, a second document arrives and is being checked, and the vault locks: nothing is shown over the
    /// lock, and the second document is never asked about (so never installed) without the member seeing it again.
    @Test func aSecondDocumentsCheckIsNotShownOverTheLock() async {
        let gate = TestDeferred<Void>()
        repo.installGate = gate
        let m = CanaryManifestViewModel(inbox: inbox, repo: repo)
        inbox.offer(doc)
        m.inboxChanged()
        await eventuallyPrompt(m, .confirm(Self.view))
        m.confirm()
        inbox.offer(doc)
        m.inboxChanged()
        m.closeForLock()
        for _ in 0..<50 { await Task.yield() }
        #expect(m.prompt == nil && repo.checked.count == 2)
        m.confirm()
        #expect(m.prompt == nil)
        gate.complete(())
        await m.settle()
        #expect(m.prompt == nil && repo.installed == [doc], "only the first, confirmed before the lock")
        m.inboxChanged()
        #expect(m.prompt == .installed(Self.view))
    }

    /// A result held over a lock stays shown until the member closes it; the file waiting meanwhile is checked only after.
    @Test func aHeldResultStaysUntilClosedThenTheWaitingFileIsTaken() async {
        let m = CanaryManifestViewModel(inbox: inbox, repo: repo)
        inbox.offer(doc)
        m.inboxChanged()
        await m.settle()
        m.confirm()
        m.closeForLock()
        await m.settle()
        inbox.offer(doc)
        m.inboxChanged()
        #expect(m.prompt == .installed(Self.view) && inbox.document != nil, "the result first; the file waits")
        // Asked to take the file while the result is shown (the root does on any change of the inbox): it still waits.
        m.receive()
        #expect(m.prompt == .installed(Self.view) && inbox.document != nil)
        m.dismiss()
        await eventuallyPrompt(m, .confirm(Self.view))
        #expect(inbox.document == nil)
    }

    /// A file that could not be read, said while a held result waits: both are said, in turn.
    @Test func anUnreadableFileDoesNotDropAHeldResult() async {
        let m = CanaryManifestViewModel(inbox: inbox, repo: repo)
        inbox.offer(doc)
        m.inboxChanged()
        await m.settle()
        m.confirm()
        m.closeForLock()
        await m.settle()
        inbox.offerUnreadable()
        m.inboxChanged()
        #expect(m.prompt == .installed(Self.view))
        m.dismiss()
        #expect(m.prompt == .refused(code: nil))
        m.dismiss()
        #expect(m.prompt == nil)
    }

    /// Two installations at once: the first ending does not lose the second's result to a lock.
    @Test func twoInstallationsEachSayTheirResult() async {
        let first = TestDeferred<Void>()
        let second = TestDeferred<Void>()
        repo.installGates = [first, second]
        let m = CanaryManifestViewModel(inbox: inbox, repo: repo)
        inbox.offer(doc)
        m.inboxChanged()
        await eventuallyPrompt(m, .confirm(Self.view))
        m.confirm()
        inbox.offer(doc)
        m.inboxChanged()
        await eventuallyPrompt(m, .confirm(Self.view))
        m.confirm()
        first.complete(())
        await eventuallyPrompt(m, .installed(Self.view))
        m.closeForLock()
        second.complete(())
        await m.settle()
        #expect(m.prompt == nil && repo.installed.count == 2)
        m.inboxChanged()
        #expect(m.prompt == .installed(Self.view))
        m.dismiss()
        #expect(m.prompt == .installed(Self.view), "the second installation's result")
        m.dismiss()
        #expect(m.prompt == nil)
    }

    private func eventuallyPrompt(_ m: CanaryManifestViewModel, _ p: CanaryManifestPrompt) async {
        #expect(await eventually(within: .seconds(5)) { m.prompt == p }, "\(String(describing: m.prompt))")
    }

    /// A wipe after an installation ended under a lock: its result is not said.
    @Test func aWipeAfterALockedInstallationShowsNothing() async {
        let m = CanaryManifestViewModel(inbox: inbox, repo: repo)
        inbox.offer(doc)
        m.inboxChanged()
        await m.settle()
        m.confirm()
        m.closeForLock()
        await m.settle()
        inbox.reset()
        m.inboxChanged()
        #expect(m.prompt == nil)
    }

    /// A picked file that could not be read: "It could not be checked", nothing checked or installed.
    @Test func anUnreadableFileIsSaidSo() async {
        let m = CanaryManifestViewModel(inbox: inbox, repo: repo)
        inbox.offerUnreadable()
        m.inboxChanged()
        #expect(m.prompt == .refused(code: nil))
        await m.settle()
        #expect(repo.checked.isEmpty)
        m.dismiss()
        m.inboxChanged()
        #expect(m.prompt == nil, "said once")
    }

    @Test func attestationShowsAndRemovesTheInstalledOne() async {
        let vault = FakeVaultRepository(.unlocked)
        let m = AttestationViewModel(vault: vault, canary: repo)
        #expect(m.canary == nil)
        repo.canaryManifest = Self.view
        #expect(m.canary == Self.view)
        m.removeCanary()
        #expect(m.canary == nil && repo.removals == 1)
        #expect(AttestationViewModel(vault: vault).canary == nil)
    }
}

/// TEST ONLY: a canary manifest repository that answers ``CanaryManifestViewModelTests/view`` or [refusal].
@MainActor
@Observable
final class FakeCanaryRepository: CanaryManifestRepository {
    var canaryManifest: CanaryManifestView?
    @ObservationIgnored var refusal: VaultFailure?
    @ObservationIgnored private(set) var checked: [[UInt8]] = []
    @ObservationIgnored private(set) var installed: [[UInt8]] = []
    @ObservationIgnored private(set) var removals = 0
    /// Holds every installation until completed.
    @ObservationIgnored var installGate: TestDeferred<Void>?
    /// Holds the next installations, one gate each, in order (before ``installGate``).
    @ObservationIgnored var installGates: [TestDeferred<Void>] = []

    func checkCanaryManifest(_ served: [UInt8]) async throws -> CanaryManifestView {
        checked.append(served)
        if let refusal { throw refusal }
        return CanaryManifestViewModelTests.view
    }

    func installCanaryManifest(_ served: [UInt8]) async throws -> CanaryManifestView {
        if !installGates.isEmpty {
            try await installGates.removeFirst().value()
        } else if let installGate {
            try await installGate.value()
        }
        if let refusal { throw refusal }
        installed.append(served)
        canaryManifest = CanaryManifestViewModelTests.view
        return CanaryManifestViewModelTests.view
    }

    func removeCanaryManifest() {
        removals += 1
        canaryManifest = nil
    }
}
