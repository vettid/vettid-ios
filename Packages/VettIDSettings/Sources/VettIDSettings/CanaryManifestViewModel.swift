import Foundation
import Observation
import VettIDData

/// The canary manifest dialog at the root of the UI.
public enum CanaryManifestPrompt: Equatable, Sendable {
    /// A verified document: install it? (the bytes stay in the view model).
    case confirm(CanaryManifestView)
    /// The document was refused ([code]: one of ``CanaryManifestCodes``, or nil). Nothing changed.
    case refused(code: String?)
    /// Installed.
    case installed(CanaryManifestView)
}

/// A served manifest document handed to the app (``CanaryManifestInbox``, VAULT-RELEASES §10.1 step 9): verified first
/// (pinned keys, format, serial rules), shown to the member, installed only on their confirmation. Opening a file with
/// VettID does nothing else. Mirrors vettid-android `CanaryManifestViewModel`.
@MainActor
@Observable
public final class CanaryManifestViewModel {
    public private(set) var prompt: CanaryManifestPrompt?

    @ObservationIgnored private let inbox: CanaryManifestInbox
    @ObservationIgnored private let repo: any CanaryManifestRepository
    @ObservationIgnored private let work = Work()
    /// The verified document the member is asked about.
    @ObservationIgnored private var pending: [UInt8]?
    /// Bumped by every document taken, every dismissal and every lock: the answer of an earlier check is not shown.
    @ObservationIgnored private var generation = 0
    /// A document's check is under way: a result waits for it to end and for its question to be answered.
    @ObservationIgnored private var checking = false
    /// Bumped only by a wipe: an installation started before it says nothing. Installations have this token of their own,
    /// so a lock or a newer document never drops the result of one the member confirmed.
    @ObservationIgnored private var installEpoch = 0
    /// The vault locked (``closeForLock()``): nothing is shown until it is open again (``inboxChanged()``).
    @ObservationIgnored private var closed = false
    /// What must be said and acknowledged, in order: an installation's result (installed, or refused) and a file that could
    /// not be read. Each is shown when nothing else is, and stays until the member closes it; a document waiting in the
    /// inbox is taken only after. (chosen; not in the spec)
    @ObservationIgnored private var results: [CanaryManifestPrompt] = []
    /// ``prompt`` is one of ``results`` (not a question about a document).
    @ObservationIgnored private var showingResult = false

    /// The inbox's resets and unreadable files already followed.
    @ObservationIgnored private var resets: Int
    @ObservationIgnored private var unreadable: Int

    public init(inbox: CanaryManifestInbox, repo: any CanaryManifestRepository) {
        self.inbox = inbox
        self.repo = repo
        resets = inbox.resets
        unreadable = inbox.unreadable
    }

    /// Whether the vault is really open, for the dialog: [phase] is unlocked and "Finish the move" is not running. Not the
    /// phase the root shows: while the move runs the root keeps showing the open app over the move's own lock (VAULT-MESSAGING
    /// §11.14.10), and a document asked about before that lock must not stay to be confirmed after the unlock.
    public nonisolated static func vaultOpen(phase: AppPhase, finishingMove: Bool) -> Bool {
        phase == .unlocked && !finishingMove
    }

    /// The vault's state changed, or the inbox: while [ready] (``vaultOpen(phase:finishingMove:)``) the inbox is read
    /// (``inboxChanged()``); when not, a dialog closes (``closeForLock()``).
    public func follow(ready: Bool) {
        if ready { inboxChanged() } else { closeForLock() }
    }

    /// The inbox changed, or the vault is open again: after a wipe of this phone (``CanaryManifestInbox/reset()``) the dialog
    /// closes and nothing awaited is shown; a file that could not be read is said (vettid-android's `canary_refused_other`);
    /// then what waits is shown (``present()``).
    public func inboxChanged() {
        closed = false
        if inbox.resets != resets {
            resets = inbox.resets
            wipe()
        }
        if inbox.unreadable != unreadable {
            unreadable = inbox.unreadable
            results.append(.refused(code: nil))
        }
        present()
    }

    /// The vault locked: the dialog closes. A document still asked about is dropped, nothing installed, and a check under
    /// way is not shown. An installation the member already confirmed runs on: its result (installed, or refused) is shown,
    /// with a result that was on screen, once the vault is open again, so it does not end unsaid. (chosen; not in the spec)
    public func closeForLock() {
        closed = true
        pending = nil
        if showingResult, let shown = prompt { results.insert(shown, at: 0) }
        prompt = nil
        showingResult = false
        endCheck()
    }

    deinit { work.cancelAll() }

    /// Takes the document waiting in the inbox, if any: the root of the UI calls it when it appears and whenever the
    /// inbox changes. A newer document replaces the one being asked about; it waits while a result is shown.
    public func receive() {
        guard !closed, !showingResult, let doc = inbox.document else { return }
        inbox.consume()
        pending = nil
        prompt = nil
        generation += 1
        checking = true
        let g = generation
        work.launch { [weak self] in await self?.check(doc, g) }
    }

    private func check(_ doc: [UInt8], _ g: Int) async {
        let p: CanaryManifestPrompt
        do {
            p = .confirm(try await repo.checkCanaryManifest(doc))
        } catch {
            p = .refused(code: (error as? VaultFailure)?.code)
        }
        guard g == generation, !closed else { return }
        checking = false
        if case .confirm = p { pending = doc }
        prompt = p
    }

    /// The member confirmed: verified again and installed (the dialog closes meanwhile).
    public func confirm() {
        guard let doc = pending else { return }
        pending = nil
        prompt = nil
        endCheck()
        let epoch = installEpoch
        work.launch { [weak self] in await self?.install(doc, epoch) }
        present()
    }

    private func install(_ doc: [UInt8], _ epoch: Int) async {
        let p: CanaryManifestPrompt
        do {
            p = .installed(try await repo.installCanaryManifest(doc))
        } catch {
            p = .refused(code: (error as? VaultFailure)?.code)
        }
        guard epoch == installEpoch else { return }
        results.append(p)
        present()
    }

    /// The member closed the dialog: what was shown goes, and what waits comes next.
    public func dismiss() {
        pending = nil
        prompt = nil
        showingResult = false
        endCheck()
        present()
    }

    /// A wipe of this phone: nothing is shown, and nothing awaited (a check's answer, an installation's result).
    private func wipe() {
        pending = nil
        prompt = nil
        showingResult = false
        results = []
        installEpoch += 1
        endCheck()
    }

    /// No answer of a check under way is shown.
    private func endCheck() {
        generation += 1
        checking = false
    }

    /// Shows what waits, while the vault is open and nothing is shown or checked: a result first, else a document from the
    /// inbox.
    private func present() {
        guard !closed, prompt == nil, !checking else { return }
        if results.isEmpty {
            receive()
        } else {
            prompt = results.removeFirst()
            showingResult = true
        }
    }

    /// TEST ONLY: returns once the work started has run.
    func settle() async { await work.settle() }
}
