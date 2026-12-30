#if os(iOS)
import SwiftUI
import VettIDData
import VettIDMessages
import VettIDUI

/// What the conversation screen can ask for. Mirrors vettid-android `ConversationActions`, with the link question's
/// answers.
public struct ConversationActions {
    public var onBack: @MainActor () -> Void = {}
    public var onDraft: @MainActor (String) -> Void = { _ in }
    public var onSend: @MainActor () -> Void = {}
    /// Asks to delete a message (nil: never mind).
    public var onAskDelete: @MainActor (MessageInfo?) -> Void = { _ in }
    public var onConfirmDelete: @MainActor () -> Void = {}
    /// The rows on the screen now, by key (a message's is its id): what the member has seen of the conversation.
    public var onDisplayed: @MainActor ([String]) -> Void = { _ in }
    /// The app lock, the owner check or a full cover is over the app (true), or not any more.
    public var onCovered: @MainActor (_ covered: Bool, _ overlaid: Bool) -> Void = { _, _ in }
    /// The list has scrolled to ``ConversationState/lookAt``.
    public var onLookedAt: @MainActor (String) -> Void = { _ in }
    /// The menu's "Delete conversation", and the answers to its question.
    public var onDeleteAll: @MainActor () -> Void = {}
    public var onConfirmDeleteAll: @MainActor () -> Void = {}
    public var onCancelDeleteAll: @MainActor () -> Void = {}
    public var onDismissError: @MainActor () -> Void = {}
    /// Reads the conversation again, after its read failed.
    public var onRetry: @MainActor () -> Void = {}
    /// The connection's page.
    public var onDetails: @MainActor () -> Void = {}
    /// The list reached its top while older messages remain (VAULT-MESSAGING §10.5.2).
    public var onLoadOlder: @MainActor () -> Void = {}
    /// A link tapped in a bubble.
    public var onLink: @MainActor (URL) -> Void = { _ in }
    /// "Open": the route hands the re-checked URL to the system, or an invitation to the accept screen.
    public var onConfirmLink: @MainActor () -> Void = {}
    public var onDismissLink: @MainActor () -> Void = {}
    /// The photos (VAULT-MESSAGING §10.5.1): the button, the camera, the draft, the bubbles and the viewer.
    public var photos = PhotoActions()
    /// The Call action; nil: the screen has none (the state's ``ConversationState/callShown`` decides when it shows).
    public var onCall: (@MainActor () -> Void)?
    /// (C4) The Video call action, shown beside Call on the same terms; nil: the screen has none.
    public var onVideoCall: (@MainActor () -> Void)?

    public init() {}
}

/// A conversation (ANDROID-PLAN §4): the connection's name, the bubbles by day with their delivery state, older messages
/// on reaching the top, a failure notice, and the reply field at the bottom (a sentence instead while the connection is
/// not active). A long press on a bubble offers the delete, confirmed first; a link asks "Open link to <host>?" first.
/// Photos: the composer's photo button, the camera and the prepared photos over the conversation, the photo bubbles.
/// Mirrors vettid-android `ConversationScreen`.
public struct ConversationScreen: View {
    @Environment(\.vettIDCovered) private var covered
    @Environment(\.vettIDLocked) private var locked
    @Environment(\.vettIDOverlaid) private var overlaid
    @Environment(\.vettIDCallScreenShown) private var callScreen
    @Environment(\.vettIDMoveHold) private var moveHold
    let state: ConversationState
    let actions: ConversationActions

    public init(state: ConversationState, actions: ConversationActions) {
        self.state = state
        self.actions = actions
    }

    /// The connection's name, cleaned and bidi-isolated (VAULT-MESSAGING §10.8; mirrors vettid-android #220): the title and
    /// every sentence take it as it is.
    var name: String { AccountNames.isolateOrNull(state.connection?.displayName) ?? MessagesStrings.nameNotShared }

    var isolated: String { name }

