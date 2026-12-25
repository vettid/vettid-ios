#if os(iOS)
import Foundation
import SwiftUI
import Testing
import UIKit
import VettIDUI
import VettIDData
import VettIDMessages
@testable import VettIDMessagesUI

/// The lines for a connection that is out of reach or held, and where they stand (VAULT-MESSAGING 0.100.30 §10.4).
@MainActor
@Suite struct ReachScreenTests {
    static let out = MessageInfo(connectionID: "c1", messageID: "m", outgoing: true, text: "Hi", sentAt: Date(timeIntervalSince1970: 0))

    static func state(_ s: ConnectionState, held: Bool = false, messages: [MessageInfo] = [out]) -> ConversationState {
        var c = ConnectionInfo(id: "c1", name: "", state: s)
        if held { c.relayHeld = true }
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

    /// An empty chat opened from the page of someone out of reach says only that there are no messages yet: no "Say hello", and
    /// nothing at all over a failed read (its notice says so).
    @Test func anEmptyChatOutOfReachIsNotSayHello() {
        let stale = Self.state(.stale, messages: [])
        #expect(ConversationBody.phase(stale) == .empty && ConversationBody.emptyOutOfReach(stale))
        #expect(!ConversationBody.emptyOutOfReach(Self.state(.active, messages: [])))
        #expect(!ConversationBody.emptyOutOfReach(Self.state(.blocked, messages: [])))
        var failed = stale
        failed.loadError = .network
        #expect(ConversationBody.phase(failed) == .failed)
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

    /// The held line shows only above a composer on an active connection: a blocked or pending one, or a service (no composer,
    /// also one the vault refused), shows no line, though the vault says `relay_held` and a message is not confirmed.
    @Test func theHeldLineNeverShowsWithoutAnActiveComposer() {
        for s in [ConnectionState.blocked, .pending] {
            let st = Self.state(s, held: true)
            #expect(st.reachLine == .held)
            #expect(Composer.heldLine(st, name: "Ada") == nil)
        }
        var service = Self.state(.active, held: true)
        service.connection?.isService = true
        #expect(service.reachLine == .held && service.noComposer)
        #expect(Composer.heldLine(service, name: "Ada") == nil)
        var forbidden = Self.state(.active, held: true)
        forbidden.serviceForbidden = true
        #expect(forbidden.reachLine == .held && forbidden.noComposer)
        #expect(Composer.heldLine(forbidden, name: "Ada") == nil)
    }

    /// The line appearing at the end of the chat scrolls to the end; one that appears while the member has scrolled up, or one
    /// that goes, does not.
    @Test func theLineScrollsToTheEndOnlyAtTheEnd() {
        #expect(MessageList.scrollsForLine(was: nil, now: .outOfReach, atEnd: true))
        #expect(MessageList.scrollsForLine(was: nil, now: .held, atEnd: true))
        #expect(!MessageList.scrollsForLine(was: nil, now: .outOfReach, atEnd: false))
        #expect(!MessageList.scrollsForLine(was: .held, now: nil, atEnd: true))
        #expect(!MessageList.scrollsForLine(was: .held, now: .held, atEnd: true))
    }

    /// The line scrolls to the end marker, which no row has as its id, and not to the last row (the out-of-date row can stand below it).
    @Test func theLineScrollsToTheEndMarkerNotTheLastRow() {
        let state = Self.state(.active, held: true)
        #expect(MessageList.lineTarget() == MessageList.endID)
        #expect(!state.rows.map(\.id).contains(MessageList.lineTarget()) && MessageList.lineTarget() != MessageList.outOfDateID)
    }

    // MARK: the photo bubble

    static let photo = MessageInfo(
        connectionID: "c1", messageID: "p1", outgoing: true, text: "", sentAt: Date(timeIntervalSince1970: 0),
        delivered: true, attachment: AttachmentInfo(attID: "a", state: .sending)
    )

    @Test func theBubbleLineSaysNotConfirmedOnAnUnreachableConnection() {
        #expect(PhotoBubble.statusLine(Self.photo, name: "Ada", reach: .outOfReach)?.text == "Not confirmed")
        #expect(PhotoBubble.statusLine(Self.photo, name: "Ada", reach: .held)?.text == "Not confirmed")
        #expect(PhotoBubble.statusLine(Self.photo, name: "Ada", reach: .reachable)?.text == "Sending")
    }

    /// The picture says the line aloud (the visible line is hidden from the accessibility tree). The label is read from the
    /// bubble's own function: a hosted view in a unit test builds no accessibility tree to walk.
    @Test func thePicturesLabelSaysTheLine() {
        let out = PhotoBubble.pictureLabel(Self.photo, name: "Ada", reach: .outOfReach)
        let reachable = PhotoBubble.pictureLabel(Self.photo, name: "Ada", reach: .reachable)
        #expect(out.hasSuffix(". Not confirmed") && reachable.hasSuffix(". Sending"))
    }
}
#endif
