import Foundation
import Observation
import VettIDData

/// A link the member tapped in a message, waiting for "Open link to <host>?" (VAULT-MESSAGING §10.5 "Links", IOS-PLAN
/// §6.8): the URL ``MessageLinks`` made of it and the host, in its ASCII form, that the question names.
public struct LinkPrompt: Equatable, Sendable {
    public let url: URL
    public let host: String

    public init(url: URL, host: String) {
        self.url = url
        self.host = host
    }

    /// The longest URL the question shows whole.
    public static let shownLength = 300
    /// What is kept of a longer URL's start (at least up to the end of its host) and end.
    static let shownStart = 180
    static let shownEnd = 100

    /// The URL as the question shows it: whole up to ``shownLength`` characters, else its start through the host and
    /// its end around an ellipsis (chosen; not in the spec).
    public var shownURL: String {
        let s = url.absoluteString
        guard s.count > Self.shownLength else { return s }
        let afterScheme = s.index(s.startIndex, offsetBy: min(8, s.count))
        let hostEnd = s[afterScheme...].firstIndex { "/?#".contains($0) } ?? s.endIndex
        let start = max(s.distance(from: s.startIndex, to: hostEnd), Self.shownStart)
        guard start + Self.shownEnd < s.count else { return s }
        return String(s.prefix(start)) + "…" + String(s.suffix(Self.shownEnd))
    }
}

/// Where a confirmed link goes: VettID's own invitation links (an `https` URL whose path is `/connect`, the rule of an
/// opened link, VAULT-MESSAGING §6.4) to the app's accept screen, since iOS hands an app's own Universal Link back to
/// Safari when the app opens it; any other link to the system.
public enum LinkTarget: Equatable, Sendable {
    case open(URL)
    case invite(String)

    /// The longest invitation taken (as for an opened link).
    static let maxInviteLength = 4_096

    public static func of(_ url: URL) -> LinkTarget {
        let s = url.absoluteString
        // A `/connect` URL whose content is no invitation at all stays an ordinary link (chosen; not in the spec).
        guard s.utf8.count <= maxInviteLength, InviteLinks.isConnectURL(s) else { return .open(url) }
        if case .invalid = InviteLinks.parse(s) { return .open(url) }
        return .invite(s)
    }
}

