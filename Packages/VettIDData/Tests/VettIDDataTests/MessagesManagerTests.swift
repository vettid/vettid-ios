import Foundation
import Testing
import VettIDCrypto
@testable import VettIDData
import VettIDDataTesting
@testable import VettIDVault

// Event bodies and fixtures stay on one line each.
// swiftlint:disable line_length

/// TEST ONLY. The vault calls of ``MessagesManager``: a conversation per connection, in arrival order, paged as
/// vettid-vault pages it (by count only); every call recorded.
@MainActor
final class FakeMessageOps: MessageOps {
    private let lock = NSLock()
    private var recorded: [String] = []
    private var failures: [String: VaultOpError] = [:]
    private var listing = 0
    private var listingPeak = 0
    /// The calls, in the order they were made (a read may run alongside others).
    var calls: [String] {
        get { lock.withLock { recorded } }
        set { lock.withLock { recorded = newValue } }
    }
    /// An error thrown by the next call of a kind (`send`, `list`, …).
    var errors: [String: VaultOpError] {
        get { lock.withLock { failures } }
        set { lock.withLock { failures = newValue } }
    }
    /// The most `message.list` calls that were under way at once.
    var peakListing: Int { lock.withLock { listingPeak } }
    /// Set: each `message.list` waits this long (a read under way is seen by the others).
    var listDelay: Duration?
    /// The connections whose `message.list` always fails, and (when set) the only ones that wait ``listDelay``.
    var failingLists: Set<String> {
        get { lock.withLock { failing } }
        set { lock.withLock { failing = newValue } }
    }
    var slowLists: Set<String> {
        get { lock.withLock { slow } }
        set { lock.withLock { slow = newValue } }
    }
    /// The connections whose `message.list` always fails with the given failure (checked before ``failingLists``).
    var failingWith: [String: VaultFailure] {
        get { lock.withLock { failingWithBy } }
        set { lock.withLock { failingWithBy = newValue } }
    }
    private var failingWithBy: [String: VaultFailure] = [:]
    private var failing: Set<String> = []
    private var slow: Set<String> = []
    /// A wait cut short by a cancellation fails as the transport does, with `URLError(.cancelled)`.
    var cancelAsURLError = false
    /// The conversations, oldest first.
    var stored: [String: [Message]] = [:]
    /// A page of more messages than this is `response_too_large`.
    var sealable = Int.max
    /// Set: `message.list` waits for it.
    var listGate: TestDeferred<Void>?
    /// Set: `message.send` and `message.read` wait for theirs.
    var sendGate: TestDeferred<Void>?
    var readGate: TestDeferred<Void>?
    private var sent = 0

    private func call(_ name: String) throws {
        try lock.withLock {
            recorded.append(name)
            if let e = failures.removeValue(forKey: String(name.prefix { $0 != ":" })) { throw e }
        }
    }

    static func error(_ type: String, _ code: String) -> VaultOpError { VaultOpError(type: type, code: code, detail: "", body: nil) }

    static func message(_ conn: String, _ id: String, outgoing: Bool = false, text: String = "hi", read: Bool = false) -> Message {
        Message(connectionID: conn, messageID: id, direction: outgoing ? "out" : "in", text: text, sentAt: "2026-10-20T12:00:00.000Z", delivered: false, read: read, attachment: nil)
    }

    func messageSend(_ connectionID: String, text: String) async throws -> SentMessage {
        try call("send:\(connectionID)")
        if let g = sendGate { try await g.value() }
        sent += 1
        return SentMessage(messageID: "s\(sent)", sentAt: "2026-10-20T12:30:00.000Z")
    }

