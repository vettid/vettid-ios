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

    /// Every chat is loaded once each has its newest page, those out of reach included, and no longer after a lock; with no
    /// chat at all, every one is.
    @Test func allChatsLoadedFollowsTheChatsPages() async throws {
        store(["s1", "a1"])
        let m = manager(known())
        #expect(!m.allChatsLoaded)
        try await m.load("a1")
        #expect(!m.allChatsLoaded, "the chat out of reach is not loaded yet")
        await m.refreshConversationsQuietly()
        #expect(m.allChatsLoaded)
        m.forgetOpenVault()
        #expect(!m.allChatsLoaded)
        #expect(manager([]).allChatsLoaded)
    }

    /// An active chat and eight out of reach, every one stored.
    func many() -> [ConnectionInfo] {
        store(["a1"] + (1...8).map { "s\($0)" })
        return [ConnectionInfo(id: "a1", name: "", state: .active)] + (1...8).map { ConnectionInfo(id: "s\($0)", name: "", state: .stale) }
    }

    /// The failures every chat would meet: held, offline, signed out, paused, no answer, a lock pending.
    nonisolated static let everyChat: [VaultFailure] = [
        VaultFailure(.ownerCheckRequired), VaultFailure(.network), VaultFailure(.offline), VaultFailure(.unauthorized),
        VaultFailure(.servicePaused), VaultFailure(.noResponse), VaultFailure(.other, code: VaultManager.codeLockPending),
    ]

    /// A chat out of reach failing as every chat would: the chats out of reach not yet started are not read (each could take
    /// 90 s with no answer), and the failure is thrown. The active chat is taken in.
    @Test(arguments: everyChat) func aFailureEveryChatWouldMeetStopsTheChatsOutOfReach(_ failure: VaultFailure) async throws {
        let m = manager(many())
        ops.failingWith = Dictionary(uniqueKeysWithValues: (1...8).map { ("s\($0)", failure) })
        let thrown = await #expect(throws: VaultFailure.self) { try await m.refreshConversations() }
        #expect(thrown?.kind == failure.kind && thrown?.code == failure.code)
        #expect(ops.calls.count <= 5, "the reads after the failure were not started")
        #expect(m.messages("a1").count == 1)
    }

    /// Any other failure of a chat out of reach (a vault restarting for its update fails the first only) stops nothing: every
    /// chat is read, and the failure is thrown at the end.
    @Test(arguments: [VaultFailure(.vaultUnavailable), VaultFailure(.other)])
    func anOtherFailureOutOfReachStopsNothing(_ failure: VaultFailure) async throws {
        let m = manager(many())
        ops.failingWith = ["s1": failure]
        await #expect(throws: VaultFailure.self) { try await m.refreshConversations() }
        #expect(ops.calls.count == 9)
        #expect((2...8).allSatisfy { m.messages("s\($0)").count == 1 })
    }

    /// A chat out of reach with no answer cancels no active chat still being read: that one is taken in.
    @Test func aFailureEveryChatWouldMeetCancelsNoActiveRead() async throws {
        let m = manager(many())
        ops.listDelay = .milliseconds(150)
        ops.slowLists = ["a1"]
        ops.failingWith = ["s1": VaultFailure(.noResponse)]
        let thrown = await #expect(throws: VaultFailure.self) { try await m.refreshConversations() }
        #expect(thrown?.kind == .noResponse)
        #expect(m.messages("a1").count == 1, "the active chat was read to its end")
    }

    /// An active chat and one out of reach both failing: the active one's failure is thrown.
    @Test func anActiveChatsFailureIsThrownBeforeOneOutOfReach() async throws {
        let m = manager(many())
        ops.failingWith = ["a1": VaultFailure(.other), "s1": VaultFailure(.noResponse)]
        let thrown = await #expect(throws: VaultFailure.self) { try await m.refreshConversations() }
        #expect(thrown?.kind == .other)
    }
}
