#if os(iOS)
import SwiftUI
import UIKit
import VettIDData
import VettIDOnboarding
import VettIDUI

/// The update screen with its view model: "Update available" in Settings → Vault, and the required update over the open
/// vault (owner decision 2026-11-17), where it has no way back ([onBack] nil). Mirrors vettid-android's `releaseUpdateDestination`.
public struct ReleaseUpdateRoute: View {
    private let updates: any ReleaseUpdateRepository
    private let ownerCheck: (any OwnerCheckRepository)?
    private let notes: any ReleaseNotesRepository
    private let onBack: (@MainActor () -> Void)?
    @State private var model: ReleaseUpdateViewModel?

    public init(
        updates: any ReleaseUpdateRepository,
        ownerCheck: (any OwnerCheckRepository)?,
        notes: any ReleaseNotesRepository,
        onBack: (@MainActor () -> Void)?
    ) {
        self.updates = updates
        self.ownerCheck = ownerCheck
        self.notes = notes
        self.onBack = onBack
    }

    public var body: some View {
        ReleaseUpdateContent(
            state: model?.state ?? ReleaseUpdateState(loading: updates.offer == nil, offer: updates.offer),
            onApprove: { pin in model?.approve(pin: pin) ?? false },
            onBack: onBack,
            onTypingStarts: { model?.pinTypingStarted() }
        )
        .onAppear { if model == nil { model = ReleaseUpdateViewModel(updates: updates, ownerCheck: ownerCheck, notes: notes) } }
    }
}

/// A release's end date for display (the unlock screen's format).
func releaseDate(_ d: Date) -> String { d.formatted(date: .abbreviated, time: .omitted) }

/// The update screen for [state] (stateless): the release offered, What's new, its fingerprint, and "Approve and update"
/// with the vault PIN on the in-app keypad (IOS-PLAN §6.5), handed over once. Mirrors vettid-android
/// `ReleaseUpdateContent`.
public struct ReleaseUpdateContent: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.vettIDTimeScale) private var timeScale
    let state: ReleaseUpdateState
    let onApprove: @MainActor (String) -> Bool
    /// None when the update is required: the screen has no way back (owner decision 2026-11-17).
    let onBack: (@MainActor () -> Void)?
    /// The first digit was typed into the empty keypad (``ReleaseUpdateViewModel/pinTypingStarted()``).
    let onTypingStarts: @MainActor () -> Void
    @State private var pin = PinBuffer()

    public init(
        state: ReleaseUpdateState, onApprove: @escaping @MainActor (String) -> Bool, onBack: (@MainActor () -> Void)?,
        onTypingStarts: @escaping @MainActor () -> Void = {}
    ) {
        self.state = state
        self.onApprove = onApprove
        self.onBack = onBack
        self.onTypingStarts = onTypingStarts
    }

    private func approve() {
        guard state.submitAllowed(pinTyped: pin.count) else { return }
        _ = onApprove(pin.take())
    }

    public var body: some View {
        let offer = state.offer
        FormScaffold(
            title: OnboardingStrings.releaseUpdateTitle,
            message: offer.map { OnboardingStrings.releaseUpdateBody(Int($0.target.number)) },
            primaryLabel: offer != nil && !state.noUserGuid ? OnboardingStrings.releaseUpdateApprove : nil,
            primaryEnabled: state.submitAllowed(pinTyped: pin.count),
            busy: state.loading && offer == nil,
            onPrimary: approve,
            onBack: onBack,
            header: { UpdateGlyph() }
        ) {
            VStack(alignment: .leading, spacing: Spacing.m) {
                if let offer {
                    WhatsNew(release: offer.target.number, notes: state.notes, notesURL: offer.target.notes)
                    OfferNotices(offer: offer)
                    if state.checkDue {
                        NoticeCard(
                            .warning, title: OnboardingStrings.releaseUpdateCheckFirstTitle,
                            message: OnboardingStrings.releaseUpdateCheckFirstBody
                        )
                        .accessibilityIdentifier("release_update_check_first")
                    }
                    // VAULT-MESSAGING §11.14.9: no update while a PIN or password change is being decided.
                    if let why = state.changeHold {
                        NoticeCard(
                            .warning, title: OnboardingStrings.releaseUpdateTitle, message: why.message(timeScale: timeScale),
                            announce: .polite
                        )
                            .accessibilityIdentifier("release_update_change_unresolved")
                    }
                    if state.noUserGuid {
                        // §6.7.1: no update could reopen the vault; the unlock screen's words, and no PIN.
                        NoticeCard(.urgent, title: OnboardingStrings.unlockStuckTitle, message: OnboardingStrings.unlockStuckBody)
                            .accessibilityIdentifier("release_update_no_user_guid")
                    } else {
                        PinEntry(label: OnboardingStrings.unlockPinLabel, buffer: pin, identifier: "release_update_pin")
                            .disabled(!state.pinAllowed)
                    }
                } else if state.loading {
                    CheckingLine(label: OnboardingStrings.unlockChecking)
                } else {
                    NoticeCard(
                        .success, title: OnboardingStrings.releaseUpdateNoneTitle, message: OnboardingStrings.releaseUpdateNoneBody
                    )
                    .accessibilityIdentifier("release_update_none")
                }
            }
        }
        .accessibilityIdentifier("release_update")
        .onDisappear { pin.clear() }
        .onChange(of: pin.count) { before, now in
            // VAULT-MESSAGING §11.14.9 step 2: which PIN the vault expects is read as the PIN starts being typed.
            if before == 0, now > 0 { onTypingStarts() }
        }
        .onChange(of: state.pinAllowed) { _, allowed in
            // Digits typed before a hold or the owner check are not kept for after it (a fresh reading then).
            if !allowed { pin.clear() }
        }
        .onChange(of: scenePhase) { _, now in
            // IOS-PLAN §6.3: typed secrets are dropped when the app leaves the foreground, and when the iPhone locks.
            if now == .background { pin.clear() }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in
            pin.clear()
        }
    }
}

