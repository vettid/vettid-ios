import Foundation
import Testing
@testable import VettIDData
import VettIDDataTesting

/// An event's mark against reads that correct it, reads asked before the first list, and the count of a read taken when its
/// calls are sent. Mirrors vettid-android `ActiveAgainTest` (`withLaterState`).
extension ConnectionsManagerTests {
    static func blockedConnection(_ id: String) -> String {
        connection(id).replacingOccurrences(of: #""state":"active""#, with: #""state":"blocked""#)
    }

    /// The event's own re-read says what the vault said all along (the peer rekeyed, or the stale was not true): an older list
    /// that lands last brings back neither its own state nor the event's. Both directions.
    @Test(arguments: [("rekeyed", true), ("stale", false)])
    func anOlderReadDoesNotUndoTheReReadThatCorrectedAnEvent(_ what: String, _ vaultSaysStale: Bool) async throws {
        let vault = vaultSaysStale ? Self.staleConnection("c1") : Self.connection("c1")
        let expected: ConnectionState = vaultSaysStale ? .stale : .active
        ops.connections = [vault]
        let m = manager()
        try await m.refresh()
        let gate = TestDeferred<Void>()
        ops.listGate = gate
        let older = Task { try await m.refresh() }
        #expect(await eventually { ops.calls.filter { $0 == "list" }.count == 2 })
        ops.listGate = nil
        m.onEvent(event("connection.event", #"{"connection_id":"c1","event":"\#(what)"}"#))
        // The event's re-read, asked after the event, corrects the state the event showed.
        #expect(await eventually { m.connections.map(\.state) == [expected] && ops.calls.filter { $0 == "list" }.count == 3 })
        gate.complete(())
        try await older.value
        #expect(m.connections.map(\.state) == [expected])
    }

    /// An event before the first list after an unlock (nothing is held yet) is kept for that list, and for one asked before it.
    @Test(arguments: [("stale", ConnectionState.stale), ("rekeyed", .active), ("reconnected", .active)])
    func theFirstListTakesAnEventThatCameMeanwhile(_ what: String, _ shown: ConnectionState) async throws {
        ops.connections = [what == "stale" ? Self.connection("c1") : Self.staleConnection("c1"), Self.connection("c2")]
        let m = manager()
        let gate = TestDeferred<Void>()
        ops.listGate = gate
        let first = Task { try await m.refresh() }
        #expect(await eventually { ops.calls.contains("list") })
        ops.listGate = nil
        ops.failing = ["list"] // the event's own re-read fails
        m.onEvent(event("connection.event", #"{"connection_id":"c1","event":"\#(what)"}"#))
        #expect(m.connections.isEmpty)
        gate.complete(())
        try await first.value
        #expect(m.connections.map(\.state) == [shown, .active])
    }

    /// An event speaks only of active and stale: a list that says blocked is taken as it is.
    @Test func aLateListThatSaysBlockedCounts() async throws {
        ops.connections = [Self.blockedConnection("c1")]
        let m = manager()
        let gate = TestDeferred<Void>()
        ops.listGate = gate
        let first = Task { try await m.refresh() }
        #expect(await eventually { ops.calls.contains("list") })
        ops.listGate = nil
        ops.failing = ["list"]
        m.onEvent(event("connection.event", #"{"connection_id":"c1","event":"stale"}"#))
        gate.complete(())
        try await first.value
        #expect(m.connections.map(\.state) == [.blocked])
    }

    /// The re-read of a `connection.authenticate.key` event is such a read too: asked before a later `stale` event, it does not
    /// undo it. (The count is taken when its calls are sent, before the answer.)
    @Test func aKeyEventsReReadDoesNotUndoALaterEvent() async throws {
        ops.connections = [Self.connection("c1")]
        let m = manager()
        try await m.refresh()
        let gate = TestDeferred<Void>()
        ops.listGate = gate
        m.onEvent(event("connection.authenticate.key", #"{"connection_id":"c1","key":"\#(testKey(1))"}"#))
        #expect(await eventually { ops.calls.filter { $0 == "list" }.count == 2 })
        ops.listGate = nil
        ops.failing = ["list"]
        m.onEvent(event("connection.event", #"{"connection_id":"c1","event":"stale"}"#))
        #expect(m.connections.map(\.state) == [.stale])
        gate.complete(())
        #expect(await eventually { !m.keyRereadRunning })
        #expect(m.connections.map(\.state) == [.stale])
    }

    /// A read counts as asked when its calls are sent, once the session is open: one whose session opened after an event is not
    /// older than it, and what it says (the vault's word after the event) stands.
    @Test func aReadSentAfterAnEventIsNotOlderThanIt() async throws {
        var opening: TestDeferred<Void>?
        var asking = false
        let ops = ops, now = now
        // The event's own re-read cannot open a session, so only the read asked before it speaks.
        let m = ConnectionsManager(
            ops: { asking = true; try await opening?.value(); return ops },
            quietOps: { throw URLError(.notConnectedToInternet) },
            now: { now }
        )
        let gate = TestDeferred<Void>()
        opening = gate
        let asked = Task { try await m.refresh() }
        #expect(await eventually { asking })
        ops.connections = [Self.connection("c1")]
        m.onEvent(event("connection.event", #"{"connection_id":"c1","event":"stale"}"#))
        gate.complete(())
        try await asked.value
        #expect(m.connections.map(\.state) == [.active])
    }

    /// The same for one connection's read (``ConnectionsManager/connection(_:)``): its count is taken after the session opened,
    /// so a read whose session opened after an event is not older than it, and what it says stands.
    @Test func aConnectionReadSentAfterAnEventIsNotOlderThanIt() async throws {
        var opening: TestDeferred<Void>?
        var asking = false
        let ops = ops, now = now
        let m = ConnectionsManager(
            ops: { asking = true; try await opening?.value(); return ops },
            quietOps: { throw URLError(.notConnectedToInternet) },
            now: { now }
        )
        let gate = TestDeferred<Void>()
        opening = gate
        let asked = Task { try await m.connection("c1") }
        #expect(await eventually { asking })
        ops.connections = [Self.connection("c1")]
        m.onEvent(event("connection.event", #"{"connection_id":"c1","event":"stale"}"#))
        gate.complete(())
        let read = try await asked.value
        #expect(read.state == .active && m.connections.map(\.state) == [.active])
    }

    /// The favorite star's read of the connection, asked before a `stale` event and answering `active` after it, is stale in the
    /// list.
    @Test func theFavoriteReadAskedBeforeTheStaleEventDoesNotUndoIt() async throws {
        ops.connections = [Self.connection("c1")]
        let m = manager()
        try await m.refresh()
        let gate = TestDeferred<Void>()
        ops.listGate = gate
        let starring = Task { try await m.setFavorite("c1", favorite: true) }
        #expect(await eventually { ops.calls.contains("get:c1") })
        ops.listGate = nil
        ops.failing = ["list"]
        m.onEvent(event("connection.event", #"{"connection_id":"c1","event":"stale"}"#))
        gate.complete(())
        try await starring.value
        #expect(m.connections.map(\.state) == [.stale])
    }
}
