import Foundation
import Testing
import VettIDData
import VettIDDataTesting
@testable import VettIDMessages

/// The connection's state the conversation reads: stale, or `relay_held` (VAULT-MESSAGING 0.100.30 §10.4).
@Suite struct ConnectionReachTests {
    static func connection(_ state: ConnectionState, held: Bool = false) -> ConnectionInfo {
        var c = ConnectionInfo(id: "c1", name: "", state: state)
        if held { c.relayHeldSince = Date(timeIntervalSince1970: 1_791_115_200) }
        return c
    }

    @Test func anActiveConnectionIsReachable() {
        #expect(ConnectionReach.of(Self.connection(.active)) == .reachable)
        #expect(ConnectionReach.of(nil) == .reachable)
    }

    @Test func aStaleConnectionIsOutOfReach() {
        #expect(ConnectionReach.of(Self.connection(.stale)) == .outOfReach)
    }

    @Test func aHeldActiveConnectionIsHeld() {
        #expect(ConnectionReach.of(Self.connection(.active, held: true)) == .held)
    }

    @Test func staleWinsOverHeld() {
        #expect(ConnectionReach.of(Self.connection(.stale, held: true)) == .outOfReach)
    }

    /// The conversation's state carries the connection, so a `connection.changed` that sets or ends `relay_held` (or makes it
    /// stale) changes what the conversation reads.
    @Test @MainActor func theConversationCarriesTheConnectionsState() async {
        let messages = FakeMessages()
        let connections = FakeConnections()
        connections.connections = [Self.connection(.active)]
        let m = ConversationViewModel(connectionID: "c1", messages: messages, connections: connections)
        await m.settle()
        #expect(ConnectionReach.of(m.state.connection) == .reachable)
        connections.connections = [Self.connection(.active, held: true)]
        #expect(ConnectionReach.of(m.state.connection) == .held)
        connections.connections = [Self.connection(.stale, held: true)]
        #expect(ConnectionReach.of(m.state.connection) == .outOfReach)
    }
}