    func messagePage(_ connectionID: String, limit: Int?, before: String?) async throws -> MessagePage {
        try call("list:\(connectionID):\(limit ?? 0):\(before ?? "")")
        lock.withLock {
            listing += 1
            listingPeak = max(listingPeak, listing)
        }
        defer { lock.withLock { listing -= 1 } }
        if let f = failingWith[connectionID] { throw f }
        if failingLists.contains(connectionID) { throw Self.error("message.list", "bad_request") }
        if let d = listDelay, slowLists.isEmpty || slowLists.contains(connectionID) {
            do {
                try await Task.sleep(for: d)
            } catch where cancelAsURLError {
                throw URLError(.cancelled)
            }
        }
        if let g = listGate { try await g.value() }
        let limit = limit ?? 100
        if limit > sealable { throw Self.error("message.list", "response_too_large") }
        let all = stored[connectionID] ?? []
        var end = all.count
        if let before {
            guard let i = all.firstIndex(where: { $0.messageID == before }) else { throw Self.error("message.list", "not_found") }
            end = i
        }
        let start = max(0, end - limit)
        return MessagePage(messages: Array(all[start..<end]), nextBefore: start > 0 ? all[start].messageID : nil)
    }

    func messageRead(_ connectionID: String, messageID: String) async throws {
        try call("read:\(messageID)")
        if let g = readGate { try await g.value() }
    }
    func messageDelete(_ connectionID: String, messageID: String) async throws { try call("delete:\(messageID)") }
    func conversationDelete(_ connectionID: String, through: String) async throws { try call("delete-through:\(through)") }
}

/// The messages manager over its vault calls: sending and its limits, pages and their merging, the events, reads and
/// deletions, the conversations, and the lock's generation guard. Mirrors the message parts of vettid-android
/// `SocialManager`'s behaviour.
@MainActor
@Suite struct MessagesManagerTests {
    let ops = FakeMessageOps()
    let quiet = FakeMessageOps()
    let now = Date(timeIntervalSince1970: 1_791_115_200)

    func manager(connections: [ConnectionInfo] = [ConnectionInfo(id: "c1", name: "", state: .active)]) -> MessagesManager {
        let ops = ops, quiet = quiet, now = now
        return MessagesManager(ops: { ops }, quietOps: { quiet }, connections: { connections }, now: { now })
    }

    func event(_ type: String, _ body: String) -> VaultMessage {
        VaultMessage(inner: Inner(id: Ulid.new(), type: type, ts: now, body: Array(body.utf8)))
    }

    func kind(_ op: () async throws -> some Any) async -> FailureKind? {
        do {
            _ = try await op()
            return nil
        } catch {
            return (error as? VaultFailure)?.kind
        }
    }

    func store(_ conn: String, _ n: Int) {
        ops.stored[conn] = (1...n).map { FakeMessageOps.message(conn, String(format: "m%03d", $0), outgoing: $0 % 3 == 0) }
    }

    /// §10.5: 1 byte to 16 KiB in UTF-8, refused before anything is sent.
    @Test func theTextLimitsAreCheckedBeforeSending() async throws {
        let m = manager()
        #expect(await kind { try await m.send("c1", text: "") } == .limit)
        #expect(await kind { try await m.send("c1", text: String(repeating: "a", count: 16_385)) } == .limit)
        #expect(await kind { try await m.send("c1", text: String(repeating: "é", count: 8_193)) } == .limit, "16,386 bytes")
        #expect(ops.calls.isEmpty)
        try await m.send("c1", text: String(repeating: "é", count: 8_192))
        #expect(ops.calls == ["send:c1"])
        #expect(MessageLimits.fits("a") && !MessageLimits.fits(""))
    }

    /// The vault does not send this device its own message: it joins the conversation from the answer.
    @Test func aSentMessageJoinsItsConversation() async throws {
        let m = manager()
        let sent = try await m.send("c1", text: "hello")
        #expect(sent.outgoing && sent.messageID == "s1" && !sent.delivered && sent.sentAt == FakeDates.date("2026-10-20T12:30:00Z"))
        #expect(m.messages("c1") == [sent])
        ops.errors["send"] = FakeMessageOps.error("message.send", "connection_unavailable")
        #expect(await kind { try await m.send("c1", text: "again") } == .connectionUnavailable)
        #expect(m.messages("c1").count == 1)
    }

