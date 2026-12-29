import Foundation
import VettIDVault

// A whole conversation's delete, what the member has seen, and `conversation.changed` (VAULT-MESSAGING 0.101.4 §7.5, §8.3,
// §10.1). Mirrors the same part of vettid-android `SocialManager`.
extension MessagesManager {
    /// A conversation after a read, [page] being what the vault gave. [later]: not its first load nor an older page, so that
    /// what it puts above a message already here was missed, and is not seen until it is displayed.
    func write(_ connectionID: String, _ merged: PagedMessages, _ page: [MessageInfo], later: Bool) {
        let now = merged.messages.map(\.messageID)
        let oldest = paging[connectionID]?.nextBefore
        let moved = later ? ConversationCut.movedAbove(messages(connectionID).map(\.messageID), oldest: oldest, now: now) : []
        above[connectionID] = (above[connectionID] ?? []).intersection(now).union(moved)
        let next = merged.paging.nextBefore
        if next == nil || next != oldest { oldestPage[connectionID] = nil }
        if let next, page.first?.messageID == next { oldestPage[connectionID] = page.map(\.messageID) }
        byConnection[connectionID] = merged.messages
        paging[connectionID] = merged.paging
    }

    public func isLoaded(_ connectionID: String) -> Bool { paging[connectionID] != nil }

    public func seen(_ connectionID: String, shown: Set<String>) -> SeenConversation? {
        ConversationCut.seen(
            connectionID, held: messages(connectionID), shown: shown, paging: paging[connectionID], above: above[connectionID] ?? []
        )
    }

    public func displayed(_ connectionID: String, ids: some Collection<String>) {
        guard let marked = above[connectionID] else { return }
        above[connectionID] = marked.subtracting(ids)
    }

    /// A conversation's delete whose `through` is gone reads the list again, once.
    static let deleteTries = 2

    /// Feed kinds whose `ref` is a `message_id` of the conversation (§10.9).
    static let aboutAMessage: Set<String> = [FeedAsks.messageReceived, "message.attachment_failed", "message.attachment_refused"]

    /// The vault's order decides what goes, so it is read first (this phone may hold messages in another order, or miss
    /// some): ``ConversationCut``, which has the rule. `not_found` for `through` means nothing was deleted by this request: it
    /// was deleted meanwhile, by another device or by this very request when its answer was lost and it ran twice. The list
    /// is read once more to tell. When it returns, nothing of what was seen is left in the vault.
    ///
    /// Every ``FailureKind/conflict`` deleted nothing and leaves the chat with the list just read (or being read again, when
    /// no list could be read): once the member has looked at what is new in it, the next try goes through unless it changed
    /// again.
    public func deleteConversation(_ seen: SeenConversation) async throws {
        // The manager's own task: the chat closing (and its view model going) does not end a confirmed delete.
        try await Task { @MainActor in try await self.runDeleteConversation(seen) }.value
    }

    private func runDeleteConversation(_ seen: SeenConversation) async throws {
        let id = seen.connectionID
        if seen.notShown != nil { throw VaultFailure(.conflict) }
        for _ in 0..<Self.deleteTries {
            let g = mark(id), known = Set(messages(id).map(\.messageID))
            do {
                let vault = try await readDown(id, held: seen.seen, oldest: seen.oldestLoaded, g, quietly: false)
                let cut = ConversationCut.through(vault, seen)
                if cut >= 0 {
                    // A lock (or a lock and unlock) during the read: nothing is sent from what the old session read.
                    guard holds(g, id) else { throw VaultFailure(.other, code: Self.codeDropped) }
                    let through = vault.messages[cut].messageID
                    try await guarded { try await ops().conversationDelete(id, through: through) }
                }
                takeOver(id, vault, cut: cut, known: known, g)
                if cut < 0, !wasDone(vault, seen, known: known) { throw VaultFailure(.conflict) }
                return
            } catch let f as VaultFailure where f.kind == .notFound {
                continue
            }
        }
        do {
            let g = mark(id), known = Set(messages(id).map(\.messageID))
            takeOver(id, try await readDown(id, held: seen.seen, oldest: seen.oldestLoaded, g, quietly: false), cut: -1, known: known, g)
        } catch is VaultFailure {
            onConversationChanged(id)
        }
        throw VaultFailure(.conflict)
    }

    /// Reads the conversation from its newest message down to [oldest] (its first message when nil), in the vault's order. A
    /// page past everything [held] ends it too ([oldest] was deleted meanwhile, or more than a page was missed): then
    /// ``ReadDown/nextBefore`` is set and [oldest] is not in it, which a delete does not take for the whole.
    private func readDown(_ id: String, held: Set<String>, oldest: String?, _ g: Mark, quietly: Bool) async throws -> ReadDown {
        var messages: [MessageInfo] = []
        var before: String?
        var met = false
        while true {
            let page = try await guarded { try await pageFitting(quietly ? quietOps : ops, id, before: before, g) }
            let list = page.messages.map(MessageInfo.of)
            messages = list + messages
            let holds = list.contains { held.contains($0.messageID) }
            before = page.nextBefore
            let end = list.contains { $0.messageID == oldest } || met && !holds
            if end || before == nil { return ReadDown(messages: messages, nextBefore: before) }
            met = met || holds
        }
    }

