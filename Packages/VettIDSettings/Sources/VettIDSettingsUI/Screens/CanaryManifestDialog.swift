#if os(iOS)
import SwiftUI
import VettIDData
import VettIDSettings
import VettIDUI

public extension View {
    /// The canary manifest dialog for [prompt] (stateless; nil: none): the verified document's serial, key and releases
    /// with "Use it", a refusal, or the installation. Drawn only while [ready] (the vault is open). Mirrors vettid-android
    /// `CanaryManifestDialog`.
    func canaryManifestDialog(
        _ prompt: CanaryManifestPrompt?,
        ready: Bool,
        onConfirm: @escaping @MainActor () -> Void,
        onDismiss: @escaping @MainActor () -> Void
    ) -> some View {
        modifier(CanaryManifestDialog(prompt: prompt, ready: ready, onConfirm: onConfirm, onDismiss: onDismiss))
    }
}

/// The canary manifest dialog: every button says what happens (the view model clears the prompt), so the presentation's
/// own dismissal changes nothing.
struct CanaryManifestDialog: ViewModifier {
    /// The prompt drawn: none while the vault is not open, so the frame in which a lock lands, before the view model is told,
    /// shows no manifest over the lock. The alert's own dismissal animation may still fade over the lock screen for about
    /// 0.2 s; it takes no input.
    let prompt: CanaryManifestPrompt?
    let onConfirm: @MainActor () -> Void
    let onDismiss: @MainActor () -> Void
    /// A cover (the daily owner check, "This phone can't use your vault") hides the alert; the prompt stays and comes back.
    @Environment(\.vettIDCovered) private var covered

    init(
        prompt: CanaryManifestPrompt?, ready: Bool, onConfirm: @escaping @MainActor () -> Void,
        onDismiss: @escaping @MainActor () -> Void
    ) {
        self.prompt = ready ? prompt : nil
        self.onConfirm = onConfirm
        self.onDismiss = onDismiss
    }

    func body(content: Content) -> some View {
        content.alert(
            prompt.map(Self.title) ?? "", isPresented: Binding(get: { prompt != nil && !covered }, set: { _ in }), presenting: prompt
        ) { p in
            switch p {
            case .confirm:
                Button(CanaryStrings.confirm, action: onConfirm).accessibilityIdentifier("canary_confirm")
                Button(SettingsStrings.cancel, role: .cancel, action: onDismiss)
            case .refused, .installed:
                Button(CanaryStrings.ok, action: onDismiss).accessibilityIdentifier("canary_ok")
            }
        } message: { p in
            Text(Self.message(p))
        }
    }

    static func title(_ p: CanaryManifestPrompt) -> String {
        switch p {
        case .confirm: CanaryStrings.confirmTitle
        case .refused: CanaryStrings.refusedTitle
        case .installed: CanaryStrings.installedTitle
        }
    }

    static func message(_ p: CanaryManifestPrompt) -> String {
        switch p {
        case .confirm(let v): CanaryStrings.confirmBody(Int(v.serial), v.keyID, CanaryStrings.releases(v))
        case .refused(let code): CanaryStrings.refused(code)
        case .installed(let v): CanaryStrings.installedBody(Int(v.serial))
        }
    }
}

/// The canary manifest dialog with its view model, over [content] (the root of the UI): a document handed to the app
/// (opened with VettID, or picked in Settings → Attestation) is taken from [inbox] while this view is shown, verified,
/// and installed only on the member's confirmation. Mirrors vettid-android `VettIdApp`'s canary dialog.
public struct CanaryManifestHost<Content: View>: View {
    private let inbox: CanaryManifestInbox
    private let repo: any CanaryManifestRepository
    private let content: Content
    private let ready: Bool
    @State private var model: CanaryManifestViewModel?

    /// [ready]: the vault is open (``CanaryManifestViewModel/vaultOpen(phase:finishingMove:)``). A document handed to the app before that waits in the inbox (and a dialog open at a lock
    /// closes, nothing installed), as an invitation waits: the dialog is never over onboarding or the unlock (chosen; not in
    /// the spec). An installation already confirmed when the vault locks says its result once the vault is open again
    /// (``CanaryManifestViewModel/closeForLock()``).
    public init(
        inbox: CanaryManifestInbox, repo: any CanaryManifestRepository, ready: Bool, @ViewBuilder content: () -> Content
    ) {
        self.inbox = inbox
        self.repo = repo
        self.ready = ready
        self.content = content()
    }

    public var body: some View {
        content
            .canaryManifestDialog(model?.prompt, ready: ready, onConfirm: { model?.confirm() }, onDismiss: { model?.dismiss() })
            .onAppear {
                if model == nil { model = CanaryManifestViewModel(inbox: inbox, repo: repo) }
                follow()
            }
            .onChange(of: ready) { _, _ in follow() }
            .onChange(of: inbox.document) { _, doc in if doc != nil { follow() } }
            // A wipe of this phone: the dialog closes, and nothing it was asking about is installed.
            .onChange(of: inbox.resets) { _, _ in follow() }
            .onChange(of: inbox.unreadable) { _, _ in follow() }
    }

    private func follow() { model?.follow(ready: ready) }
}
#endif
