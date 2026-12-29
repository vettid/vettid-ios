import Foundation
import Observation
import VettIDCrypto
import VettIDVault

/// Messages with connections on this device (VAULT-MESSAGING §10.5, §10.5.2; ANDROID-PLAN §4 Messages, Conversation),
/// over the vault client. The vault keeps the messages; the phone holds the pages it read and what its events brought in
/// memory only, and drops them when the vault is no longer open (as vettid-android: nothing of a message is written to
/// the phone). A conversation is in the vault's order (arrival), never sorted by `sent_at` (the sender's clock), and its
/// pages join by that order (``MessagePages``). Mirrors the message part of vettid-android `SocialManager`.
@MainActor
@Observable
public final class MessagesManager: MessagesRepository {
    /// The loaded messages by connection, oldest first.
    var byConnection: [String: [MessageInfo]] = [:]
    /// Per conversation, where its loaded history stands (§10.5.2); dropped with its messages.
    var paging: [String: MessagePaging] = [:]

    @ObservationIgnored let ops: @MainActor () async throws -> any MessageOps
    /// The calls of a read nobody asked for (at the opening, after an owner check): only over the session already open,
    /// never opening one.
    @ObservationIgnored let quietOps: @MainActor () async throws -> any MessageOps
    @ObservationIgnored private let connections: @MainActor () -> [ConnectionInfo]
    @ObservationIgnored private let refreshConnections: @MainActor () async throws -> Void
    @ObservationIgnored let now: @Sendable () -> Date
    /// Bumped whenever what was read from the open vault is dropped: an answer to a call made before is not taken in
    /// (chosen; not in the spec).
    @ObservationIgnored var generation = 0
    /// Per conversation, bumped when it is forgotten (its connection gone): an answer for it asked for before is not
    /// taken in either (chosen; not in the spec).
    @ObservationIgnored var forgotten: [String: Int] = [:]
    /// Receipts for outgoing messages not here yet (`sync.event{message.receipt}` can overtake the answer to
    /// `message.send`), applied when the message lands; at most ``maxPendingReceipts``, oldest dropped, gone at the lock
    /// (chosen; not in the spec: vettid-android drops them).
    @ObservationIgnored var pendingReceipts: [PendingReceipt] = []
    /// Counts the deletes of each conversation: a page asked for before one is read again, never written.
    @ObservationIgnored var deletes: [String: Int] = [:]
    /// `conversation.changed` (§10.1): the conversations being read again, and of those the ones to read once more.
    @ObservationIgnored var rereading: Set<String> = []
    @ObservationIgnored var rereadAgain: Set<String> = []
    /// Changed while not loaded, or not read again (the read failed): the next load reads all of it.
    @ObservationIgnored var rereadDue: Set<String> = []
    @ObservationIgnored var rereadTasks: [String: Task<Void, Never>] = [:]
    /// Per conversation, the messages a later read put above one already here (``ConversationCut/movedAbove(_:oldest:now:)``),
    /// until they are displayed or gone: not seen until then. Dropped with the messages.
    @ObservationIgnored var above: [String: Set<String>] = [:]
    /// Per conversation, the page that starts with its ``MessagePaging/nextBefore``, as the vault gave it: with no message
    /// between, so that when the first is deleted here the next is the oldest loaded one. Dropped with the messages.
    @ObservationIgnored var oldestPage: [String: [String]] = [:]
    /// A conversation was deleted; of its messages only [kept] are left (their photos in memory go).
    @ObservationIgnored public var conversationDeleted: @MainActor (_ connectionID: String, _ kept: Set<String>) -> Void = { _, _ in }
    /// Messages are gone from a conversation: their feed items are read (kinds, `ref`, connection).
    @ObservationIgnored public var feedRead: @MainActor (_ kinds: Set<String>, _ ref: String?, _ connectionID: String?) -> Void =
        { _, _, _ in }
    /// TEST ONLY: runs between a whole re-read and its guarded write.
    @ObservationIgnored var rereadHook: (@MainActor () async -> Void)?

