import Foundation
import Testing
import VettIDCrypto
@testable import VettIDData
import VettIDDataTesting
@testable import VettIDVault

/// Each message's outcome and `conversation.changed` (VAULT-MESSAGING 0.101.4 §8.3, §10.1). Mirrors vettid-android
/// `ConversationDeleteTest`.
@MainActor
@Suite struct ConversationChangedTests: DeletingConversation {
    let vault: DeleteVault
    let manager: MessagesManager
    let box: DeleteBox

    init() {
        let s = deleteSetup()
        (vault, manager, box) = (s.vault, s.manager, s.box)
    }

    @Test func aChangeReadsAllThatIsLoadedAgainOlderPagesToo() async throws {
        store("1234abc")
        try await m.load("c1")
        try await m.loadOlder("c1")
        #expect(ids() == "234abc")
        vault.reads.removeAll()
        vault.vault = vault.vault.map { "3b".contains($0.messageID) ? DeleteVault.msg($0.messageID, outcome: "refused") : $0 }
        changed()
        await m.settleRereads()
        #expect(vault.reads == [nil, "a"], "the two pages held, not the one never loaded")
        #expect(ids() == "234abc")
        #expect(m.messages("c1").filter { $0.outcome == .notDelivered }.map(\.messageID) == ["3", "b"])
        #expect(m.olderAvailable("c1"))
        // A receipt ends it at once; the vault's next list agrees.
        event("sync.event", #"{"kind":"message.receipt","connection_id":"c1","message_id":"b","receipt":"delivered"}"#)
        let b = try #require(m.messages("c1").first { $0.messageID == "b" })
        #expect(b.outcome == nil)
        #expect(b.delivered)
    }

    /// A message deleted on another device (the list read again no longer has it): its photo leaves memory, the others stay.
    @Test func aMessageDeletedOnAnotherDeviceDropsItsPhoto() async throws {
        store("abc")
        try await m.load("c1")
        box.kept = nil
        vault.vault = vault.vault.filter { $0.messageID != "b" }
        changed()
        await m.settleRereads()
        #expect(ids() == "ac")
        let kept = try #require(box.kept)
        #expect(kept.0 == "c1" && kept.1 == ["a", "c"])
    }

    /// A list read again that lost nothing drops nothing.
    @Test func aChangeThatDeletedNothingDropsNoPhoto() async throws {
        store("abc")
        try await m.load("c1")
        box.kept = nil
        changed()
        await m.settleRereads()
        #expect(box.kept == nil)
    }

    /// The connection was removed: its photos leave memory with its messages, nothing stays.
    @Test func aRemovedConnectionDropsItsPhotos() async throws {
        store("abc")
        try await m.load("c1")
        box.kept = nil
        m.forgetConversation("c1")
        let kept = try #require(box.kept)
        #expect(kept.0 == "c1" && kept.1.isEmpty)
    }

    @Test func aChangeOfAConversationNotLoadedReadsNothing() async throws {
        store("abc")
        changed()
        changed("c9")
        await m.settleRereads()
        #expect(vault.reads.isEmpty)
        try await m.load("c1")
        await m.settleRereads()
        #expect(vault.reads.count == 1, "its first load is all it needs")
    }

    @Test func aBurstOfChangesCostsAtMostTwoReads() async throws {
        store("abc")
        try await m.load("c1")
        vault.reads.removeAll()
        for _ in 0..<20 { changed() }
        await m.settleRereads()
        #expect(vault.reads.count == 2)
        // One that comes while a read runs is read after it.
        vault.reads.removeAll()
        m.rereadHook = {
            m.rereadHook = nil
            vault.vault[0] = DeleteVault.msg("a", outcome: "not_confirmed")
            for _ in 0..<5 { changed() }
        }
        changed()
        await m.settleRereads()
        #expect(vault.reads.count == 2)
        #expect(m.messages("c1").first?.outcome == .notConfirmed)
    }

    @Test func whatComesWhileAllIsReadAgainIsKept() async throws {
        store("abc")
        try await m.load("c1")
        m.rereadHook = {
            m.rereadHook = nil
            arrives("d")
            event("sync.event", #"{"kind":"message.receipt","connection_id":"c1","message_id":"a","receipt":"read"}"#)
        }
        changed()
        await m.settleRereads()
        #expect(ids() == "abcd")
        #expect(m.messages("c1").first?.read == true)
    }

    @Test func aLockWhileAllIsReadAgainWritesNothing() async throws {
        store("abc")
        try await m.load("c1")
        m.rereadHook = { m.forgetOpenVault() }
        changed()
        await m.settleRereads()
        #expect(ids() == "")
        // The next session's changes are read again.
        m.rereadHook = nil
        try await m.load("c1")
        vault.vault[2] = DeleteVault.msg("c", outcome: "not_delivered")
        changed()
        await m.settleRereads()
        #expect(m.messages("c1").last?.outcome == .notDelivered)
    }

    /// The read after a change failed (held, offline): the next load of the chat reads the older pages too.
    @Test func aChangeThatCouldNotBeReadIsReadAtTheNextLoad() async throws {
        store("123abc")
        try await m.load("c1")
        try await m.loadOlder("c1")
        vault.vault[0] = DeleteVault.msg("1", outcome: "not_delivered")
        vault.onRead = { throw VaultFailure(.ownerCheckRequired) }
        changed()
        await m.settleRereads()
        #expect(m.messages("c1").first?.outcome == nil)
        vault.onRead = {}
        try await m.load("c1")
        await m.settleRereads()
        #expect(ids() == "123abc")
        #expect(m.messages("c1").first?.outcome == .notDelivered)
    }

    /// The answer to a send has no outcome: one already read for the message is not lost.
    @Test func aCopyWithoutAnOutcomeKeepsTheOneHeld() async throws {
        vault.vault.append(DeleteVault.msg("a", outcome: "not_delivered"))
        try await m.load("c1")
        m.addSent(.of(DeleteVault.msg("a")))
        #expect(m.messages("c1").first?.outcome == .notDelivered)
        m.addSent(.of(DeleteVault.msg("a", delivered: true)))
        #expect(m.messages("c1").first?.outcome == nil)
    }
}
