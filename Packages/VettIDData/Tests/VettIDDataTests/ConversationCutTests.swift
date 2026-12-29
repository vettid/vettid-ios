import Foundation
import Testing
@testable import VettIDData

/// VAULT-MESSAGING 0.101.4 §7.5 "Deleting": which message a conversation's delete names as `through`. Mirrors vettid-android
/// `ConversationCutTest`.
@Suite struct ConversationCutTests {
    func list(_ ids: String) -> [MessageInfo] {
        ids.map {
            MessageInfo(connectionID: "c1", messageID: String($0), outgoing: false, text: "t", sentAt: Date(timeIntervalSince1970: 0))
        }
    }

    func seen(_ held: String, _ shown: String, nextBefore: String? = nil) -> SeenConversation? {
        ConversationCut.seen("c1", held: list(held), shown: Set(shown.map(String.init)), paging: MessagePaging(nextBefore: nextBefore))
    }

    /// The messages of [vault] that would go; [more]: the list read stops above the conversation's first message.
    func gone(_ vault: String, _ s: SeenConversation?, more: Bool = false) throws -> String {
        let read = ReadDown(messages: list(vault), nextBefore: more ? String(vault.prefix(1)) : nil)
        return String(vault.prefix(ConversationCut.through(read, try #require(s)) + 1))
    }

    @Test func upToTheLastMessageShown() throws {
        #expect(try gone("abc", seen("abc", "abc")) == "abc")
        #expect(try gone("abc", seen("abc", "c")) == "abc", "those above the screen too")
        #expect(try gone("abc", seen("abc", "ab")) == "ab", "held but not shown yet")
        #expect(try gone("abcde", seen("abc", "bc")) == "abc", "came since")
        #expect(seen("abc", "") == nil, "nothing shown")
        #expect(seen("abc", "xy") == nil, "rows that are no messages")
    }

    @Test func olderMessagesNeverLoadedGoToo() throws {
        #expect(try gone("12abc", seen("abc", "c", nextBefore: "a")) == "12abc")
        #expect(try gone("12abcd", seen("abc", "c", nextBefore: "a")) == "12abc")
        #expect(try gone("abc", seen("abc", "c", nextBefore: "a"), more: true) == "abc", "and those below what was read")
    }

    /// Without the oldest loaded message, an older one and one this phone missed look the same: only what was shown may go.
    @Test func withoutTheOldestLoadedMessageOnlyWhatWasShownGoes() throws {
        let s = seen("abcd", "d", nextBefore: "a")
        #expect(try gone("12bcd", s) == "", "a was deleted elsewhere: 1 and 2 are older, or missed")
        #expect(try gone("ud", s) == "", "u was missed, a to c are deleted")
        #expect(try gone("bcd", s) == "bcd", "nothing else is there")
        #expect(try gone("bcd", s, more: true) == "", "b to d are shown, and what is below them is not known")
        #expect(try gone("bcd", seen("abcd", "d"), more: true) == "", "the same loaded from the first message")
    }

    /// Before the first load nothing tells what else the vault has.
    @Test func nothingIsSeenOfAConversationNotLoaded() {
        #expect(ConversationCut.seen("c1", held: list("d"), shown: ["d"], paging: nil) == nil)
    }

    /// The vault's order counts, not the order this phone received them in.
    @Test func theVaultsOrderDecides() throws {
        #expect(try gone("abc", seen("acb", "acb")) == "abc", "here c came before b")
        #expect(try gone("abcd", seen("acb", "acb")) == "abc")
    }

    /// The vault stored a message before the last one seen, and this phone had not shown it: all or nothing.
    @Test func aMessageNotSeenAmongThoseSeenStopsTheDelete() throws {
        #expect(try gone("axb", seen("ab", "ab")) == "", "a would go and b stay: nothing goes")
        #expect(try gone("12axb", seen("ab", "ab", nextBefore: "a")) == "")
        #expect(try gone("xab", seen("ab", "ab")) == "", "it is before all: nothing goes")
    }

    @Test func nothingSeenIsLeftNothingGoes() throws {
        #expect(try gone("xy", seen("ab", "ab")) == "")
        #expect(try gone("", seen("ab", "ab")) == "")
        #expect(try gone("ax", seen("ab", "ab")) == "a", "the last one seen is gone, the others go")
    }

    /// What a later read put above a message already here is not seen until it was displayed; what is before it is.
    @Test func aMessagePutAboveIsNotSeenUntilDisplayed() throws {
        func seen(_ shown: String) throws -> SeenConversation {
            try #require(ConversationCut.seen(
                "c1", held: list("abuvd"), shown: Set(shown.map(String.init)), paging: MessagePaging(), above: ["u", "v"]
            ))
        }
        #expect(try seen("abd").notShown == "u")
        #expect(try seen("abd").seen == ["a", "b"])
        #expect(try seen("abdu").notShown == "v")
        #expect(try seen("abduv").notShown == nil)
        #expect(try seen("abduv").seen.count == 5)
        #expect(try seen("ab").notShown == nil, "nothing after it is shown")
    }

    @Test func whatAReadPutAbove() {
        func moved(_ held: String, _ now: String, oldest: String? = nil) -> String {
            // Sorted: the set has no order of its own, and the Kotlin run printed them in the order found.
            ConversationCut.movedAbove(held.map(String.init), oldest: oldest, now: now.map(String.init)).sorted().joined()
        }
        #expect(moved("abd", "abuvd") == "uv")
        #expect(moved("abd", "abdu") == "", "at the end")
        #expect(moved("abdu", "abud") == "u", "moved from the end to above d")
        #expect(moved("abd", "12abd", oldest: "a") == "", "older than the oldest loaded one")
        #expect(moved("abd", "12abud", oldest: "a") == "u")
        #expect(moved("abd", "12bd", oldest: "a") == "12", "a is gone: 1 and 2 may have been missed")
        #expect(moved("", "ab") == "")
        #expect(moved("abc", "bc") == "")
    }
}