    public var body: some View {
        form.holdsInput(!state.draft.isEmpty || state.photoDraft != nil)
    }

    private var form: some View {
        DetailScaffold(onBack: actions.onBack) {
            VStack(spacing: 0) {
                CenteredTitle(name)
                ConversationBody(state: state, name: isolated, actions: actions)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                // A read that failed with messages or call lines shown: they stay, and the failure is said with "Try again".
                if let error = state.loadError, ConversationBody.failureBelow(state) {
                    ConversationBody.loadFailure(error, actions: actions)
                        .padding(.horizontal, Spacing.gutter).padding(.vertical, Spacing.s)
                }
                if let error = state.error {
                    MessagesError(kind: error, actionLabel: MessagesStrings.ok, announce: .assertive, action: actions.onDismissError)
                        .padding(.horizontal, Spacing.gutter).padding(.vertical, Spacing.s)
                        .accessibilityIdentifier("conversation_error")
                }
                if let held = Composer.heldLine(state, name: isolated) {
                    HeldLine(text: held)
                }
                Composer(state: state, name: isolated, actions: actions)
            }
        } actions: {
            if let onCall = Self.callAction(state, actions) {
                IconButton(.call, label: MessagesStrings.call, action: onCall)
                    .accessibilityIdentifier("conversation_call")
            }
            if let onVideoCall = Self.videoCallAction(state, actions) {
                IconButton(.video, label: MessagesStrings.videoCall, action: onVideoCall)
                    .accessibilityIdentifier("conversation_video_call")
            }
            IconButton(.info, label: MessagesStrings.details(isolated), action: actions.onDetails)
                .accessibilityIdentifier("conversation_details")
            if state.canDeleteAll { ConversationMenu(onDeleteAll: actions.onDeleteAll) }
        }
        .confirmDialog(
            isPresented: Binding(get: { state.deleting != nil }, set: { if !$0 { actions.onAskDelete(nil) } }),
            title: MessagesStrings.deleteTitle,
            message: MessagesStrings.deleteBody(isolated),
            confirmLabel: MessagesStrings.deleteConfirm,
            destructive: true,
            onConfirm: actions.onConfirmDelete
        )
        .confirmDialog(
            isPresented: Binding(get: { state.deletingAll != nil }, set: { if !$0 { actions.onCancelDeleteAll() } }),
            title: MessagesStrings.deleteAllTitle,
            message: MessagesStrings.deleteAllBody(isolated),
            confirmLabel: MessagesStrings.deleteConfirm,
            destructive: true,
            onConfirm: actions.onConfirmDeleteAll
        )
        .confirmDialog(
            isPresented: Binding(get: { state.link != nil }, set: { if !$0 { actions.onDismissLink() } }),
            title: MessagesStrings.openLink(state.link?.host ?? ""),
            message: state.link?.shownURL ?? "",
            confirmLabel: MessagesStrings.openLinkConfirm,
            onConfirm: actions.onConfirmLink
        )
        .fullScreenCover(isPresented: Binding(get: { photoCover && !covered }, set: { if !$0 && !covered { closePhotoCover() } })) {
            if state.capturing {
                PhotoCaptureOverlay(actions: actions.photos)
            } else if let draft = state.photoDraft {
                PhotoDraftOverlay(draft: draft, name: isolated, actions: actions.photos)
            }
        }
        // On the screen, not its body: the body swaps loading, empty and the list, and would lose track of being shown.
        .onChange(of: Covers(app: covered || locked || moveHold, over: overlaid || callScreen), initial: true) { _, now in
            actions.onCovered(now.app, now.over)
        }
        .announcesArrivals(state, name: isolated, covered: photoCover)
        .accessibilityIdentifier("conversation_screen")
    }

    /// The Call action of the top bar: nil (hidden, not disabled) unless the state says it is shown (an active person, the
    /// vault's probe says it has calls, no call going on) and the screen has the action.
    static func callAction(_ state: ConversationState, _ actions: ConversationActions) -> (@MainActor () -> Void)? {
        state.callShown ? actions.onCall : nil
    }