/// A conversation's state. Names, drafts, message text and photos are the members' own: never printed, dumped or
/// mirrored. Mirrors vettid-android `ConversationUiState`.
public struct ConversationState: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public let connectionID: String
    public var connection: ConnectionInfo?
    /// Oldest first (the vault's order).
    public var messages: [MessageInfo] = []
    public var loading = true
    /// What the member is writing; kept while the conversation is open (and under the screens opened over it), in memory
    /// only, as vettid-android keeps it in its view model.
    public var draft = ""
    public var sending = false
    /// The draft is over 16 KiB in UTF-8 (VAULT-MESSAGING §10.5).
    public var tooLong = false
    /// The message the member asked to delete: confirmed first.
    public var deleting: MessageInfo?
    /// "Delete this conversation?" is open: what the member had seen when it opened, all that may go.
    public var deletingAll: SeenConversation?
    /// The conversation is being deleted: not asked for again meanwhile.
    public var deleteRunning = false
    /// The conversation is loaded, and one of its messages was displayed: only then could anything be deleted.
    public var deletable = false
    /// A message the member has to see before the conversation can be deleted: the chat scrolls to it, once.
    public var lookAt: String?
    /// Why the conversation could not be read: said with "Try again", and never "Say hello" in its place.
    public var loadError: FailureKind?
    public var error: FailureKind?
    /// Older messages remain in the vault (§10.5.2): reaching the top loads them.
    public var olderAvailable = false
    public var loadingOlder = false
    /// A tapped link waiting for the member's answer.
    public var link: LinkPrompt?
    /// The vault has photo attachments (VAULT-MESSAGING §10.5.1): the composer offers the photo button.
    public var photosAvailable = false
    /// The app's own camera screen is open (ANDROID-PLAN "Photo attachments", "Take a photo").
    public var capturing = false
    /// Photos picked or taken, prepared in memory, waiting for Send or Cancel.
    public var photoDraft: PhotoDraft?
    /// Changes at every clear of the attachment memory: the bubbles drop their decoded thumbnails.
    public var photoGeneration = 0
    /// The vault answered `forbidden` to a message sent to a service (VAULT-MESSAGING §6.4): "Services can't do that." in
    /// place of the composer, which goes.
    public var serviceForbidden = false
    /// The calls with this connection as the vault's history has them, newest first (kept in memory only while the vault is
    /// known to have calls).
    public var calls: [ConversationCall] = []
    /// Some of the vault's calls did not read: "Some calls couldn't be shown." (in every conversation).
    public var callsNotShown = false
    /// A read of the history failed after an earlier one had answered with call lines: the lines are kept, and "Calls may be out
    /// of date. VettID couldn't check them just now." goes at the end of the list (owner decision, Ground Control #11240 a). The next
    /// read that answers, and a lock, clear it.
    public var callsOutOfDate = false
    /// What the calls say now; ``callShown`` follows it.
    public var callAvailability: ConversationCallAvailability = .unavailable

    public init(connectionID: String) { self.connectionID = connectionID }

    public var active: Bool { connection?.state == .active }

    /// The Call action shows: the connection is an active person (not a service) and the vault's probe said it has calls, with no
    /// call going on. Hidden otherwise (owner decision #10677); vettid-android shows it disabled during a call.
    public var callShown: Bool { active && !noComposer && callAvailability == .ready }

    /// The messages and the calls in one list, oldest first; a call older than the oldest loaded message is left out while
    /// older messages remain.
    public var rows: [ConversationRow] {
        CallEntries.rows(messages, calls, notBefore: olderAvailable ? messages.first?.sentAt : nil)
    }

    /// Nothing can be sent here: the connection is a service (VAULT-MESSAGING §6.4: it has no conversation; the screen
    /// can still be opened from a notification or a link), or the vault refused a message to one.
    public var noComposer: Bool { serviceForbidden || connection?.isService == true }

    /// The menu with "Delete conversation": only while there is something to delete that the member has seen.
    public var canDeleteAll: Bool { deletable && !deleteRunning }

    public var canSend: Bool {
        active && !noComposer && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !sending && !tooLong
    }

    public var description: String {
        "ConversationState(loading: \(loading), messages: \(messages.count), sending: \(sending), tooLong: \(tooLong), "
            + "olderAvailable: \(olderAvailable), photos: \(photoDraft?.photos.count ?? 0), error: \(error.map { "\($0)" } ?? "nil"))"
    }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [:]) }
}

