import Foundation
import Testing
@testable import VettIDData
import VettIDDataTesting
@testable import VettIDVault

/// The chat closing after "Delete" was confirmed ends nothing: the manager runs the delete to its end (VAULT-MESSAGING
/// 0.101.4 §7.5), whether or not anyone still waits for it.
@MainActor
@Suite struct ConversationDeleteLeavingTests: DeletingConversation {
    let vault: DeleteVault
    let manager: MessagesManager
    let box: DeleteBox

    init() {
        let s = deleteSetup()
        (vault, manager, box) = (s.vault, s.manager, s.box)
    }

    final class Flag { var on = false }

    /// The asker is cancelled (its view model went) while [where_] runs; the vault goes on only after.
    func leave(during hook: ReferenceWritableKeyPath<DeleteVault, @MainActor () async throws -> Void>, seen: SeenConversation) async {
        let reached = Flag(), release = Flag()
        vault[keyPath: hook] = {
            reached.on = true
            while !release.on { await Task.yield() }
            try Task.checkCancellation() // as a request does
        }
        let asker = Task { try await self.m.deleteConversation(seen) }
        while !reached.on { await Task.yield() }
        asker.cancel()
        release.on = true
        _ = try? await asker.value
        // The manager's own task finishes; wait for the state it leaves.
        for _ in 0..<2_000 where !(vault.vault.isEmpty && box.kept != nil) { await Task.yield() }
    }

    func expectDeleted() {
        #expect(vault.vault.isEmpty)
        #expect(ids() == "")
        #expect(box.kept?.id == "c1" && box.kept?.ids == [], "the photos in memory are dropped")
        #expect(m.conversations.first?.last == nil)
    }

    @Test func leavingDuringTheReadFinishesTheDelete() async throws {
        store("abc")
        try await m.load("c1")
        let seen = try seenAll("abc")
        await leave(during: \.onRead, seen: seen)
        expectDeleted()
    }

    @Test func leavingAfterTheSendFinishesTheDelete() async throws {
        store("abc")
        try await m.load("c1")
        let seen = try seenAll("abc")
        await leave(during: \.onDeleted, seen: seen)
        expectDeleted()
    }

    /// A lock still stops it before the send.
    @Test func aLockAfterLeavingStillStopsItBeforeTheSend() async throws {
        store("abc")
        try await m.load("c1")
        let seen = try seenAll("abc")
        let reached = Flag(), release = Flag()
        vault.onRead = {
            reached.on = true
            while !release.on { await Task.yield() }
        }
        let asker = Task { try await self.m.deleteConversation(seen) }
        while !reached.on { await Task.yield() }
        asker.cancel()
        m.forgetOpenVault()
        release.on = true
        _ = try? await asker.value
        #expect(vault.deletes.isEmpty && vault.held == "abc")
    }

    @Test func aMessageDeletedAfterLeavingIsDeleted() async throws {
        store("abc")
        try await m.load("c1")
        let gated = m
        let asker = Task { try await gated.delete("c1", messageID: "b") }
        asker.cancel()
        _ = try? await asker.value
        for _ in 0..<2_000 where vault.held.contains("b") { await Task.yield() }
        #expect(vault.held == "ac" && ids() == "ac")
    }

    /// A single message's delete drops its photo from memory (what stays is kept), as a conversation's does.
    @Test func aSingleDeleteDropsItsPhotosFromMemoryKeepingTheOthers() async throws {
        store("abc")
        try await m.load("c1")
        try await m.delete("c1", messageID: "b")
        #expect(box.kept?.id == "c1" && box.kept?.ids == ["a", "c"])
    }

    /// A single delete that failed or was refused keeps the message, and its photo and thumbnail stay in memory.
    @Test func aFailedSingleDeleteKeepsThePhotosInMemory() async throws {
        store("abc")
        try await m.load("c1")
        vault.failDelete = VaultFailure(.noResponse)
        await failsWith(.noResponse) { try await m.delete("c1", messageID: "b") }
        vault.failDelete = VaultFailure(.rejected)
        await failsWith(.rejected) { try await m.delete("c1", messageID: "b") }
        #expect(box.kept == nil && ids() == "abc")
    }
}