    /// (C4) The Video call action: shown on exactly the terms of Call.
    static func videoCallAction(_ state: ConversationState, _ actions: ConversationActions) -> (@MainActor () -> Void)? {
        state.callShown ? actions.onVideoCall : nil
    }

    /// The camera, or the prepared photos waiting for Send or Cancel.
    var photoCover: Bool { state.capturing || state.photoDraft != nil }

    private func closePhotoCover() {
        if state.capturing {
            actions.photos.onCloseCamera()
        } else if state.photoDraft?.inFlight == false {
            actions.photos.onCancel()
        }
    }
}

/// Loading, "Say hello", or the messages.
struct ConversationBody: View {
    @Environment(\.vettIDColors) private var colors
    let state: ConversationState
    let name: String
    let actions: ConversationActions

    /// What the body shows: a conversation that could not be read is never "Say hello".
    static func phase(_ state: ConversationState) -> ListPhase {
        ListPhase.of(loading: state.loading, empty: state.messages.isEmpty && state.calls.isEmpty, failed: state.loadError != nil)
    }

    /// Whether a failed read is said below the conversation: its messages or call lines are shown (with neither, the body
    /// says it in their place).
    static func failureBelow(_ state: ConversationState) -> Bool { phase(state).failedAbove(failed: state.loadError != nil) }

    /// An empty chat with someone out of reach (the connection is `stale`): it only says there are no messages yet.
    static func emptyOutOfReach(_ state: ConversationState) -> Bool { state.connection?.state == .stale }

    /// Whether a failed read offers "Try again": not when the connection is gone (`not_found`), which reading again cannot
    /// change; "OK" then leaves the conversation.
    static func retries(_ error: FailureKind) -> Bool { error != .notFound }

    /// The conversation could not be read: why, with "Try again", or "OK" for a connection that is gone.
    static func loadFailure(_ error: FailureKind, actions: ConversationActions) -> some View {
        let retry = retries(error)
        return MessagesError(
            kind: error, actionLabel: retry ? MessagesStrings.retry : MessagesStrings.ok, action: retry ? actions.onRetry : actions.onBack
        )
        .accessibilityIdentifier("conversation_load_error")
    }

    var body: some View {
        let phase = Self.phase(state)
        if phase == .loading {
            ProgressView().tint(colors.primary.color).frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityIdentifier("conversation_loading")
        } else if phase == .failed, let error = state.loadError {
            ScrollView { Self.loadFailure(error, actions: actions).padding(Spacing.xl) }
        } else if phase == .empty, Self.emptyOutOfReach(state) {
            // Opened from the page of someone out of reach, to read: no "Say hello", where nothing can be sent.
            Text(MessagesStrings.previewNone)
                .vettIDFont(.bodyMedium)
                .foregroundStyle(colors.onSurfaceVariant)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityIdentifier("conversation_empty_out_of_reach")
        } else if phase == .empty {
            EmptyState(icon: .messages, title: MessagesStrings.conversationEmptyTitle, message: MessagesStrings.conversationEmptyBody(name))
                .accessibilityIdentifier("conversation_empty")
        } else {
            MessageList(state: state, name: name, actions: actions)
        }
    }
}

/// The reply field and Send; for a connection that is not active, why nothing can be sent. A service has no composer and
/// no photo button: "Services can't do that." in their place (VAULT-MESSAGING §6.4), said aloud when a send was refused.
struct Composer: View {
    @Environment(\.vettIDColors) private var colors
    let state: ConversationState
    let name: String
    let actions: ConversationActions

    /// What stands in place of the composer; nil: the composer.
    static func note(_ state: ConversationState, name: String) -> String? {
        if state.noComposer { return ServiceTexts.forbidden }
        if state.connection != nil && !state.active {
            return state.reachLine == .outOfReach ? MessagesStrings.outOfReach(name) : MessagesStrings.inactive(name)
        }
        return nil
    }

