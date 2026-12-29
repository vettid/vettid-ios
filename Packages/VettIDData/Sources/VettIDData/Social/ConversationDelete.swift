import Foundation

/// What the member had seen of a conversation when they were asked whether to delete it ("Delete this conversation?"): only
/// this may go, whatever arrives while they decide (VAULT-MESSAGING 0.101.4 §7.5 "Deleting"). Ids only. Mirrors vettid-android
/// `SeenConversation`.
public struct SeenConversation: Equatable, Sendable {
    public let connectionID: String
    /// The messages held then, up to and including the last one the chat had shown (or up to ``notShown``).
    public let seen: Set<String>
    /// The oldest message loaded, when the vault has older ones; nil when the conversation was loaded from its first message.
    public let oldestLoaded: String?
    /// A message that a later read put above one already shown, and that was not displayed since; the first of them. While
    /// there is one nothing is deleted: the member has to look at it first.
    public let notShown: String?

    public init(connectionID: String, seen: Set<String>, oldestLoaded: String?, notShown: String? = nil) {
        self.connectionID = connectionID
        self.seen = seen
        self.oldestLoaded = oldestLoaded
        self.notShown = notShown
    }
}

/// Message ids never reach a log: only the counts.
extension SeenConversation: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String {
        "SeenConversation(seen: \(seen.count), oldestLoaded: \(oldestLoaded != nil), notShown: \(notShown != nil))"
    }

    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [:]) }
}

/// Consecutive messages of one conversation as `message.list` gave them, oldest first, to its newest; [nextBefore]: older
/// ones remain.
struct ReadDown: Equatable {
    var messages: [MessageInfo]
    var nextBefore: String?
}

/// Which messages a whole conversation's delete takes. Mirrors vettid-android `ConversationCut`.
///
/// **The rule.** `through` takes everything before it in the vault's order, so a delete is sent only when each message it
/// takes is known to be one of these two:
///  1. one the member was shown: held on this phone when they were asked, at or before the last one the chat displayed. A
///     chat opens at its end, and what its first load or "load older" puts above the screen counts. What a later read puts
///     above a message already here (one this phone had missed: a re-read, a reload, the list taken over after a refused
///     delete) does not, until it was itself displayed (``movedAbove(_:oldest:now:)``);
///  2. one below the oldest loaded message, where that message is itself in the list just read from the vault. Those are
///     the older ones the "older" row stands for; new messages only ever join at the vault's end, so none is among them.
/// All of what was shown goes, or nothing: when a message that is neither lies before the last one shown, nothing is
/// deleted. When the oldest loaded message is not in the list (deleted meanwhile), nothing tells an older message from one
/// this phone missed: then only (1) counts, and only in a list that reaches the conversation's first message. Where nothing
/// may be deleted, the chat takes over the list just read and the member is asked to look and decide again.
///
/// **Limits.** "Shown" follows the vault's order and the chat is sorted by the senders' clocks: a message that arrived late
/// with an old time is placed further up, perhaps off the screen, and counts as shown once a later one is displayed, like any
/// message above the screen (§7.5: `through` is inclusive in the vault's order). When so many were missed that the list taken
/// over stops above some of them, those are under the "older" row like all older ones, and go by (2).
enum ConversationCut {
    /// What the member saw of [held] (oldest first), having been shown [shown]; nil when nothing was shown, or while the
    /// conversation is not loaded ([paging] nil): nothing tells then what else the vault has.
    static func seen(
        _ connectionID: String, held: [MessageInfo], shown: Set<String>, paging: MessagePaging?, above: Set<String> = []
    ) -> SeenConversation? {
        guard let paging, let last = held.lastIndex(where: { shown.contains($0.messageID) }) else { return nil }
        let upTo = held[...last].map(\.messageID)
        let seen = Array(upTo.prefix { !above.contains($0) || shown.contains($0) })
        return SeenConversation(
            connectionID: connectionID, seen: Set(seen), oldestLoaded: paging.nextBefore,
            notShown: seen.count < upTo.count ? upTo[seen.count] : nil
        )
    }

    /// The messages that a read put above one that was already here: [held] before it, [now] after it (ids, in order). Those
    /// below [oldest], the oldest loaded one before the read, are older ones, not missed.
    static func movedAbove(_ held: [String], oldest: String?, now: [String]) -> Set<String> {
        var place: [String: Int] = [:]
        for (i, id) in held.enumerated() { place[id] = i }
        var above = Set<String>()
        var first = held.count // the first place in [held] of the messages after this one
        for id in now.reversed() {
            let was = place[id]
            if id == oldest { break }
            if first < held.count, was.map({ $0 > first }) ?? true { above.insert(id) }
            if let was { first = min(first, was) }
        }
        return above
    }

    /// The index in [vault]'s messages of the one to delete through, by the rule above; -1 when nothing may be deleted.
    static func through(_ vault: ReadDown, _ s: SeenConversation) -> Int {
        let list = vault.messages
        let oldest = s.oldestLoaded.map { o in list.firstIndex { $0.messageID == o } ?? -1 } ?? -1
        guard let lastSeen = list.lastIndex(where: { s.seen.contains($0.messageID) }) else { return -1 }
        if oldest < 0 && vault.nextBefore != nil { return -1 }
        // An empty range (the oldest loaded one after the last seen) holds nothing that was not seen, as in vettid-android.
        let allSeen = max(oldest, 0) > lastSeen || (max(oldest, 0)...lastSeen).allSatisfy { s.seen.contains(list[$0].messageID) }
        return allSeen ? lastSeen : -1
    }
}