    /// §10.5.2: the newest page first, then older ones with `before`, until the start.
    @Test func pagesAreLoadedNewestFirstThenOlder() async throws {
        store("c1", 250)
        let m = manager()
        try await m.load("c1")
        #expect(m.messages("c1").count == 100 && m.messages("c1").last?.messageID == "m250" && m.olderAvailable("c1"))
        try await m.loadOlder("c1")
        try await m.loadOlder("c1")
        #expect(m.messages("c1").map(\.messageID) == (1...250).map { String(format: "m%03d", $0) })
        #expect(!m.olderAvailable("c1"))
        try await m.loadOlder("c1")
        #expect(ops.calls == ["list:c1:100:", "list:c1:100:m151", "list:c1:100:m051"], "nothing older to ask for")
    }

    /// §8.1: a page that cannot be sealed is asked for again with half as many messages, down to one.
    @Test func aPageTooLargeIsAskedForInSmallerPages() async throws {
        store("c1", 30)
        ops.sealable = 12
        let m = manager()
        try await m.load("c1")
        #expect(ops.calls == ["list:c1:100:", "list:c1:50:", "list:c1:25:", "list:c1:12:"])
        #expect(m.messages("c1").count == 12)
        ops.sealable = 0
        #expect(await kind { try await m.load("c1") } == .responseTooLarge)
        #expect(ops.calls.suffix(7) == ["list:c1:100:", "list:c1:50:", "list:c1:25:", "list:c1:12:", "list:c1:6:", "list:c1:3:", "list:c1:1:"])
    }

    /// §10.5.2: a position the vault no longer holds (deleted on another device) starts again from the newest page.
    @Test func aPositionNoLongerHeldStartsAgainFromTheNewest() async throws {
        store("c1", 150)
        let m = manager()
        try await m.load("c1")
        ops.stored["c1"]?.removeAll { $0.messageID == "m051" }
        try await m.loadOlder("c1")
        #expect(ops.calls.suffix(2) == ["list:c1:100:m051", "list:c1:100:"])
        #expect(m.messages("c1").count == 100 && m.messages("c1").first?.messageID == "m050" && m.olderAvailable("c1"))
    }

    /// A reload that replaced the position while an older page was on its way: that page is not the next one.
    @Test func anOlderPageAnsweredAfterAReloadIsDropped() async throws {
        store("c1", 150)
        let m = manager()
        try await m.load("c1")
        let gate = TestDeferred<Void>()
        ops.listGate = gate
        let older = Task { try await m.loadOlder("c1") }
        #expect(await eventually { ops.calls.count == 2 })
        ops.listGate = nil
        ops.stored["c1"]?.append(contentsOf: (151...300).map { FakeMessageOps.message("c1", String(format: "m%03d", $0)) })
        try await m.load("c1")
        gate.complete(())
        try await older.value
        #expect(m.messages("c1").first?.messageID == "m201" && m.messages("c1").count == 100, "the page that did not join was not merged")
    }

    /// The vault locked while a read was on its way: its answer is not taken in (chosen; not in the spec).
    @Test func anAnswerAfterTheLockIsDropped() async throws {
        store("c1", 5)
        let m = manager()
        let gate = TestDeferred<Void>()
        ops.listGate = gate
        let load = Task { try await m.load("c1") }
        #expect(await eventually { ops.calls.count == 1 })
        m.forgetOpenVault()
        gate.complete(())
        try await load.value
        #expect(m.messages("c1").isEmpty && !m.olderAvailable("c1"))
    }