/// A conversation (ANDROID-PLAN §4): the messages with one connection, oldest first; incoming messages are marked read
/// while it is open (the vault sends the read receipts, VAULT-MESSAGING §10.5); older pages on reaching the top
/// (§10.5.2); send, and delete a message on this vault only; a tapped link opens only after the member confirms its host
/// (§10.5 "Links"); photos picked or taken, prepared, sent one after another, retried or cancelled (§10.5.1,
/// ``ConversationViewModel+Photos``). Mirrors vettid-android `ConversationViewModel`.
@MainActor
@Observable
public final class ConversationViewModel {
    public let connectionID: String
    @ObservationIgnored private let messages: any MessagesRepository
    @ObservationIgnored private let connections: any ConnectionsRepository
    /// Photo attachments; nil: none on this screen (no photo button).
    @ObservationIgnored let attachments: (any AttachmentsRepository)?
    /// The app's calls; nil: none on this screen (no Call action, no call lines).
    @ObservationIgnored private let calls: ConversationCalls?
    /// After a call ended its history is read once more, this much later (the vault takes the hang-up in a moment).
    @ObservationIgnored private let historyAgain: Duration
    /// The read of the calls' history now under way: replaced when the availability changes.
    @ObservationIgnored private var historyTask: Task<Void, Never>?
    /// A read of the history has answered since the vault was opened (a lock resets it).
    @ObservationIgnored private var historyRead = false
    @ObservationIgnored let work = Work()
    @ObservationIgnored private let follows = TaskBag()
    /// The photos this conversation holds, reachable from `deinit` (leaving the conversation is a Cancel).
    @ObservationIgnored let photoHold = PhotoHold()
    /// The pass that reads and prepares picked pictures, or the send loop.
    @ObservationIgnored var photoTask: Task<Void, Never>?
    @ObservationIgnored var photosCancelled = false
    /// The conversation is on screen (not covered by a screen pushed over it) and the app in the foreground.
    @ObservationIgnored private var shown = false
    @ObservationIgnored private var foreground = true
    /// A `markRead` is under way; [markAgain]: unread messages changed meanwhile.
    @ObservationIgnored private var marking = false
    @ObservationIgnored private var markAgain = false
    /// The rows the chat has displayed since it opened, by key (a message's is its id): what comes after the last message of them
    /// was never seen.
    private var displayedKeys: Set<String> = []
    /// The rows last laid out while the chat could not be seen.
    @ObservationIgnored private var displayedWhileHidden: [String]?
    /// Rows reported while the chat could be seen, counted once the update that laid them out is over.
    @ObservationIgnored private var staged: [String] = []
    @ObservationIgnored private var stagedTask: Task<Void, Never>?
    /// The app lock, the owner check or a full cover is over the app (the screen tells).
    @ObservationIgnored private var appCovered = false
    /// The member's own daily check or the call window is over the app.
    @ObservationIgnored private var overlaid = false
    /// Whether the app lock covers the app, read live: the lock can come in the update that brings the app to the front, a
    /// view update before the screen tells (``setCovered(_:overlaid:)``).
    @ObservationIgnored private let isLocked: @MainActor () -> Bool
    /// The system's photo picker is open over the chat (it runs outside the app and does not tell the screen it is covered).
    @ObservationIgnored private var picking = false
    var local: ConversationState {
        // The camera, the prepared photos or a call going on are covers: when one goes, what came meanwhile is counted. Only a
        // change of those asks for a mark (a keystroke or a history read does not retry a failed one).
        didSet {
            reportHeldDisplayed()
            let now = local
            if oldValue.capturing != now.capturing || (oldValue.photoDraft == nil) != (now.photoDraft == nil)
                || oldValue.callAvailability != now.callAvailability { markRead() }
        }
    }

    /// [attachments]: the photos of the conversation (VAULT-MESSAGING §10.5.1); nil offers none.
    public init(
        connectionID: String, messages: any MessagesRepository, connections: any ConnectionsRepository,
        attachments: (any AttachmentsRepository)? = nil, calls: ConversationCalls? = nil, historyAgain: Duration = .seconds(2),
        isLocked: @escaping @MainActor () -> Bool = { false }
    ) {
        self.isLocked = isLocked
        self.connectionID = connectionID
        self.calls = calls
        self.historyAgain = historyAgain
        self.messages = messages
        self.connections = connections
        self.attachments = attachments
        local = ConversationState(connectionID: connectionID)
        load()
        // Read while shown: every new incoming message is marked read (best effort; a failure is left for the next arrival
        // or the next showing).
        follows.add(follow(self, read: { $0.unreadIDs }, apply: { $0.onUnread($1) }))
        // A lock, the hold or due state, a wipe or an unlink (ANDROID-PLAN "Memory only, wiped at lock"): the draft, the
        // pending upload and the thumbnails shown go, and the bubbles read their thumbnails again.
        if calls != nil { follows.add(follow(self, read: { $0.calls?.availability() ?? .unavailable }, apply: { $0.onCalls($1) })) }
        if attachments != nil { follows.add(follow(self, read: { $0.attachments?.cleared ?? 0 }, apply: { $0.onCleared($1) })) }
    }

    deinit {
        work.cancelAll()
        follows.cancelAll()
        // Leaving the conversation is a Cancel: an upload not sent is discarded at the vault, the prepared photos wiped.
        photoHold.release(attachments)
    }

