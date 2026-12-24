import Foundation
import Testing
@testable import VettIDData
import VettIDDataTesting

/// An event's mark (stale, rekeyed, reconnected) against reads asked before it, in the order they answer.
extension ConnectionsManagerTests {
    /// The mark stays after a newer read took the event in: a read asked before the event that answers last (out of order) does
    /// not undo it.
    @Test func anOlderReadThatAnswersAfterANewerOneDoesNotUndoTheStaleEvent() async throws {
        ops.connections = [Self.connection("c1")]
        let m = manager()
        try await m.refresh()
        let gateOld = TestDeferred<Void>()
        ops.listGate = gateOld
        let older = Task { try await m.refresh() }
        #expect(await eventually { ops.calls.filter { $0 == "list" }.count == 2 })
        ops.listGate = nil
        ops.failing = ["list"]
        m.onEvent(event("connection.event", #"{"connection_id":"c1","event":"stale"}"#))
        #expect(await eventually { ops.calls.filter { $0 == "list" }.count == 3 })
        await Task.yield()
        ops.failing = []
        // A read asked after the event: the vault says stale.
        ops.connections = [Self.staleConnection("c1")]
        try await m.refresh()
        #expect(m.connections.map(\.state) == [.stale])
        // The older read answers last, with what the vault said before the event.
        ops.connections = [Self.connection("c1")]
        gateOld.complete(())
        try await older.value
        #expect(m.connections.map(\.state) == [.stale])
    }

    /// Two events in a row (stale, then reconnected): a read asked before both and one asked between them, both landing after
    /// both events, leave the connection active.
    @Test func twoEventsInARowStandAgainstReadsAskedBeforeThem() async throws {
        ops.connections = [Self.connection("c1")]
        let m = manager()
        try await m.refresh()
        let gateBefore = TestDeferred<Void>()
        ops.listGate = gateBefore
        let before = Task { try await m.refresh() }
        #expect(await eventually { ops.calls.filter { $0 == "list" }.count == 2 })
        ops.listGate = nil
        ops.failing = ["list"]
        m.onEvent(event("connection.event", #"{"connection_id":"c1","event":"stale"}"#))
        #expect(await eventually { ops.calls.filter { $0 == "list" }.count == 3 })
        await Task.yield()
        #expect(m.connections.map(\.state) == [.stale])
        ops.failing = []
        let gateBetween = TestDeferred<Void>()
        ops.listGate = gateBetween
        let between = Task { try await m.refresh() }
        #expect(await eventually { ops.calls.filter { $0 == "list" }.count == 4 })
        ops.listGate = nil
        ops.failing = ["list"]
        m.onEvent(event("connection.event", #"{"connection_id":"c1","event":"reconnected"}"#))
        #expect(await eventually { ops.calls.filter { $0 == "list" }.count == 5 })
        await Task.yield()
        #expect(m.connections.map(\.state) == [.active])
        ops.failing = []
        // The read asked between the events answers stale (the vault's word before the reconnect), then the first one active.
        ops.connections = [Self.staleConnection("c1")]
        gateBetween.complete(())
        try await between.value
        #expect(m.connections.map(\.state) == [.active])
        ops.connections = [Self.connection("c1")]
        gateBefore.complete(())
        try await before.value
        #expect(m.connections.map(\.state) == [.active])
    }

    /// One connection's read (the detail screen's) asked before the stale event and answering `active` after it is stale, in the
    /// value it returns and in the list.
    @Test func aReadOfOneConnectionAskedBeforeTheStaleEventDoesNotUndoIt() async throws {
        ops.connections = [Self.connection("c1")]
        let m = manager()
        try await m.refresh()
        let gate = TestDeferred<Void>()
        ops.listGate = gate
        let reading = Task { try await m.connection("c1") }
        #expect(await eventually { ops.calls.contains("get:c1") })
        ops.failing = ["list"]
        m.onEvent(event("connection.event", #"{"connection_id":"c1","event":"stale"}"#))
        #expect(await eventually { ops.calls.filter { $0 == "list" }.count == 3 })
        await Task.yield()
        ops.failing = []
        gate.complete(())
        let read = try await reading.value
        #expect(read.state == .stale)
        #expect(m.connections.map(\.state) == [.stale])
    }
}
