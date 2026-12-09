#if os(iOS)
import SwiftUI
import UIKit
import VettIDData
import VettIDOnboarding
import VettIDUI

/// The owner-check screen for [mode], driven by an ``OwnerCheckViewModel`` made when it first appears. [onDone] after a
/// passed check; [onCancel] for a voluntary check and the hold-off only (a gated check is never dismissible, §3.6.5).
/// Mirrors vettid-android `OwnerCheckRoute`.
public struct OwnerCheckFlow: View {
    private let mode: OwnerCheckMode
    private let repo: any OwnerCheckRepository
    private let vault: any VaultRepository
    private let onDone: @MainActor () -> Void
    private let onCancel: @MainActor () -> Void
    private let onOut: @MainActor (Bool, OwnerCheckMessage?, Int64) -> Void
    private let onGone: @MainActor () -> Void
    private let carried: OwnerCheckMessage?
    private let carriedWait: WaitDeadline?
    /// Whether VoiceOver is on, for how long the tick is held (``passedTickHold(voiceOver:)``); tests set it.
    private let voiceOver: @MainActor () -> Bool
    /// The model to use instead of one made on appear (tests).
    private let given: OwnerCheckViewModel?
    @State private var model: OwnerCheckViewModel?
    @Environment(\.vettIDColors) private var colors

    public init(
        mode: OwnerCheckMode,
        repo: any OwnerCheckRepository,
        vault: any VaultRepository,
        onDone: @escaping @MainActor () -> Void = {},
        onCancel: @escaping @MainActor () -> Void = {},
        carried: OwnerCheckMessage? = nil,
        carriedWait: WaitDeadline? = nil,
        onOut: @escaping @MainActor (Bool, OwnerCheckMessage?, Int64) -> Void = { _, _, _ in },
        onGone: @escaping @MainActor () -> Void = {}
    ) {
        self.init(
            mode: mode, repo: repo, vault: vault, model: nil, onDone: onDone, onCancel: onCancel, carried: carried,
            carriedWait: carriedWait, onOut: onOut, onGone: onGone
        )
    }

    /// [carried], [carriedWait]: the last answer of an asked check this gated one replaced, and the deadline of its
    /// backoff (``OwnerCheckViewModel/start(_:carried:wait:)``). [onOut]: whether a check is out or its tick shows, as it
    /// changes, with the message and the backoff's seconds when none is out (``OwnerCheckViewModel/onOut``). [onGone]: the
    /// screen went; nothing more is told of it, a check answered after it included.
    init(
        mode: OwnerCheckMode,
        repo: any OwnerCheckRepository,
        vault: any VaultRepository,
        model: OwnerCheckViewModel?,
        onDone: @escaping @MainActor () -> Void = {},
        onCancel: @escaping @MainActor () -> Void = {},
        carried: OwnerCheckMessage? = nil,
        carriedWait: WaitDeadline? = nil,
        onOut: @escaping @MainActor (Bool, OwnerCheckMessage?, Int64) -> Void = { _, _, _ in },
        onGone: @escaping @MainActor () -> Void = {},
        voiceOver: @escaping @MainActor () -> Bool = { UIAccessibility.isVoiceOverRunning }
    ) {
        self.mode = mode
        self.repo = repo
        self.vault = vault
        self.given = model
        self.onDone = onDone
        self.onCancel = onCancel
        self.carried = carried
        self.carriedWait = carriedWait
        self.onOut = onOut
        self.onGone = onGone
        self.voiceOver = voiceOver
    }

    public var body: some View {
        Group {
            if let model {
                OwnerCheckScreen(state: model.state, actions: model, onCancel: {
                    // Not while the member's Lock vault is on its way: the screen stays for what that lock does.
                    guard model.state.cancelAllowed else { return }
                    model.cancel()
                    onCancel()
                })
                .onChange(of: model.state.passed) { _, passed in
                    guard passed else { return }
                    // Nothing of this check stays for the next one.
                    model.cancel()
                    onDone()
                }
                // (IOS-PLAN §4.17) A pass: the success haptic, the tick held 1 s (3 s with VoiceOver), then the screen closes.
                // A tick taken away meanwhile (the vault locked) ends the hold: the task is keyed on it, and closes nothing.
                .task(id: model.state.passedTick) {
                    guard model.state.passedTick else { return }
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                    try? await Task.sleep(for: passedTickHold(voiceOver: voiceOver()))
                    guard !Task.isCancelled, model.state.passedTick else { return }
                    model.tickShown()
                }
                // (ANDROID-PLAN 0.1.124) No longer out once the screen went, and nothing told of it after: a check that
                // comes back later (the vault locked meanwhile, say) leaves no failure for a later gated check.
                .onDisappear {
                    model.onOut = nil
                    onGone()
                }
            } else {
                colors.background.color.ignoresSafeArea()
            }
        }
        .onAppear {
            if let model {
                // Shown again: told again (``onDisappear`` took the wiring).
                wire(model)
                return
            }
            let m = given ?? OwnerCheckViewModel(repo: repo, vault: vault)
            wire(m)
            m.start(mode, carried: carried, wait: carriedWait)
            model = m
        }
    }

    /// (ANDROID-PLAN 0.1.124) A check coming due waits while this one is out, so that no second check goes alongside it and
    /// its tick is not cut short; told in the change that sends it, and with its answer's message and backoff.
    private func wire(_ m: OwnerCheckViewModel) {
        let onOut = onOut
        m.onOut = { [weak m] out in onOut(out, out ? nil : m?.state.message, out ? 0 : m?.state.waitSeconds ?? 0) }
        // Where it stands now (a screen shown again with its check out).
        if m.state.out { onOut(true, nil, 0) }
    }
}
#endif