/// The update's icon over its screens (vettid-android `SystemUpdate`).
struct UpdateGlyph: View {
    @Environment(\.vettIDColors) private var colors

    var body: some View {
        VettIDSymbol.systemUpdate.image.font(.system(size: 36)).foregroundStyle(colors.primary).padding(.top, Spacing.l)
            .accessibilityHidden(true)
    }
}

/// A small progress line with its label.
struct CheckingLine: View {
    let label: String

    var body: some View {
        HStack(spacing: Spacing.m) {
            ProgressView().controlSize(.small)
            Text(label).vettIDFont(.bodyMedium)
        }
        .accessibilityElement(children: .combine)
    }
}

/// The release offered (§11.10.3: number, fingerprint; the notes are What's new above) and, for an ending release, its
/// end.
private struct OfferNotices: View {
    @Environment(\.vettIDColors) private var colors
    let offer: ReleaseUpdateOffer

    var body: some View {
        let current = Int(offer.current.number)
        let target = Int(offer.target.number)
        switch offer.kind {
        case .ending:
            NoticeCard(
                .urgent, title: OnboardingStrings.releaseStatusTitle(current, offer.current.status),
                message: offer.endsAt.map { OnboardingStrings.unlockStatusBodyEnds(releaseDate($0)) } ?? OnboardingStrings.unlockStatusBody
            )
            .accessibilityIdentifier("release_update_ending")
        case .ended:
            NoticeCard(
                .urgent, title: OnboardingStrings.releaseStatusTitle(current, offer.current.status),
                message: OnboardingStrings.releaseUpdateEndedBody
            )
            .accessibilityIdentifier("release_update_ending")
        case .available:
            EmptyView()
        }
        NoticeCard(
            .info, title: OnboardingStrings.unlockOfferTitle(target),
            message: OnboardingStrings.unlockOfferBody(current, target, offer.target.fingerprint)
        )
        .accessibilityIdentifier("release_offer")
        Text(OnboardingStrings.releaseUpdateHow).vettIDFont(.bodyMedium).foregroundStyle(colors.onSurfaceVariant)
    }
}
#endif