    /// The `relay_held` line above the composer, which stays (a connection that is `stale` shows the other line, in place of
    /// the composer). It shows only above a composer on an active connection; other inactive states keep their usual text.
    /// Neither case should occur: a block ends the connection's waiting messages, and a service has no chat.
    static func heldLine(_ state: ConversationState, name: String) -> String? {
        state.reachLine == .held && !state.noComposer && state.active ? MessagesStrings.held(name) : nil
    }

    var body: some View {
        if state.noComposer {
            let text = Text(ServiceTexts.forbidden)
                .vettIDFont(.bodyMedium)
                .foregroundStyle(colors.onSurfaceVariant)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(Spacing.l)
            Group {
                if state.serviceForbidden { text.announcedOnce(ServiceTexts.forbidden, .assertive) } else { text }
            }
            .accessibilityIdentifier("service_forbidden")
        } else if state.connection != nil && !state.active {
            Text(Self.note(state, name: name) ?? "")
                .vettIDFont(.bodyMedium)
                .foregroundStyle(colors.onSurfaceVariant)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(Spacing.l)
                .accessibilityIdentifier("conversation_inactive")
        } else {
            HStack(alignment: .center, spacing: Spacing.s) {
                if state.photosAvailable { PhotoButton(enabled: state.photoDraft == nil, actions: actions.photos) }
                field
                sendButton
            }
            .padding(.leading, state.photosAvailable ? Spacing.xs : Spacing.gutter)
            .padding(.trailing, Spacing.s)
            .padding(.vertical, Spacing.s)
        }
    }

    private var field: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            TextField(
                "", text: Binding(get: { state.draft }, set: { actions.onDraft($0) }),
                prompt: Text(MessagesStrings.replyHint(name)), axis: .vertical
            )
            .lineLimit(1...5)
            .textInputAutocapitalization(.sentences)
            .vettIDFont(.bodyLarge)
            .padding(.horizontal, Spacing.l)
            .padding(.vertical, Spacing.m)
            .frame(minHeight: Spacing.touchTarget)
            .overlay(RoundedRectangle(cornerRadius: VettIDShape.small).stroke(state.tooLong ? colors.error : colors.outline))
            .accessibilityLabel(MessagesStrings.replyHint(name))
            .accessibilityIdentifier("composer")
            if state.tooLong {
                Text(MessagesStrings.tooLong).vettIDFont(.bodySmall).foregroundStyle(colors.error)
                    .accessibilityIdentifier("composer_too_long")
            }
        }
    }

    private var sendButton: some View {
        Button(action: actions.onSend) {
            ZStack {
                if state.sending {
                    ProgressView().tint(colors.onPrimaryContainer.color)
                } else {
                    VettIDSymbol.send.image.scaledIcon(size: 20)
                }
            }
            .foregroundStyle(colors.onPrimaryContainer)
            .frame(width: Spacing.touchTarget, height: Spacing.touchTarget)
            .background(colors.primaryContainer, in: Circle())
            .opacity(state.canSend || state.sending ? 1 : 0.38)
        }
        .buttonStyle(.plain)
        .disabled(!state.canSend)
        .accessibilityLabel(MessagesStrings.send)
        .accessibilityIdentifier("send")
    }
}

/// The `relay_held` line, just above the composer.
struct HeldLine: View {
    @Environment(\.vettIDColors) private var colors
    let text: String

    var body: some View {
        Text(text).vettIDFont(.bodyMedium).foregroundStyle(colors.onSurfaceVariant)
            .multilineTextAlignment(.center).frame(maxWidth: .infinity)
            .padding(.horizontal, Spacing.gutter).padding(.vertical, Spacing.s)
            .accessibilityIdentifier("conversation_relay_held")
    }
}
#endif