    /// Nothing was left to delete: nothing of what was [seen] is in the vault, and what is there can only have come later (the
    /// conversation was loaded from its first message, or this phone holds it all). Else it may be older ones, never loaded.
    private func wasDone(_ vault: ReadDown, _ seen: SeenConversation, known: Set<String>) -> Bool {
        let ids = vault.messages.map(\.messageID)
        let reachesTheStart = seen.oldestLoaded == nil || vault.nextBefore == nil && ids.allSatisfy(known.contains)
        return !ids.contains { seen.seen.contains($0) } && reachesTheStart
    }

    /// The conversation is now what the vault has: [vault] after [cut] (-1: all of it), then what arrived here since it was
    /// asked for. [known] was held before that: of it only what the vault still has stays, whichever page it came with.
    private func takeOver(_ id: String, _ vault: ReadDown, cut: Int, known: Set<String>, _ g: Mark) {
        guard holds(g, id), paging[id] != nil else { return }
        let left = Array(vault.messages.dropFirst(cut + 1))
        deletes[id, default: 0] += 1
        let held = messages(id)
        let byID = Dictionary(held.map { ($0.messageID, $0) }, uniquingKeysWith: { a, _ in a })
        let inVault = Set(vault.messages.map(\.messageID))
        // What arrives joins at the end, so it is after everything known; an older page read meanwhile is before it.
        let afterKnown = (held.lastIndex { known.contains($0.messageID) }.map { $0 + 1 }) ?? 0
        let arrived = held.dropFirst(afterKnown).filter { !inVault.contains($0.messageID) }
        let next = left.map { $0.over(byID[$0.messageID]) } + arrived
        let kept = Set(next.map(\.messageID))
        // A list that stops above the conversation's start says nothing of those below it.
        let gone: Set<String> = cut < 0 && vault.nextBefore != nil ? [] : known.union(byID.keys).union(inVault).subtracting(kept)
        // After a delete nothing older is left.
        let pg = cut < 0 ? MessagePaging(nextBefore: vault.nextBefore, olderLoaded: true) : MessagePaging()
        write(id, PagedMessages(messages: next, paging: pg), left, later: true)
        conversationDeleted(id, kept)
        // The notifications of the messages that are gone, not those of one that came since.
        for m in gone { feedRead(Self.aboutAMessage, m, id) }
    }

    /// `sync.event{conversation.changed}` (§10.1; 0.101.4 §8.3): every part of the conversation held here is read again, the
    /// older pages too. Off the event handler, one read at a time per conversation; events that come while it runs cost one
    /// more read together. Nothing is read for a conversation that is not loaded: its first load gives it all.
    func onConversationChanged(_ id: String) {
        guard paging[id] != nil else {
            rereadDue.insert(id)
            return
        }
        guard rereading.insert(id).inserted else {
            rereadAgain.insert(id)
            return
        }
        rereadTasks[id] = Task { [weak self] in await self?.rereadConversation(id) }
    }

    private func rereadConversation(_ id: String) async {
        var more = true
        while more {
            let done: Bool
            do {
                done = try await rereadOnce(id)
            } catch {
                rereading.remove(id)
                rereadTasks[id] = nil
                return
            }
            more = rereadAgain.remove(id) != nil || !done
            if !more {
                rereading.remove(id)
                rereadTasks[id] = nil
            }
        }
    }

    /// One read of all that is held; false when it must be done again (a delete or another page came meanwhile).
    private func rereadOnce(_ id: String) async throws -> Bool {
        guard let at = paging[id] else { return true } // locked or removed since
        let g = mark(id), known = Set(messages(id).map(\.messageID)), deleted = deletes[id]
        let read: ReadDown
        do {
            read = try await readDown(id, held: known, oldest: at.nextBefore, g, quietly: true)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // A background read the member did not ask for: not raised. The next load of the conversation reads it all.
            if holds(g, id), paging[id] != nil { rereadDue.insert(id) }
            return true
        }
        await rereadHook?()
        guard holds(g, id), paging[id] != nil else { return true }
        if deletes[id] != deleted || paging[id] != at { return false }
        let merged = MessagePages.whole(read.messages, nextBefore: read.nextBefore, current: messages(id), known: known)
        write(id, merged, read.messages, later: true)
        // Messages deleted on another device are gone from the list: their photos and thumbnails leave memory, the others stay.
        let kept = Set(merged.messages.map(\.messageID))
        if !known.isSubset(of: kept) { conversationDeleted(id, kept) }
        return true
    }

    /// TEST ONLY: returns once the reads of changed conversations have ended.
    func settleRereads() async {
        while let t = rereadTasks.values.first { await t.value }
    }
}