    /// `message.new`: a new message joins at the end in arrival order, whatever its `sent_at`; one already there is
    /// replaced keeping its receipts. The receipts and another device's read patch it.
    @Test func eventsBringMessagesReceiptsAndReads() async throws {
        let m = manager()
        m.onEvent(event("message.new", #"{"connection_id":"c1","message_id":"m2","direction":"in","text":"later clock","sent_at":"2026-10-20T13:00:00.000Z","delivered":false,"read":false}"#))
        m.onEvent(event("message.new", #"{"connection_id":"c1","message_id":"m1","direction":"out","text":"earlier clock","sent_at":"2026-10-20T11:00:00.000Z","delivered":false,"read":false}"#))
        #expect(m.messages("c1").map(\.messageID) == ["m2", "m1"])
        m.onEvent(event("sync.event", #"{"kind":"message.receipt","connection_id":"c1","message_id":"m1","receipt":"delivered"}"#))
        #expect(m.messages("c1")[1].delivered && !m.messages("c1")[1].read)
        m.onEvent(event("sync.event", #"{"kind":"message.receipt","connection_id":"c1","message_id":"m1","receipt":"read"}"#))
        #expect(m.messages("c1")[1].read)
        m.onEvent(event("message.new", #"{"connection_id":"c1","message_id":"m1","direction":"out","text":"earlier clock","sent_at":"2026-10-20T11:00:00.000Z","delivered":false,"read":false}"#))
        #expect(m.messages("c1").count == 2 && m.messages("c1")[1].read, "a repeat keeps the receipts")
        m.onEvent(event("sync.event", #"{"kind":"message.read","connection_id":"c1","message_id":"m2"}"#))
        #expect(m.messages("c1")[0].read)
        m.onEvent(event("message.new", #"{"connection_id":"c1","message_id":"m3"}"#))
        m.onEvent(event("sync.event", #"{"kind":"message.read","connection_id":"c9","message_id":"m2"}"#))
        #expect(m.messages("c1").count == 2 && m.messages("c9").isEmpty, "malformed or unknown: nothing")
    }

    /// One `message.read` per unread incoming message; one the vault no longer holds is dropped and the others go on
    /// (chosen; not in the spec).
    @Test func markingReadReadsEachUnreadIncomingMessage() async throws {
        ops.stored["c1"] = [
            FakeMessageOps.message("c1", "m1", read: true), FakeMessageOps.message("c1", "m2"),
            FakeMessageOps.message("c1", "m3", outgoing: true), FakeMessageOps.message("c1", "m4"), FakeMessageOps.message("c1", "m5"),
        ]
        let m = manager()
        try await m.load("c1")
        ops.calls = []
        ops.errors["read"] = FakeMessageOps.error("message.read", "not_found")
        try await m.markRead("c1", while: { true })
        #expect(ops.calls == ["read:m2", "read:m4", "read:m5"])
        #expect(m.messages("c1").map(\.messageID) == ["m1", "m3", "m4", "m5"] && m.messages("c1").allSatisfy { $0.outgoing || $0.read })
        try await m.markRead("c1", while: { true })
        #expect(ops.calls.count == 3, "nothing unread: nothing sent")
        ops.errors["read"] = FakeMessageOps.error("message.read", "retry")
        m.onEvent(event("message.new", #"{"connection_id":"c1","message_id":"m6","direction":"in","text":"x","sent_at":"t"}"#))
        #expect(await kind { try await m.markRead("c1", while: { true }) } == .retry)
    }

    /// The chat asks again before each message: once it cannot be seen, the rest stays unread and nothing more is sent.
    @Test func markingReadStopsWhenTheChatCanNoLongerBeSeen() async throws {
        ops.stored["c1"] = (1...20).map { FakeMessageOps.message("c1", "m\($0)") }
        let m = manager()
        try await m.load("c1")
        ops.calls = []
        var asked = 0
        try await m.markRead("c1", while: {
            asked += 1
            return asked <= 3
        })
        #expect(ops.calls == ["read:m1", "read:m2", "read:m3"])
        #expect(m.messages("c1").filter(\.read).map(\.messageID) == ["m1", "m2", "m3"])
    }

    /// A message the vault no longer holds (deleted on another device): its photo goes from memory, the others stay.
    @Test func aMessageGoneFromTheVaultDropsItsPhotoWhenMarkedRead() async throws {
        ops.stored["c1"] = [FakeMessageOps.message("c1", "m1"), FakeMessageOps.message("c1", "m2")]
        let m = manager()
        try await m.load("c1")
        var dropped: [(String, Set<String>)] = []
        m.conversationDeleted = { dropped.append(($0, $1)) }
        ops.errors["read"] = FakeMessageOps.error("message.read", "not_found")
        try await m.markRead("c1", while: { true })
        #expect(dropped.count == 1 && dropped[0].0 == "c1" && dropped[0].1 == ["m2"], "m1 goes, m2 stays")
    }

    /// A newest page read again that no longer has a message (deleted on another device): its photo leaves memory, the others stay.
    @Test func aReloadWithoutADeletedMessageDropsItsPhoto() async throws {
        ops.stored["c1"] = [FakeMessageOps.message("c1", "m1"), FakeMessageOps.message("c1", "m2"), FakeMessageOps.message("c1", "m3")]
        let m = manager()
        try await m.load("c1")
        var dropped: [(String, Set<String>)] = []
        m.conversationDeleted = { dropped.append(($0, $1)) }
        try await m.load("c1")
        #expect(dropped.isEmpty, "nothing went")
        ops.stored["c1"] = [FakeMessageOps.message("c1", "m1"), FakeMessageOps.message("c1", "m3")]
        try await m.load("c1")
        #expect(dropped.count == 1 && dropped[0].1 == ["m1", "m3"])
    }

    /// `message.delete` is local to this vault; one already gone is deleted (chosen; not in the spec).
    @Test func deletingRemovesTheMessage() async throws {
        store("c1", 3)
        let m = manager()
        try await m.load("c1")
        try await m.delete("c1", messageID: "m002")
        ops.errors["delete"] = FakeMessageOps.error("message.delete", "not_found")
        try await m.delete("c1", messageID: "m003")
        #expect(m.messages("c1").map(\.messageID) == ["m001"])
        ops.errors["delete"] = FakeMessageOps.error("message.delete", "retry")
        #expect(await kind { try await m.delete("c1", messageID: "m001") } == .retry)
        #expect(m.messages("c1").count == 1)
    }

    /// The rows: every active connection (and another with messages), newest conversation first, with unread counts.
    @Test func conversationsAreTheConnectionsNewestFirst() async throws {
        var a = ConnectionInfo(id: "a", name: "", state: .active)
        a.createdAt = now
        let b = ConnectionInfo(id: "b", name: "", state: .active)
        let gone = ConnectionInfo(id: "g", name: "", state: .stale)
        let quietGone = ConnectionInfo(id: "q", name: "", state: .stale)
        let m = manager(connections: [a, b, gone, quietGone])
        #expect(m.conversations.map(\.id) == ["a", "b"], "without messages: by creation")
        m.onEvent(event("message.new", #"{"connection_id":"b","message_id":"m1","direction":"in","text":"x","sent_at":"2026-10-20T12:00:00.000Z"}"#))
        m.onEvent(event("message.new", #"{"connection_id":"g","message_id":"m2","direction":"in","text":"y","sent_at":"2026-10-20T11:00:00.000Z","read":true}"#))
        #expect(m.conversations.map(\.id) == ["b", "g", "a"])
        #expect(m.conversations.map(\.unread) == [1, 0, 0] && m.conversations.first?.last?.text == "x")
        m.forgetConversation("b")
        #expect(m.conversations.map(\.id) == ["g", "a", "b"] && m.messages("b").isEmpty, "b still listed here: its messages are gone")
    }

    /// Refreshing reads the connections first when none are known, then each active one's newest page; the quiet refresh
    /// goes only over the quiet calls and never reads the connections.
    @Test func refreshingReadsEachActiveConversation() async throws {
        var known: [ConnectionInfo] = []
        let ops = ops, quiet = quiet
        let m = MessagesManager(ops: { ops }, quietOps: { quiet }, connections: { known }, refreshConnections: {
            known = [ConnectionInfo(id: "c1", name: "", state: .active), ConnectionInfo(id: "c2", name: "", state: .pending)]
        })
        try await m.refreshConversations()
        #expect(ops.calls == ["list:c1:100:"])
        await m.refreshConversationsQuietly()
        #expect(ops.calls.count == 1 && quiet.calls == ["list:c1:100:"])
    }

    /// The newest pages of many conversations are read at most ``MessagesManager/readsAtOnce`` at a time, and all of them are
    /// taken in; a failure of one stops none of the others (vettid-android reads on too), and is thrown once all were read.
    @Test func manyConversationsAreReadFourAtATime() async throws {
        let ids = (1...10).map { "c\($0)" }
        for id in ids { ops.stored[id] = [FakeMessageOps.message(id, "\(id)-m1")] }
        ops.listDelay = .milliseconds(30)
        let known = ids.map { ConnectionInfo(id: $0, name: "", state: .active) }
        let ops = ops, quiet = quiet
        let m = MessagesManager(ops: { ops }, quietOps: { quiet }, connections: { known }, refreshConnections: {})
        try await m.refreshConversations()
        #expect(ops.calls.count == 10 && ops.peakListing > 1 && ops.peakListing <= MessagesManager.readsAtOnce)
        #expect(ids.allSatisfy { m.messages($0).map(\.messageID) == ["\($0)-m1"] })
        ops.calls = []
        ops.errors["list"] = FakeMessageOps.error("message.list", "bad_request")
        await #expect(throws: (any Error).self) { try await m.refreshConversations() }
        #expect(ops.calls.count == 10, "the reads after the failure were made")
    }

    /// A failure every chat would meet, of an active chat: the reads not yet started are not made, those under way end.
    @Test func aFailureEveryChatWouldMeetStopsTheActiveChats() async throws {
        let ids = (1...10).map { "c\($0)" }
        for id in ids { ops.stored[id] = [FakeMessageOps.message(id, "\(id)-m1")] }
        ops.failingWith = Dictionary(uniqueKeysWithValues: ids.map { ($0, VaultFailure(.noResponse)) })
        let known = ids.map { ConnectionInfo(id: $0, name: "", state: .active) }
        let ops = ops, quiet = quiet
        let m = MessagesManager(ops: { ops }, quietOps: { quiet }, connections: { known }, refreshConnections: {})
        #expect(await kind { try await m.refreshConversations() } == .noResponse)
        #expect(ops.calls.count <= 5, "the reads after the failure were not started")
    }

    /// A quiet refresh tries every conversation, the ones after a failed read included, and throws nothing.
    @Test func aQuietRefreshTriesEveryConversationWhateverFailed() async throws {
        let ids = (1...10).map { "c\($0)" }
        for id in ids { ops.stored[id] = [FakeMessageOps.message(id, "\(id)-m1")] }
        let known = ids.map { ConnectionInfo(id: $0, name: "", state: .active) }
        let ops = ops, quiet = quiet
        quiet.stored = ops.stored
        // Four reads fail (those started first), so that the window of four is all failures: the reads after them are
        // started all the same.
        quiet.failingLists = ["c1", "c2", "c3", "c4"]
        let m = MessagesManager(ops: { ops }, quietOps: { quiet }, connections: { known }, refreshConnections: {})
        await m.refreshConversationsQuietly()
        #expect(quiet.calls.count == 10, "the failures did not stop the others")
        #expect(ids.filter { !m.messages($0).isEmpty }.count == 6)
    }

    /// A read cancelled with its caller (the transport says `URLError(.cancelled)`): the call throws the cancellation, not a failure.
    @Test func aReadCancelledWithItsCallerThrowsTheCancellation() async throws {
        let ids = (1...8).map { "c\($0)" }
        for id in ids { ops.stored[id] = [FakeMessageOps.message(id, "\(id)-m1")] }
        let known = ids.map { ConnectionInfo(id: $0, name: "", state: .active) }
        ops.listDelay = .seconds(5)
        ops.cancelAsURLError = true
        let ops = ops, quiet = quiet
        let m = MessagesManager(ops: { ops }, quietOps: { quiet }, connections: { known }, refreshConnections: {})
        let task = Task { try await m.refreshConversations() }
        for _ in 0..<200 where ops.calls.isEmpty { try? await Task.sleep(for: .milliseconds(10)) }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(ops.calls.count <= MessagesManager.readsAtOnce, "no read started after the cancellation")
    }

    /// Several chats failing: the held failure is thrown, whatever its place (the member's next step is the owner check), as
    /// vettid-android's.
    @Test func theHeldFailureIsThrownFirst() async throws {
        for id in ["c1", "c2"] { ops.stored[id] = [FakeMessageOps.message(id, "\(id)-m1")] }
        let known = ["c1", "c2"].map { ConnectionInfo(id: $0, name: "", state: .active) }
        ops.failingWith = ["c1": VaultFailure(.vaultUnavailable), "c2": VaultFailure(.ownerCheckRequired)]
        let ops = ops, quiet = quiet
        let m = MessagesManager(ops: { ops }, quietOps: { quiet }, connections: { known }, refreshConnections: {})
        #expect(await kind { try await m.refreshConversations() } == .ownerCheckRequired)
        ops.failingWith = ["c1": VaultFailure(.vaultUnavailable), "c2": VaultFailure(.other)]
        #expect(await kind { try await m.refreshConversations() } == .vaultUnavailable, "else the first in order")
    }

    /// An active chat that fails cancels no other: the slower ones before and after it are taken in, and its failure is thrown
    /// once they were.
    @Test func aFailingActiveChatCancelsNoOther() async throws {
        let ids = (1...6).map { "c\($0)" }
        for id in ids { ops.stored[id] = [FakeMessageOps.message(id, "\(id)-m1")] }
        let known = ids.map { ConnectionInfo(id: $0, name: "", state: .active) }
        ops.listDelay = .milliseconds(200)
        ops.slowLists = ["c1", "c2", "c4"]
        ops.failingLists = ["c3"]
        let ops = ops, quiet = quiet
        let m = MessagesManager(ops: { ops }, quietOps: { quiet }, connections: { known }, refreshConnections: {})
        let thrown = await kind { try await m.refreshConversations() }
        #expect(thrown == VaultFailures.opFailure("bad_request", type: "message.list"), "the failure of c3")
        #expect(ids.filter { $0 != "c3" }.allSatisfy { m.messages($0).count == 1 }, "every other chat was read")
    }

    /// The vault call's failure is a ``VaultFailure``; a connection the vault does not know is `not_found`.
    @Test func failuresAreVaultFailures() async throws {
        let m = manager()
        ops.errors["send"] = FakeMessageOps.error("message.send", "not_found")
        #expect(await kind { try await m.send("c1", text: "x") } == .notFound)
        ops.errors["list"] = FakeMessageOps.error("message.list", "bad_request")
        #expect(await kind { try await m.load("c1") } != nil)
    }

    /// Three unread messages from c1, loaded.
    func unreadThree() async throws -> MessagesManager {
        ops.stored["c1"] = ["m1", "m2", "m3"].map { FakeMessageOps.message("c1", $0) }
        let m = manager()
        try await m.load("c1")
        ops.calls = []
        return m
    }

    /// A lock while the reads go out: no further `message.read` (no read receipt to the peer of a vault whose lock is
    /// pending), and nothing patched.
    @Test func noReadIsSentOnceTheVaultLocked() async throws {
        let m = try await unreadThree()
        let gate = TestDeferred<Void>()
        ops.readGate = gate
        let read = Task { try await m.markRead("c1", while: { true }) }
        #expect(await eventually { ops.calls == ["read:m1"] })
        m.forgetOpenVault()
        gate.complete(())
        try await read.value
        #expect(ops.calls == ["read:m1"] && m.messages("c1").isEmpty)
    }

    /// The same when the conversation is forgotten (its connection removed) meanwhile.
    @Test func noReadIsSentOnceTheConversationIsForgotten() async throws {
        let m = try await unreadThree()
        let gate = TestDeferred<Void>()
        ops.readGate = gate
        let read = Task { try await m.markRead("c1", while: { true }) }
        #expect(await eventually { ops.calls == ["read:m1"] })
        m.forgetConversation("c1")
        gate.complete(())
        try await read.value
        #expect(ops.calls == ["read:m1"] && m.messages("c1").isEmpty)
    }

    /// A page too large is not asked for again once the vault locked.
    @Test func noSmallerPageIsAskedForOnceTheVaultLocked() async throws {
        store("c1", 5)
        ops.sealable = 10
        let m = manager()
        let gate = TestDeferred<Void>()
        ops.listGate = gate
        let load = Task { try await m.load("c1") }
        #expect(await eventually { ops.calls.count == 1 })
        m.forgetOpenVault()
        gate.complete(())
        #expect(await kind { try await load.value } == .other)
        #expect(ops.calls == ["list:c1:100:"] && m.messages("c1").isEmpty)
    }

    /// A page or a sent message answered after the conversation was forgotten does not bring it back.
    @Test func answersAfterTheConversationIsForgottenAreDropped() async throws {
        store("c1", 5)
        let m = manager()
        let gate = TestDeferred<Void>()
        ops.listGate = gate
        let load = Task { try await m.load("c1") }
        #expect(await eventually { ops.calls.count == 1 })
        m.forgetConversation("c1")
        gate.complete(())
        try await load.value
        #expect(m.messages("c1").isEmpty && !m.olderAvailable("c1"))
        let sendGate = TestDeferred<Void>()
        ops.sendGate = sendGate
        let send = Task { try await m.send("c1", text: "x") }
        #expect(await eventually { ops.calls.last == "send:c1" })
        m.forgetConversation("c1")
        sendGate.complete(())
        _ = try await send.value
        #expect(m.messages("c1").isEmpty)
        ops.listGate = nil
        try await m.load("c1")
        #expect(m.messages("c1").count == 5, "a later read is taken in")
    }

    /// A receipt that overtakes the answer to `message.send` is applied when the message lands; at most 32 are kept,
    /// and none past the lock (chosen; not in the spec).
    @Test func aReceiptBeforeTheSendAnswerIsKept() async throws {
        let m = manager()
        m.onEvent(event("sync.event", #"{"kind":"message.receipt","connection_id":"c1","message_id":"s1","receipt":"delivered"}"#))
        m.onEvent(event("sync.event", #"{"kind":"message.receipt","connection_id":"c1","message_id":"s1","receipt":"read"}"#))
        #expect(m.messages("c1").isEmpty && m.pendingReceipts.count == 1)
        let sent = try await m.send("c1", text: "hello")
        #expect(sent.messageID == "s1" && m.messages("c1").first?.delivered == true && m.messages("c1").first?.read == true)
        #expect(m.pendingReceipts.isEmpty)
        for n in 0..<40 {
            m.onEvent(event("sync.event", #"{"kind":"message.receipt","connection_id":"c1","message_id":"x\#(n)","receipt":"delivered"}"#))
        }
        #expect(m.pendingReceipts.count == MessagesManager.maxPendingReceipts && m.pendingReceipts.first?.messageID == "x8")
        m.forgetOpenVault()
        #expect(m.pendingReceipts.isEmpty)
        m.onEvent(event("sync.event", #"{"kind":"message.receipt","connection_id":"c1","message_id":"s2","receipt":"read"}"#))
        m.onEvent(event("message.new", #"{"connection_id":"c1","message_id":"s2","direction":"in","text":"x","sent_at":"t"}"#))
        #expect(m.messages("c1").first?.read == false, "a receipt is for an outgoing message only")
    }
}

// swiftlint:enable line_length
