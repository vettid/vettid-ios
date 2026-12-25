import Foundation
import Testing
import VettIDCrypto
@testable import VettIDData
import VettIDDataTesting
@testable import VettIDVault

/// The chats of people out of reach (`stale`) at an unlock: read after the active ones, never those of a service, a pending
/// or a blocked connection. Mirrors the load tests of vettid-android `ConversationLoadTest`.
@MainActor
@Suite struct MessagesManagerOutOfReachTests {
    let ops = FakeMessageOps()
    let quiet = FakeMessageOps()

    /// The connections of one unlock: a stale person listed first, an active one, a stale service, a pending and a blocked one.
    func known() -> [ConnectionInfo] {
        var service = ConnectionInfo(id: "svc", name: "", state: .stale)
        service.isService = true
        return [
            ConnectionInfo(id: "s1", name: "", state: .stale), ConnectionInfo(id: "a1", name: "", state: .active), service,
            ConnectionInfo(id: "p", name: "", state: .pending), ConnectionInfo(id: "b", name: "", state: .blocked),
        ]
    }

    func manager(_ connections: [ConnectionInfo]) -> MessagesManager {
        let ops = ops, quiet = quiet
        return MessagesManager(ops: { ops }, quietOps: { quiet }, connections: { connections })
    }

    func store(_ ids: [String]) {
        for id in ids { ops.stored[id] = [FakeMessageOps.message(id, "\(id)-m1")] }
        quiet.stored = ops.stored
    }

    /// At an unlock a chat out of reach is read and listed; no service, pending or blocked connection is read, and the
    /// active ones are read first.
    @Test func aChatOutOfReachIsReadAndListed() async throws {
        store(["s1", "a1", "svc", "p", "b"])
        let m = manager(known())
        try await m.refreshConversations()
        #expect(Set(ops.calls) == ["list:a1:100:", "list:s1:100:"], "no service, pending or blocked one")
        #expect(m.conversations.map(\.id).sorted() == ["a1", "s1"])
        #expect(m.conversations.first { $0.id == "s1" }?.last?.messageID == "s1-m1")
        await m.refreshConversationsQuietly()
        #expect(Set(quiet.calls) == ["list:a1:100:", "list:s1:100:"], "the background refresh reads the same chats")
    }

    /// Someone out of reach with no messages is not listed; with some, they are.
    @Test func aChatOutOfReachIsListedOnlyWithMessages() async throws {
        store(["a1"])
        let m = manager(known())
        try await m.refreshConversations()
        #expect(m.conversations.map(\.id) == ["a1"])
    }

    /// The active chats are read first: the ones out of reach come after them in the reading order, whatever the list's order.
    @Test func theActiveChatsAreStartedBeforeTheOnesOutOfReach() async throws {
        let ids = (1...6).map { "a\($0)" }
        let list = [ConnectionInfo(id: "s1", name: "", state: .stale), ConnectionInfo(id: "s2", name: "", state: .stale)]
            + ids.map { ConnectionInfo(id: $0, name: "", state: .active) }
        let chats = manager(list).chatIDs()
        #expect(chats.ids == ids + ["s1", "s2"] && chats.outOfReachFrom == 6)
        #expect(manager(known()).chatIDs().ids == ["a1", "s1"])
    }

    /// An active service's chat is not read at an unlock either: services are never listed.
    @Test func anActiveServicesChatIsNotRead() async throws {
        var service = ConnectionInfo(id: "svc", name: "", state: .active)
        service.isService = true
        store(["svc", "a1"])
        let m = manager([service, ConnectionInfo(id: "a1", name: "", state: .active)])
        try await m.refreshConversations()
        await m.refreshConversationsQuietly()
        #expect(ops.calls == ["list:a1:100:"] && quiet.calls == ["list:a1:100:"])
    }

    /// A chat out of reach that fails does not cancel an active chat still being read: that one is taken in, and the failure is
    /// thrown once it has.
    @Test func aFailedChatOutOfReachDoesNotCancelAnActiveRead() async throws {
        store(["s1", "a1"])
        let m = manager(known())
        ops.listDelay = .milliseconds(150)
        ops.slowLists = ["a1"]
        ops.failingLists = ["s1"]
        await #expect(throws: (any Error).self) { try await m.refreshConversations() }
        #expect(m.messages("a1").count == 1, "the active chat, not loaded before, was read to its end")
        // While it keeps failing, every read says so: the screen's error stays.
        await #expect(throws: (any Error).self) { try await m.refreshConversations() }
    }

    /// The failure of a read stays: the call that reads the chats does not answer before those out of reach were read too, and
    /// a failure of theirs alone is thrown, so the screen's error is not cleared after the active ones.
    @Test func theFailureStaysUntilTheChatsOutOfReachAreRead() async throws {
        store(["s1", "a1"])
        let m = manager(known())
        ops.listDelay = .milliseconds(150)
        ops.slowLists = ["s1"]
        try await m.refreshConversations()
        #expect(m.messages("s1").count == 1, "returned only once the chat out of reach was read")
        ops.slowLists = []
        ops.listDelay = nil
        ops.failingLists = ["s1"]
        await #expect(throws: (any Error).self) { try await m.refreshConversations() }
        #expect(m.messages("a1").count == 1)
        ops.failingLists = []
        try await m.refreshConversations()
    }
}
