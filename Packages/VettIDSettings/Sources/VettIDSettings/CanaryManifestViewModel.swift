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
    /// Bumped by every document taken and every dismissal: the answer of an earlier check is not shown.
    @ObservationIgnored private var generation = 0

    /// An installation the member confirmed is under way.
    @ObservationIgnored private var installing = false
    /// The vault locked (``closeForLock()``): nothing is shown until it is open again (``inboxChanged()``).
    @ObservationIgnored private var closed = false
    /// The result of an installation that ended while the vault was locked, shown when it is open again.
    @ObservationIgnored private var held: CanaryManifestPrompt?

    /// The inbox's resets and unreadable files already followed.
    @ObservationIgnored private var resets: Int
    @ObservationIgnored private var unreadable: Int

    public init(inbox: CanaryManifestInbox, repo: any CanaryManifestRepository) {
        self.inbox = inbox
        self.repo = repo
        resets = inbox.resets
        unreadable = inbox.unreadable
    }

    /// The inbox changed: after a wipe of this phone (``CanaryManifestInbox/reset()``) the dialog closes and an answer
    /// still awaited is not shown; a file that could not be read is refused (vettid-android's `canary_refused_other`);
    /// a document waiting is taken (``receive()``).
    public func inboxChanged() {
        closed = false
        if inbox.resets != resets {
            resets = inbox.resets
            dismiss()
        }
        if inbox.unreadable != unreadable {
            unreadable = inbox.unreadable
            dismiss()
            prompt = .refused(code: nil)
        }
        if let h = held {
            held = nil
            prompt = h
        }
        receive()
    }

    /// The vault locked: the dialog closes. A document still asked about is dropped, nothing installed, and a check under
    /// way is not shown. An installation the member already confirmed runs on: its result (installed, or refused) is shown
    /// once the vault is open again, so it does not end unsaid. (chosen; not in the spec)
    public func closeForLock() {
        closed = true
        pending = nil
        prompt = nil
        if !installing { generation += 1 }
    }

    deinit { work.cancelAll() }

    /// Takes the document waiting in the inbox, if any: the root of the UI calls it when it appears and whenever the
    /// inbox changes. A newer document replaces the one being asked about.
    public func receive() {
        guard let doc = inbox.document else { return }
        inbox.consume()
        pending = nil
        prompt = nil
        generation += 1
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
        guard g == generation else { return }
        if case .confirm = p { pending = doc }
        prompt = p
    }

    /// The member confirmed: verified again and installed (the dialog closes meanwhile).
    public func confirm() {
        guard let doc = pending else { return }
        pending = nil
        prompt = nil
        generation += 1
        let g = generation
        installing = true
        work.launch { [weak self] in await self?.install(doc, g) }
    }

    private func install(_ doc: [UInt8], _ g: Int) async {
        let p: CanaryManifestPrompt
        do {
            p = .installed(try await repo.installCanaryManifest(doc))
        } catch {
            p = .refused(code: (error as? VaultFailure)?.code)
        }
        installing = false
        guard g == generation else { return }
        if closed { held = p } else { prompt = p }
    }

    /// The member closed the dialog, or this phone was wiped: nothing is shown, and no answer still awaited.
    public func dismiss() {
        pending = nil
        prompt = nil
        held = nil
        generation += 1
    }

    /// TEST ONLY: returns once the work started has run.
    func settle() async { await work.settle() }
}