    struct PendingReceipt: Equatable {
        var connectionID: String
        var messageID: String
        var read: Bool
    }

    /// What an answer is taken in against: the vault opened as it was, and the conversation not forgotten since.
    struct Mark: Equatable {
        var generation: Int
        var conversation: Int
    }

    static let maxPendingReceipts = 32

    func mark(_ connectionID: String) -> Mark { Mark(generation: generation, conversation: forgotten[connectionID] ?? 0) }

    /// Whether an answer asked for at [m] is still taken in for [connectionID].
    func holds(_ m: Mark, _ connectionID: String) -> Bool { m == mark(connectionID) }

    /// Messages asked for per `message.list` page (vettid-android's); the vault also stops at 131,072 bytes (§10.5.2).
    static let pageSize = 100
    static let codeTooLarge = "response_too_large"
    static let codeDropped = "session_dropped"

    /// [ops] the vault's calls, opened when needed; [quietOps] those of the background reads (nil: [ops]); [connections]
    /// the connections as last read (the conversations are theirs) and [refreshConnections] reads them again.
    public init(
        ops: @escaping @MainActor () async throws -> any MessageOps,
        quietOps: (@MainActor () async throws -> any MessageOps)? = nil,
        connections: @escaping @MainActor () -> [ConnectionInfo],
        refreshConnections: @escaping @MainActor () async throws -> Void = {},
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.ops = ops
        self.quietOps = quietOps ?? ops
        self.connections = connections
        self.refreshConnections = refreshConnections
        self.now = now
    }

    public var conversations: [ConversationSummary] { ConversationSummary.of(connections(), byConnection) }

    public func messages(_ connectionID: String) -> [MessageInfo] { byConnection[connectionID] ?? [] }

    public func olderAvailable(_ connectionID: String) -> Bool { paging[connectionID]?.hasOlder == true }

    // MARK: - Lifecycle

    /// The vault is no longer open on this phone (locked, or a lock was asked for), or it is held or due (IOS-PLAN §6.9):
    /// every message is dropped from memory; an unlock, or the end of the hold, reads the conversations again.
    public func forgetOpenVault() {
        generation += 1
        byConnection = [:]
        paging = [:]
        forgotten = [:] // every earlier mark is of an older generation
        pendingReceipts = []
        rereadAgain = []
        rereadDue = []
        above = [:]
        oldestPage = [:]
    }

    /// Forgets everything (a wipe, or a deleted vault). Nothing of the messages is on the phone, so it is the same.
    public func clear() { forgetOpenVault() }

    /// The connection is gone (removed, blocked, or removed by the peer): its conversation goes with it.
    public func forgetConversation(_ connectionID: String) {
        forgotten[connectionID, default: 0] += 1
        byConnection[connectionID] = nil
        paging[connectionID] = nil
        above[connectionID] = nil
        oldestPage[connectionID] = nil
        pendingReceipts.removeAll { $0.connectionID == connectionID }
        // Its photos and thumbnails leave memory too, a fetch on its way keeps nothing.
        conversationDeleted(connectionID, [])
    }

    /// The connections whose chats are read: the active ones, then those out of reach (`stale`), so that a chat out of reach
    /// never delays the others. Never a service, a pending or a blocked connection.
    func chatIDs() -> [String] {
        let chats = connections().filter(\.hasChat)
        return (chats.filter { $0.state == .active } + chats.filter { $0.state != .active }).map(\.id)
    }

    /// The newest page of every active connection and every one out of reach, read only over the session already open;
    /// failures are left for the screens to retry.
    func refreshConversationsQuietly() async {
        try? await loadNewest(of: chatIDs(), quietly: true)
    }

    /// How many conversations' newest pages are read at once (chosen; not in the spec: vettid-android reads them one
    /// after the other).
    static let readsAtOnce = 4