    public var state: ConversationState {
        var s = local
        s.photosAvailable = attachments?.available ?? false
        s.messages = messages.messages(connectionID)
        s.connection = connections.connections.first { $0.id == connectionID } ?? local.connection
        s.olderAvailable = messages.olderAvailable(connectionID)
        s.deletable = messages.isLoaded(connectionID) && s.messages.contains { displayedKeys.contains($0.messageID) }
        return s
    }

    /// The calls' availability changed. Read when the vault is known to have calls, and again after each call (the availability
    /// goes from "in a call" back to "ready"); a read in progress is dropped (as vettid-android's `collectLatest`).
    private func onCalls(_ a: ConversationCallAvailability) {
        local.callAvailability = a
        historyTask?.cancel()
        historyTask = nil
        guard let calls else { return }
        switch a {
        case .ready:
            let (id, again) = (connectionID, historyAgain)
            // `self` is never held across a suspension: leaving the screen ends the read and the re-read.
            historyTask = work.launch { [weak self] in
                // A read that failed keeps the lines shown (nil), rather than emptying them silently.
                let h = await calls.history(id)
                guard !Task.isCancelled else { return }
                self?.applyHistory(h)
                // Read at the moment a call ends, the vault may not have taken its `call.end` yet: the call would stay going on
                // in the list. Once more, a moment later (not if the availability changed meanwhile).
                do { try await Task.sleep(for: again) } catch { return }
                let later = await calls.history(id)
                guard !Task.isCancelled else { return }
                self?.applyHistory(later)
            }
        case .unavailable:
            // Locked, not asked yet, or a vault without calls: nothing of the vault's history stays in memory. During a call
            // the list stays.
            local.calls = []
            local.callsNotShown = false
            local.callsOutOfDate = false
            historyRead = false
        case .inCall:
            break
        }
    }

    /// A read's answer: the lines and the note, or (nil, the read failed) the lines kept, said to be out of date when there are
    /// lines from a read that answered since the vault was opened (nothing read, or no line kept: nothing to say; as
    /// vettid-android).
    private func applyHistory(_ h: ConversationCallHistory?) {
        guard let h else {
            if historyRead, !local.calls.isEmpty { local.callsOutOfDate = true }
            return
        }
        historyRead = true
        local.calls = h.calls
        local.callsNotShown = h.someNotShown
        local.callsOutOfDate = false
    }

    /// The Call action. Nothing unless it is shown; the call goes through the microphone gate and the machine.
    public func call() {
        guard state.callShown else { return }
        calls?.call(connectionID)
    }

    /// (C4) The Video call action: shown and gated exactly as Call, then the same way through the microphone gate and the machine.
    public func videoCall() {
        guard state.callShown else { return }
        calls?.videoCall?(connectionID)
    }

    /// The incoming messages not read yet.
    private var unreadIDs: [String] { messages.messages(connectionID).filter { !$0.outgoing && !$0.read }.map(\.messageID) }

    private func onUnread(_ ids: [String]) {
        if marking {
            markAgain = true
        } else {
            markRead()
        }
    }

    /// The conversation came on screen or left it (a screen pushed over it, the screen closed). Incoming messages are
    /// marked read only while it is shown and the app is in the foreground (chosen; not in the spec: vettid-android marks
    /// them while its view model lives).
    public func setShown(_ on: Bool) {
        shown = on
        reportHeldDisplayed()
        markRead()
    }

    /// The app lock, the owner check or another full cover is over the app, or not any more.
    public func setCovered(_ on: Bool, overlaid over: Bool = false) {
        appCovered = on
        overlaid = over
        reportHeldDisplayed()
        markRead()
    }

    /// The system's photo picker opened over the chat, or closed.
    public func setPicking(_ on: Bool) {
        picking = on
        reportHeldDisplayed()
        markRead()
    }

    /// Rows can be seen: the screen is shown, the app in the foreground, and nothing covers it (the app lock, the owner check,
    /// the camera, the photo picker, the prepared photos, a call). ``ConversationArrivals`` checks most of these (not the member's own daily check or the call window).
    private var seeable: Bool {
        shown && foreground && !appCovered && !overlaid && !picking && !isLocked()
            && !local.capturing && local.photoDraft == nil && local.callAvailability != .inCall
    }

