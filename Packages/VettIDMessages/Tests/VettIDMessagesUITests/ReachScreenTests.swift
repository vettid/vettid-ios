#if os(iOS)
import Foundation
import Testing
import VettIDData
import VettIDMessages
@testable import VettIDMessagesUI

/// The lines for a connection that is out of reach or held, and where they stand (VAULT-MESSAGING 0.100.30 §10.4).
@MainActor
@Suite struct ReachScreenTests {
    static let out = MessageInfo(connectionID: "c1", messageID: "m", outgoing: true, text: "Hi", sentAt: Date(timeIntervalSince1970: 0))

    static func state(_ s: ConnectionState, held: Bool = false, messages: [MessageInfo] = [out]) -> ConversationState {
        var c = ConnectionInfo(id: "c1", name: "", state: s)
        if held { c.relayHeldSince = Date(timeIntervalSince1970: 1_791_115_200) }
        var st = ConversationState(connectionID: "c1")
        st.connection = c
        st.messages = messages
        return st
    }

    @Test func theMessageSaysNotConfirmedUntilItsReceipt() {
        #expect(MessageList.status(Self.out, reach: .outOfReach) == "Not confirmed")
        #expect(MessageList.status(Self.out, reach: .held) == "Not confirmed")
        #expect(MessageList.status(Self.out, reach: .reachable) == "Sent")
        var d = Self.out
        d.delivered = true
        #expect(MessageList.status(d, reach: .outOfReach) == "Delivered")
    }

    @Test func thePhotoSaysNotConfirmedOnAnUnreachableConnection() {
        #expect(photoStatusText(PhotoStatus(.notConfirmed), "Sam") == "Not confirmed")
    }

    /// On `stale` the line takes the place of the inactive text, only while a message is "Not confirmed".
    @Test func theStaleLineStandsInPlaceOfTheInactiveText() {
        #expect(Composer.note(Self.state(.stale), name: "Ada Lovelace")
            == "Ada Lovelace is out of reach. Messages marked \"Not confirmed\" may not have arrived.")
        let inactive = Composer.note(Self.state(.stale, messages: []), name: "Ada Lovelace")
        #expect(inactive == "Ada Lovelace cannot receive messages right now: the connection is not active.")
        #expect(Composer.note(Self.state(.blocked), name: "Ada Lovelace") == inactive)
    }

    /// With `relay_held` on an active connection the composer stays and the line goes above it; stale wins when both apply.
    @Test func theHeldLineStandsAboveTheComposer() {
        let held = Self.state(.active, held: true)
        #expect(Composer.heldLine(held, name: "Ada") == "Waiting to reach Ada at their vault's new address.")
        #expect(Composer.note(held, name: "Ada") == nil)
        #expect(Composer.heldLine(Self.state(.active, held: true, messages: []), name: "Ada") == nil)
        #expect(Composer.heldLine(Self.state(.active), name: "Ada") == nil)
        let both = Self.state(.stale, held: true)
        #expect(Composer.heldLine(both, name: "Ada") == nil)
        #expect(Composer.note(both, name: "Ada")?.contains("is out of reach") == true)
    }
}
#endif