    /// The newest page of each of [ids], at most ``readsAtOnce`` at a time. A failed read cancels none of the others, and stops
    /// them only when every chat would meet it (``meetsEveryChat(_:)``, in a read the member asks for: no more reads start, those
    /// under way end). Once every read has ended, the held failure is thrown if there is one, else the first in the list's order
    /// (as vettid-android), unless [quietly]: then failures are left for the screens to retry. A cancellation of the caller starts
    /// no more reads, and is thrown.
    private func loadNewest(of ids: [String], quietly: Bool) async throws {
        var failure: ReadFailure?
        var stopping = false
        let read: @MainActor @Sendable (Int) async -> ReadFailure? = { [self] i in await readNewest(ids[i], i, quietly) }
        await withTaskGroup(of: ReadFailure?.self) { group in
            var next = 0
            while next < min(Self.readsAtOnce, ids.count) {
                let i = next
                group.addTask { await read(i) }
                next += 1
            }
            while let done = await group.next() {
                if let done {
                    // A read cancelled with the caller is no failure of its own.
                    if !(done.error is CancellationError), Self.ranks(done, before: failure) { failure = done }
                    if !quietly, Self.meetsEveryChat(done.error) { stopping = true }
                }
                if Task.isCancelled { stopping = true }
                // A quiet refresh tries every conversation, whatever failed; a read stops the ones not yet started at a failure
                // every chat would meet.
                if next < ids.count, quietly || !stopping {
                    let i = next
                    group.addTask { await read(i) }
                    next += 1
                }
            }
        }
        try Task.checkCancellation()
        if !quietly, let failure { throw failure.error }
    }

    /// Whether the failure of [read] is the one to throw rather than [current]: a held one first (the member's next step is the owner
    /// check), else the first in the list's order.
    private static func ranks(_ read: ReadFailure, before current: ReadFailure?) -> Bool {
        guard let current else { return true }
        let held = isHeld(read.error), heldNow = isHeld(current.error)
        return held != heldNow ? held : read.index < current.index
    }

    private nonisolated static func isHeld(_ error: any Error) -> Bool { (error as? VaultFailure)?.kind == .ownerCheckRequired }

    /// Held, offline, signed out, paused, no answer, or a lock pending: every chat's read would meet it, so the chats out of reach
    /// are not waited for (a read with no answer takes about 90 s). Not `vaultUnavailable`: a vault restarting for its update
    /// fails the first read, and the others may well load (as vettid-android).
    nonisolated static func meetsEveryChat(_ error: any Error) -> Bool {
        guard let f = error as? VaultFailure else { return false }
        if f.code == VaultManager.codeLockPending { return true }
        return [.ownerCheckRequired, .network, .offline, .unauthorized, .servicePaused, .noResponse].contains(f.kind)
    }

    /// Whether every chat (``chatIDs()``) has its newest page loaded: a load error made while one was not no longer describes
    /// the list once it is (as vettid-android's `reloadFailure`).
    public var allChatsLoaded: Bool { chatIDs().allSatisfy { paging[$0] != nil } }

    /// A read of the newest page of one conversation that ended in [error].
    private struct ReadFailure: Sendable {
        var index: Int
        var error: any Error
    }

    private func readNewest(_ id: String, _ index: Int, _ quietly: Bool) async -> ReadFailure? {
        do {
            try await load(id, quietly: quietly, fresh: false)
            return nil
        } catch {
            // A read cancelled with its group (the transport reports it as `URLError(.cancelled)`) is a cancellation.
            return ReadFailure(index: index, error: Task.isCancelled ? CancellationError() : error)
        }
    }

    /// Runs [body] and turns every failure into a ``VaultFailure`` (a cancellation stays one).
    func guarded<T>(_ body: () async throws -> T) async throws -> T {
        do {
            return try await body()
        } catch {
            throw VaultFailures.map(error)
        }
    }

