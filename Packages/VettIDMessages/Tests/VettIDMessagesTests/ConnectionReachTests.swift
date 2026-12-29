import Foundation
import Testing
import VettIDData
import VettIDDataTesting
@testable import VettIDMessages

/// The connection's state the conversation reads: stale, or `relay_held` (VAULT-MESSAGING 0.100.30 §10.4).
@Suite struct ConnectionReachTests {
    static func connection(_ state: ConnectionState, held: Bool = false) -> ConnectionInfo {
        var c = ConnectionInfo(id: "c1", name: "", state: state)
        if held { c.relayHeld = true }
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

    // MARK: the message's line

    static func out(delivered: Bool = false, read: Bool = false, attachment: AttachmentInfo? = nil) -> MessageInfo {
        MessageInfo(
            connectionID: "c1", messageID: "m", outgoing: true, text: "Hi", sentAt: Date(timeIntervalSince1970: 0),
            delivered: delivered, read: read, attachment: attachment
        )
    }

    @Test func anUndeliveredMessageIsNotConfirmedWhenOutOfReachOrHeld() {
        #expect(MessageStatus.of(Self.out(), reach: .outOfReach) == .notConfirmed)
        #expect(MessageStatus.of(Self.out(), reach: .held) == .notConfirmed)
    }

    @Test func aReceiptMakesItDeliveredOrReadAlsoWhenOutOfReach() {
        for r in [ConnectionReach.outOfReach, .held] {
            #expect(MessageStatus.of(Self.out(delivered: true), reach: r) == .delivered)
            #expect(MessageStatus.of(Self.out(delivered: true, read: true), reach: r) == .read)
        }
    }

    @Test func onAReachableConnectionItIsSent() {
        #expect(MessageStatus.of(Self.out(), reach: .reachable) == .sent)
        #expect(MessageStatus.of(Self.out(delivered: true), reach: .reachable) == .delivered)
    }

    // MARK: the message's own outcome (VAULT-MESSAGING 0.101.4 §8.3 "What is shown")

    static func outcome(_ o: MessageOutcome?, delivered: Bool = false, read: Bool = false) -> MessageInfo {
        var m = out(delivered: delivered, read: read)
        m.outcome = o
        return m
    }

    /// A receipt, then the message's own outcome, then what the connection's state gives, then sent.
    @Test func eachOutcomeAndItsPlaceInTheOrder() {
        #expect(MessageStatus.of(Self.outcome(nil), reach: .reachable) == .sent)
        #expect(MessageStatus.of(Self.outcome(.notDelivered), reach: .reachable) == .notDelivered)
        #expect(MessageStatus.of(Self.outcome(.notConfirmed), reach: .reachable) == .notConfirmed)
        // Before what the connection's state gives.
        #expect(MessageStatus.of(Self.outcome(.notDelivered), reach: .outOfReach) == .notDelivered)
        #expect(MessageStatus.of(Self.outcome(.notDelivered), reach: .held) == .notDelivered)
        #expect(MessageStatus.of(Self.outcome(nil), reach: .outOfReach) == .notConfirmed)
        // Never over a receipt.
        for o in MessageOutcome.allCases {
            #expect(MessageStatus.of(Self.outcome(o, delivered: true), reach: .outOfReach) == .delivered)
            #expect(MessageStatus.of(Self.outcome(o, delivered: true, read: true), reach: .outOfReach) == .read)
        }
    }

    /// The line speaks of messages marked "Not confirmed": it needs one, and an outcome of its own is one.
    @Test func theLineOfAConnectionOutOfReachNeedsAMessageMarkedNotConfirmed() {
        func line(_ o: MessageOutcome?, _ c: ConnectionInfo) -> ReachLine? {
            var s = ConversationState(connectionID: "c1")
            s.connection = c
            s.messages = [Self.outcome(o)]
            return s.reachLine
        }
        let stale = Self.connection(.stale), held = Self.connection(.active, held: true)
        #expect(line(.notDelivered, stale) == nil)
        #expect(line(.notConfirmed, stale) == .outOfReach)
        #expect(line(.notDelivered, held) == nil)
        #expect(line(.notConfirmed, held) == .held)
        // On a connection that works, a message not confirmed has no line.
        #expect(line(.notConfirmed, Self.connection(.active)) == nil)
    }

    /// §10.5.1: a photo goes by its own state and keeps its own text; it never has an outcome of its own.
    @Test func aPhotoKeepsItsOwnText() {
        let photo = AttachmentInfo(attID: "a1", state: .failed, reason: "undelivered")
        #expect(PhotoStatus.of(photo, outgoing: true, reach: .reachable)?.text == .notDelivered)
        var failed = photo
        failed.reason = "refused"
        #expect(PhotoStatus.of(failed, outgoing: true, reach: .reachable) == PhotoStatus.of(photo, outgoing: true, reach: .reachable))
    }

    @Test func anIncomingMessageHasNoLine() {
        let m = MessageInfo(connectionID: "c1", messageID: "i", outgoing: false, text: "Hi", sentAt: Date(timeIntervalSince1970: 0))
        #expect(MessageStatus.of(m, reach: .outOfReach) == nil)
        #expect(!MessageStatus.isNotConfirmed(m, reach: .outOfReach))
    }

    // MARK: photos (VAULT-MESSAGING 0.100.30 §10.4 "Attachments")

    @Test func aPhotoGoesByItsAttachmentsState() {
        func photo(_ s: AttachmentState) -> MessageInfo { Self.out(attachment: AttachmentInfo(attID: "a", state: s)) }
        func status(_ s: AttachmentState, _ r: ConnectionReach) -> PhotoStatus? {
            PhotoStatus.of(AttachmentInfo(attID: "a", state: s, reason: "refused:rate"), outgoing: true, reach: r)
        }
        for s in [AttachmentState.preparing, .sending] {
            #expect(status(s, .outOfReach) == PhotoStatus(.notConfirmed) && status(s, .held) == PhotoStatus(.notConfirmed))
            #expect(status(s, .reachable) == PhotoStatus(.sending))
            #expect(MessageStatus.isNotConfirmed(photo(s), reach: .outOfReach))
        }
        #expect(status(.delivered, .outOfReach) == PhotoStatus(.delivered))
        #expect(status(.failed, .outOfReach) == PhotoStatus(.notDelivered, failed: true))
        #expect(!MessageStatus.isNotConfirmed(photo(.delivered), reach: .outOfReach))
        #expect(!MessageStatus.isNotConfirmed(photo(.failed), reach: .held))
    }

    // MARK: the chat's line

    static func state(_ c: ConnectionInfo, _ messages: [MessageInfo]) -> ConversationState {
        var s = ConversationState(connectionID: "c1")
        s.connection = c
        s.messages = messages
        return s
    }

    @Test func theStaleLineShowsOnlyWhileAMessageIsNotConfirmed() {
        let stale = Self.connection(.stale)
        #expect(Self.state(stale, [Self.out()]).reachLine == .outOfReach)
        #expect(Self.state(stale, []).reachLine == nil)
        #expect(Self.state(stale, [Self.out(delivered: true)]).reachLine == nil)
        #expect(Self.state(stale, [Self.out(delivered: true), Self.out()]).reachLine == .outOfReach)
    }

    @Test func theStaleLineCountsAPhotoStillSending() {
        let stale = Self.connection(.stale)
        let sending = Self.out(attachment: AttachmentInfo(attID: "a", state: .sending))
        let failed = Self.out(attachment: AttachmentInfo(attID: "a", state: .failed, reason: "x"))
        #expect(Self.state(stale, [sending]).reachLine == .outOfReach)
        #expect(Self.state(stale, [failed]).reachLine == nil)
    }

    /// A photo goes by its attachment's state, not its receipt (the peer's vault sends the receipt before it has the photo).
    @Test func aPhotoStillSendingIsNotConfirmedEvenWithAReceipt() {
        let sending = Self.out(delivered: true, attachment: AttachmentInfo(attID: "a", state: .sending))
        let done = Self.out(delivered: true, attachment: AttachmentInfo(attID: "a", state: .delivered))
        for (c, line) in [(Self.connection(.stale), ReachLine.outOfReach), (Self.connection(.active, held: true), .held)] {
            #expect(MessageStatus.isNotConfirmed(sending, reach: .of(c)))
            #expect(Self.state(c, [sending]).reachLine == line)
            #expect(Self.state(c, [done]).reachLine == nil)
        }
        #expect(!MessageStatus.isNotConfirmed(sending, reach: .reachable))
    }

    @Test func theHeldLineShowsOnlyWhileAMessageIsNotConfirmed() {
        let held = Self.connection(.active, held: true)
        #expect(Self.state(held, []).reachLine == nil)
        #expect(Self.state(held, [Self.out(delivered: true)]).reachLine == nil)
        #expect(Self.state(held, [Self.out()]).reachLine == .held)
        #expect(Self.state(Self.connection(.active), [Self.out()]).reachLine == nil)
    }

    @Test func staleWinsOverHeldInTheLine() {
        #expect(Self.state(Self.connection(.stale, held: true), [Self.out()]).reachLine == .outOfReach)
        #expect(Self.state(Self.connection(.stale, held: true), []).reachLine == nil)
    }

    /// The line follows the labels: it shows exactly when some outgoing message is displayed as "Not confirmed", for every
    /// attachment state and receipt.
    @Test func theLineFollowsTheDisplayedLabels() {
        for c in [Self.connection(.stale), Self.connection(.active, held: true)] {
            for s in AttachmentState.allCases {
                for receipt in [false, true] {
                    let m = Self.out(delivered: receipt, attachment: AttachmentInfo(attID: "a", state: s, reason: "x"))
                    let shown = PhotoStatus.of(m.attachment!, outgoing: true, reach: .of(c))?.text == .notConfirmed
                    #expect((Self.state(c, [m]).reachLine != nil) == shown, "\(s) \(receipt)")
                }
            }
        }
        let failed = Self.out(attachment: AttachmentInfo(attID: "a", state: .failed, reason: "x"))
        #expect(Self.state(Self.connection(.stale), [failed]).reachLine == nil)
    }

    /// When `relay_held` ends the usual labels come back only if the connection is not `stale` either.
    @Test func whenHeldEndsAStaleConnectionStaysNotConfirmed() {
        #expect(MessageStatus.of(Self.out(), reach: .of(Self.connection(.stale, held: true))) == .notConfirmed)
        #expect(MessageStatus.of(Self.out(), reach: .of(Self.connection(.stale))) == .notConfirmed)
        #expect(MessageStatus.of(Self.out(), reach: .of(Self.connection(.active))) == .sent)
        var s = Self.state(Self.connection(.active, held: true), [Self.out()])
        #expect(s.reachLine == .held)
        s.connection = Self.connection(.active)
        #expect(s.reachLine == nil)
    }
}