    /// The app came to the foreground or left it.
    public func setForeground(_ on: Bool) {
        foreground = on
        reportHeldDisplayed()
        markRead()
    }

    /// Marks the unread incoming messages read, one call at a time (as vettid-android's collector): unread messages that
    /// arrive meanwhile are marked after it; a failure waits for the next arrival or showing. Only while the chat can be seen
    /// (``seeable``): a message nobody could see is not "Read" to the sender. When a cover goes, what came meanwhile is marked
    /// then (every change of a cover comes here). Messages scrolled out of view count as read once the chat is seen, as on
    /// vettid-android.
    private func markRead() {
        guard seeable, !unreadIDs.isEmpty else { return }
        // A mark is under way: a cover that went meanwhile may have stopped it, or it may fail; one more after it.
        if marking {
            markAgain = true
            return
        }
        marking = true
        markAgain = false
        let (messages, id) = (messages, connectionID)
        work.launch { [weak self] in
            // A cover that came after the call was decided and before it starts: nothing is marked; the cover going marks.
            guard self?.seeable == true else {
                self?.marking = false
                return
            }
            try? await messages.markRead(id, while: { [weak self] in self?.seeable == true })
            guard let self else { return }
            marking = false
            if markAgain {
                markAgain = false
                markRead()
            }
        }
    }

    private func load() {
        local.loading = true
        local.loadError = nil
        let (messages, connections, id) = (messages, connections, connectionID)
        work.launch { [weak self] in
            do {
                if !connections.connections.contains(where: { $0.id == id }) {
                    let c = try await connections.connection(id)
                    self?.local.connection = c
                }
                try await messages.load(id)
                self?.local.loading = false
            } catch {
                self?.local.loading = false
                self?.local.loadError = failureKind(error)
            }
        }
    }

    /// Reads the conversation again, after its read failed.
    public func retryLoad() {
        guard local.loadError != nil else { return }
        load()
    }

    public func setDraft(_ v: String) {
        local.draft = v
        local.tooLong = v.utf8.count > MessageLimits.maxTextBytes
    }

    /// Sends the draft, trimmed; on success it is cleared, on a failure it stays for another try.
    public func send() {
        var s = local
        s.connection = state.connection
        guard s.canSend else { return }
        let text = s.draft.trimmingCharacters(in: .whitespacesAndNewlines)
        local.sending = true
        local.error = nil
        let (messages, id) = (messages, connectionID)
        work.launch { [weak self] in
            do {
                try await messages.send(id, text: text)
                self?.local.sending = false
                self?.local.draft = ""
                self?.local.tooLong = false
            } catch {
                guard let self else { return }
                local.sending = false
                if Self.serviceForbade(error, state.connection) {
                    local.serviceForbidden = true
                } else {
                    local.error = failureKind(error)
                }
            }
        }
    }

    /// The vault refused something sent to a service (`forbidden`, VAULT-MESSAGING §6.4): the app removes the action.
    static func serviceForbade(_ error: any Error, _ connection: ConnectionInfo?) -> Bool {
        connection?.isService == true && failureKind(error) == .vaultCode("forbidden")
    }

    /// The member reached the top: the next older page (§10.5.2), one at a time. A failure (`response_too_large` among
    /// them) is shown; the list keeps what it has and the next reach of the top tries again.
    public func loadOlder() {
        guard !local.loadingOlder, messages.olderAvailable(connectionID) else { return }
        local.loadingOlder = true
        let (messages, id) = (messages, connectionID)
        work.launch { [weak self] in
            do {
                try await messages.loadOlder(id)
                self?.local.loadingOlder = false
            } catch {
                self?.local.loadingOlder = false
                self?.local.error = failureKind(error)
            }
        }
    }

    /// Asks to delete [m] (nil: never mind).
    public func askDelete(_ m: MessageInfo?) { local.deleting = m }