    // MARK: - MessagesRepository

    public func refreshConversations() async throws {
        if connections().isEmpty { try await refreshConnections() }
        // One run for the active chats and those out of reach, the active ones first: the call returns, and so clears the
        // screen's error, only when every one of them was read, not after the active ones alone.
        try await loadNewest(of: chatIDs(), quietly: false)
    }

    public func load(_ connectionID: String) async throws { try await load(connectionID, quietly: false, fresh: false) }

    /// The newest page (§10.5.2). Older pages the member already scrolled to stay when the new page joins them
    /// (``MessagePages/newest(_:nextBefore:current:paging:known:)``); [fresh] drops them first (a position the vault no longer
    /// holds). A delete that comes while the page is on its way has it asked for again.
    private func load(_ connectionID: String, quietly: Bool, fresh: Bool) async throws {
        let g = mark(connectionID)
        let due = rereadDue.remove(connectionID) != nil
        do {
            while try await loadPage(connectionID, quietly: quietly, fresh: fresh, g) == false {}
        } catch {
            if due, holds(g, connectionID) { rereadDue.insert(connectionID) }
            throw error
        }
        // Changed before this load (the older pages held are from before it) or during it.
        let again = holds(g, connectionID)
            && (rereadDue.remove(connectionID) != nil || due && paging[connectionID]?.olderLoaded == true)
        if again { onConversationChanged(connectionID) }
    }

    /// False when the conversation was deleted while the page was on its way: nothing was written.
    private func loadPage(_ connectionID: String, quietly: Bool, fresh: Bool, _ g: Mark) async throws -> Bool {
        let known = Set(messages(connectionID).map(\.messageID)), deleted = deletes[connectionID]
        let page = try await guarded { try await pageFitting(quietly ? quietOps : ops, connectionID, before: nil, g) }
        guard holds(g, connectionID) else { return true }
        if deletes[connectionID] != deleted { return false }
        // Merged here, where nothing else writes: a receipt or a message that came meanwhile is not lost.
        let list = page.messages.map(MessageInfo.of)
        let start = fresh ? MessagePaging() : paging[connectionID] ?? MessagePaging()
        let merged = MessagePages.newest(list, nextBefore: page.nextBefore, current: messages(connectionID), paging: start, known: known)
        write(connectionID, merged, list, later: paging[connectionID] != nil)
        // Messages deleted on another device are gone from the list: their photos and thumbnails leave memory, the others stay.
        let kept = Set(merged.messages.map(\.messageID))
        if !known.isSubset(of: kept) { conversationDeleted(connectionID, kept) }
        return true
    }

    /// The next older page, before the oldest loaded one (§10.5.2). A position the vault no longer holds (`not_found`: the
    /// message was deleted meanwhile, on another device) starts again from the newest page.
    public func loadOlder(_ connectionID: String) async throws {
        guard let before = paging[connectionID]?.nextBefore else { return }
        let g = mark(connectionID)
        let page: MessagePage
        do {
            page = try await guarded { try await pageFitting(ops, connectionID, before: before, g) }
        } catch let f as VaultFailure where f.kind == .notFound {
            guard holds(g, connectionID) else { return }
            return try await load(connectionID, quietly: false, fresh: true)
        }
        // A reload may have replaced the position meanwhile: then this page is not the next one.
        guard holds(g, connectionID), paging[connectionID]?.nextBefore == before else { return }
        let list = page.messages.map(MessageInfo.of)
        let merged = MessagePages.older(list, nextBefore: page.nextBefore, current: messages(connectionID))
        write(connectionID, merged, list, later: false)
    }

