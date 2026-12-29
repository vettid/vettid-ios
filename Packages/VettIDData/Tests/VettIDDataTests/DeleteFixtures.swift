import Foundation
import Testing
import VettIDCrypto
@testable import VettIDData
import VettIDDataTesting
@testable import VettIDVault

// The vault's bodies and fixtures are clearer on one line each.
// swiftlint:disable line_length

/// TEST ONLY. A vault that keeps one conversation (c1) in its own order, pages it by three, and deletes up to `through` as
/// vettid-vault does (VAULT-MESSAGING 0.101.4 §7.5), with hooks to change things while a call is on its way.
@MainActor
final class DeleteVault: MessageOps {
    /// The vault's conversation c1, in its order.
    var vault: [Message] = []
    var reads: [String?] = []
    var deletes: [[String]] = []
    /// Run before the vault answers a list or a delete.
    var onRead: @MainActor () async throws -> Void = {}
    var onDelete: @MainActor () async throws -> Void = {}
    /// Run after the vault deleted, before its answer arrives.
    var onDeleted: @MainActor () async throws -> Void = {}
    /// Run after a page was read, before it is handed over (the page is on its way).
    /// Fails a single message's delete.
    var failDelete: VaultFailure?
    var onPage: @MainActor () async -> Void = {}

    static let pageSize = 3

    static func notFound() -> VaultOpError { VaultOpError(type: "message", code: "not_found", detail: "", body: nil) }

    static func msg(_ id: String, outcome: String? = nil, delivered: Bool = false, outgoing: Bool = true) -> Message {
        Message(
            connectionID: "c1", messageID: id, direction: outgoing ? "out" : "in", text: "text \(id)", sentAt: "2026-12-27T12:00:00Z",
            delivered: delivered, read: false, attachment: nil, outcome: outcome
        )
    }

    func store(_ ids: String) { for c in ids { vault.append(Self.msg(String(c))) } }

    var held: String { vault.map(\.messageID).joined() }

    func messagePage(_ connectionID: String, limit: Int?, before: String?) async throws -> MessagePage {
        if vault.isEmpty {
            try await onRead()
            return MessagePage(messages: [], nextBefore: nil) // emptied just now
        }
        reads.append(before)
        try await onRead()
        if vault.isEmpty && before == nil { return MessagePage(messages: [], nextBefore: nil) }
        var end = vault.count
        if let before {
            guard let i = vault.firstIndex(where: { $0.messageID == before }) else { throw Self.notFound() }
            end = i
        }
        let start = max(0, end - Self.pageSize)
        let page = MessagePage(messages: Array(vault[start..<end]), nextBefore: start > 0 ? vault[start].messageID : nil)
        await onPage()
        return page
    }

    func conversationDelete(_ connectionID: String, through: String) async throws {
        deletes.append([connectionID, through])
        try await onDelete()
        guard let at = vault.firstIndex(where: { $0.messageID == through }) else { throw Self.notFound() }
        vault.removeSubrange(0...at)
        try await onDeleted()
    }

    func messageDelete(_ connectionID: String, messageID: String) async throws {
        await Task.yield()
        try Task.checkCancellation() // as a request does
        if let failDelete { throw failDelete }
        guard vault.contains(where: { $0.messageID == messageID }) else { throw Self.notFound() }
        vault.removeAll { $0.messageID == messageID }
    }

    func messageSend(_ connectionID: String, text: String) async throws -> SentMessage { throw VaultFailure(.other) }
    func messageRead(_ connectionID: String, messageID: String) async throws {}
}

/// What the manager told its seams.
@MainActor
final class DeleteBox {
    struct Read { var kinds: Set<String>, ref: String?, connection: String? }
    var feedRead: [Read] = []
    var kept: (id: String, ids: Set<String>)?
}

/// The vault, the manager over it and what it told, for the suites below.
@MainActor
protocol DeletingConversation {
    var vault: DeleteVault { get }
    var manager: MessagesManager { get }
    var box: DeleteBox { get }
}

@MainActor
struct DeleteSetup {
    var vault: DeleteVault
    var manager: MessagesManager
    var box: DeleteBox
}

@MainActor
func deleteSetup() -> DeleteSetup {
    let vault = DeleteVault(), box = DeleteBox()
    let c = ConnectionInfo(id: "c1", name: "Sam", state: .active)
    let manager = MessagesManager(ops: { vault }, quietOps: { vault }, connections: { [c] })
    manager.feedRead = { box.feedRead.append(.init(kinds: $0, ref: $1, connection: $2)) }
    manager.conversationDeleted = { box.kept = ($0, $1) }
    return DeleteSetup(vault: vault, manager: manager, box: box)
}

extension DeletingConversation {
    var m: MessagesManager { manager }
    func store(_ ids: String) { vault.store(ids) }
    func ids() -> String { m.messages("c1").map(\.messageID).joined() }
    func seenAll(_ ids: String) throws -> SeenConversation { try #require(m.seen("c1", shown: Set(ids.map(String.init)))) }
    func vaultIDs() -> String { vault.held }

    func event(_ type: String, _ body: String) {
        m.onEvent(VaultMessage(inner: Inner(id: Ulid.new(), type: type, ts: Date(), body: Array(body.utf8))))
    }

    func arrives(_ id: String) {
        event("message.new", #"{"connection_id":"c1","message_id":"\#(id)","direction":"in","text":"t","sent_at":"2026-12-27T12:00:00Z","delivered":false,"read":false}"#)
    }

    func changed(_ c: String = "c1") { event("sync.event", #"{"kind":"conversation.changed","connection_id":"\#(c)"}"#) }

    func failsWith(_ kind: FailureKind, _ body: () async throws -> Void) async {
        do {
            try await body()
            Issue.record("expected \(kind)")
        } catch let f as VaultFailure {
            #expect(f.kind == kind)
        } catch {
            Issue.record("expected \(kind), got \(error)")
        }
    }

}

// swiftlint:enable line_length