    public func confirmDelete() {
        guard let m = local.deleting else { return }
        local.deleting = nil
        let (messages, id) = (messages, connectionID)
        work.launch { [weak self] in
            do {
                try await messages.delete(id, messageID: m.messageID)
            } catch {
                self?.local.error = failureKind(error)
            }
        }
    }

    /// The chat displays the rows [keys] now (a message's key is its id; calls and day lines have others).
    /// Rows the chat laid out while it was covered (a photo, a pushed screen) or the app in the background: they count only once
    /// the member can see them again.
    public func onDisplayed(_ keys: some Collection<String>) {
        guard seeable else {
            // The newer layout wins over one staged before the cover came.
            staged = []
            displayedWhileHidden = Array(keys)
            return
        }
        displayedWhileHidden = nil
        // Not yet: a cover that arrives in the same update as the layout (the daily check, the lock) is told after the rows,
        // and rows laid out in that update were not seen. They count once the update is over and nothing covers the chat.
        staged.append(contentsOf: keys)
        guard stagedTask == nil else { return }
        stagedTask = work.launch { [weak self] in
            // One turn: every cover comes straight from observable state read in a view body (`vettIDLocked`, `vettIDCovered`,
            // `vettIDOverlaid`, `vettIDCallScreenShown`), so it reaches this model in the update that brings it. A cover set from
            // an `onChange` would come one update late, and this turn would not be enough.
            await Task.yield()
            self?.countStaged()
        }
    }

    private func countStaged() {
        stagedTask = nil
        let keys = staged
        staged = []
        guard !keys.isEmpty else { return }
        guard seeable else {
            displayedWhileHidden = keys
            return
        }
        if !displayedKeys.isSuperset(of: keys) { displayedKeys.formUnion(keys) }
        messages.displayed(connectionID, ids: keys)
    }

    /// The chat can be seen again: the rows it lays out are on screen now (the layout does not report them again while it is
    /// unchanged).
    private func reportHeldDisplayed() {
        guard seeable, let keys = displayedWhileHidden else { return }
        onDisplayed(keys)
    }

    /// "Delete conversation": what the member has seen up to now is fixed here, before they decide. When a message came in
    /// above what they saw, there is no question yet: the chat says that it changed and goes to that message.
    public func askDeleteAll() {
        guard state.canDeleteAll, let seen = messages.seen(connectionID, shown: displayedKeys) else { return }
        if let notShown = seen.notShown {
            local.error = .conflict
            local.lookAt = notShown
        } else {
            local.deletingAll = seen
        }
    }

    /// The chat has scrolled to ``ConversationState/lookAt``.
    public func onLookedAt(_ id: String) { if local.lookAt == id { local.lookAt = nil } }

    public func cancelDeleteAll() { local.deletingAll = nil }

    public func confirmDeleteAll() {
        guard let seen = local.deletingAll else { return }
        local.deletingAll = nil
        local.deleteRunning = true
        local.error = nil
        let (messages, id) = (messages, connectionID)
        work.launch { [weak self] in
            do {
                try await messages.deleteConversation(seen)
                self?.local.deleteRunning = false
            } catch {
                guard let self else { return }
                let kind = failureKind(error)
                local.deleteRunning = false
                local.error = kind
                local.lookAt = kind == .conflict ? messages.seen(id, shown: displayedKeys)?.notShown : nil
            }
        }
    }

    public func dismissError() { local.error = nil }

    /// A link tapped in a bubble: asked about, by its host, if the link rule makes it tappable; anything else is ignored.
    public func askOpen(_ url: URL) {
        guard let l = MessageLinks.link(url.absoluteString) else { return }
        local.link = LinkPrompt(url: l.url, host: l.host)
    }

    /// The member confirmed: where the link goes, checked once more against the link rule; nil when it fails.
    public func confirmLink() -> LinkTarget? {
        guard let p = local.link else { return nil }
        local.link = nil
        return MessageLinks.link(p.url.absoluteString).map { LinkTarget.of($0.url) }
    }

    public func dismissLink() { local.link = nil }

    /// TEST ONLY: returns once the work started has run.
    func settle() async { await work.settle() }
}