    /// A page asked for with ``pageSize`` messages and, when the answer could not be sealed (`response_too_large`, §8.1),
    /// asked for again with half as many, down to one: a page of long messages still arrives (as vettid-android). Each try
    /// goes through [opener] again (nothing goes to a vault whose lock is pending), and none once the answer would no
    /// longer be taken in ([g]).
    func pageFitting(
        _ opener: @MainActor () async throws -> any MessageOps, _ connectionID: String, before: String?, _ g: Mark
    ) async throws -> MessagePage {
        var limit = Self.pageSize
        while true {
            guard holds(g, connectionID) else { throw VaultFailure(.other, code: Self.codeDropped) }
            let o = try await opener()
            do {
                return try await o.messagePage(connectionID, limit: limit, before: before)
            } catch let e as VaultOpError where e.code == Self.codeTooLarge && limit > 1 {
                limit /= 2
            }
        }
    }

    public func send(_ connectionID: String, text: String) async throws -> MessageInfo {
        guard MessageLimits.fits(text) else { throw VaultFailure(.limit) }
        let g = mark(connectionID)
        let sent = try await guarded { try await ops().messageSend(connectionID, text: text) }
        let m = MessageInfo(
            connectionID: connectionID, messageID: sent.messageID, outgoing: true, text: text,
            sentAt: ConnectionParser.instant(sent.sentAt) ?? now()
        )
        // The vault tells only the owner's other devices (vettid-vault `send`: `NotifyDevices`): this one adds it here.
        if holds(g, connectionID) { upsert(m) }
        return m
    }

    /// One `message.read` per unread incoming message, in order. One the vault no longer holds (deleted on another device;
    /// `message.delete` sends no event) is dropped here and the others go on (chosen; not in the spec: vettid-android
    /// stops at it). Each read goes through [ops] again (nothing goes to a vault whose lock is pending), and none once the
    /// vault was locked or the conversation forgotten meanwhile: no read receipt is sent then.
    public func markRead(_ connectionID: String, while seeable: @MainActor () -> Bool) async throws {
        let unread = messages(connectionID).filter { !$0.outgoing && !$0.read }
        guard !unread.isEmpty else { return }
        let g = mark(connectionID)
        for m in unread {
            guard holds(g, connectionID), seeable() else { return }
            do {
                try await guarded { try await ops().messageRead(connectionID, messageID: m.messageID) }
                if holds(g, connectionID) { patch(connectionID, m.messageID) { $0.read = true } }
            } catch let f as VaultFailure where f.kind == .notFound {
                if holds(g, connectionID) {
                    byConnection[connectionID]?.removeAll { $0.messageID == m.messageID }
                    // Deleted on another device: its photo and thumbnail leave memory, the others stay.
                    conversationDeleted(connectionID, Set(messages(connectionID).map(\.messageID)))
                }
            }
        }
    }

    /// `message.delete`; a message the vault no longer holds is already deleted (chosen; not in the spec).
    public func delete(_ connectionID: String, messageID: String) async throws {
        // The manager's own task: the chat closing does not end a confirmed delete.
        try await Task { @MainActor in try await self.runDelete(connectionID, messageID: messageID) }.value
    }

    private func runDelete(_ connectionID: String, messageID: String) async throws {
        let g = mark(connectionID)
        do {
            try await guarded { try await ops().messageDelete(connectionID, messageID: messageID) }
        } catch let f as VaultFailure where f.kind == .notFound {}
        guard holds(g, connectionID) else { return }
        deletes[connectionID, default: 0] += 1 // a page asked for before this must not bring it back
        byConnection[connectionID]?.removeAll { $0.messageID == messageID }
        // Its photo and thumbnail leave memory, a fetch on its way keeps nothing; the others stay.
        conversationDeleted(connectionID, Set(messages(connectionID).map(\.messageID)))
        // The oldest loaded one: the next of its page is that now (nothing lies between them but what was deleted here).
        guard let page = oldestPage[connectionID]?.filter({ $0 != messageID }), !page.isEmpty else { return }
        oldestPage[connectionID] = page
        var p = paging[connectionID] ?? MessagePaging()
        p.nextBefore = page[0]
        paging[connectionID] = p
    }

    // MARK: - Events

    /// One event of the vault (§9.1, §10.1, §10.5): `message.new`, and the receipts and reads of `sync.event`.
    public func onEvent(_ m: VaultMessage) {
        switch m.type {
        case "message.new":
            if let msg = Message.of(m.object) { upsert(.of(msg)) }
        case "sync.event":
            onSync(m.object)
        default:
            break
        }
    }

    /// `sync.event{message.receipt}` (the peer's vault stored or read an outgoing message), `{message.read}` (another
    /// device of the owner read an incoming one) and `{message.attachment}` (each change of a photo's state, §10.5.1; the
    /// message itself is unchanged).
    private func onSync(_ b: JsonObject) {
        // (0.101.4 §8.3) Outcomes changed: read this conversation again.
        if VaultJSON.string(b, "kind") == "conversation.changed" {
            if let conn = VaultJSON.string(b, "connection_id") { onConversationChanged(conn) }
            return
        }
        guard let conn = VaultJSON.string(b, "connection_id"), let id = VaultJSON.string(b, "message_id") else { return }
        switch VaultJSON.string(b, "kind") {
        case "message.receipt":
            let read = VaultJSON.string(b, "receipt") == "read"
            let found = patch(conn, id) { m in
                m.delivered = true
                m.read = m.read || read
                m.outcome = nil // a receipt always wins (§8.3)
            }
            if !found { keepReceipt(PendingReceipt(connectionID: conn, messageID: id, read: read)) }
        case "message.read":
            _ = patch(conn, id) { $0.read = true }
        case "message.attachment":
            let state = AttachmentState.of(VaultJSON.string(b, "state")), reason = VaultJSON.string(b, "reason")
            _ = patch(conn, id) { m in
                m.attachment?.state = state
                m.attachment?.reason = reason
            }
        default:
            break
        }
    }

    /// A message this phone sent another way (a photo, ``AttachmentManager``) joins its conversation.
    public func addSent(_ m: MessageInfo) { upsert(m) }

    /// A message joins its conversation: a new one at the end, in the order it reached this phone (the vault's order),
    /// never by `sent_at`; one already there is replaced, keeping the receipts it had.
    func upsert(_ m: MessageInfo) {
        var list = messages(m.connectionID)
        var next = m
        let at = list.firstIndex { $0.messageID == m.messageID }
        if let at {
            // An outcome already read is kept when this copy has none (the answer to a send); a receipt ends it.
            next.outcome = m.outcome ?? list[at].outcome
            next = next.over(list[at])
        }
        if m.outgoing, let p = pendingReceipts.firstIndex(where: { $0.messageID == m.messageID && $0.connectionID == m.connectionID }) {
            next.delivered = true
            next.read = next.read || pendingReceipts[p].read
            next = next.settled()
            pendingReceipts.remove(at: p)
        }
        if let at { list[at] = next } else { list.append(next) }
        byConnection[m.connectionID] = list
    }

    /// A receipt whose message is not here yet; a later one for the same message replaces it.
    private func keepReceipt(_ r: PendingReceipt) {
        var keep = r
        if let i = pendingReceipts.firstIndex(where: { $0.messageID == r.messageID && $0.connectionID == r.connectionID }) {
            keep.read = keep.read || pendingReceipts[i].read
            pendingReceipts.remove(at: i)
        }
        pendingReceipts.append(keep)
        if pendingReceipts.count > Self.maxPendingReceipts { pendingReceipts.removeFirst() }
    }

    /// Changes the message [id] of [conn]; false when it is not here.
    @discardableResult
    private func patch(_ conn: String, _ id: String, _ f: (inout MessageInfo) -> Void) -> Bool {
        guard var list = byConnection[conn], let i = list.firstIndex(where: { $0.messageID == id }) else { return false }
        f(&list[i])
        byConnection[conn] = list
        return true
    }
}
