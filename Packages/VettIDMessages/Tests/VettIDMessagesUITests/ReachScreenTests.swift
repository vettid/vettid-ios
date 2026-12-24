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

    /// The line appearing at the end of the chat scrolls to the end; one that appears while the member has scrolled up, or one
    /// that goes, does not.
    @Test func theLineScrollsToTheEndOnlyAtTheEnd() {
        #expect(MessageList.scrollsForLine(was: nil, now: .outOfReach, atEnd: true))
        #expect(MessageList.scrollsForLine(was: nil, now: .held, atEnd: true))
        #expect(!MessageList.scrollsForLine(was: nil, now: .outOfReach, atEnd: false))
        #expect(!MessageList.scrollsForLine(was: .held, now: nil, atEnd: true))
        #expect(!MessageList.scrollsForLine(was: .held, now: .held, atEnd: true))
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

    /// Rendered: the bubble's picture says the line aloud (the visible line is hidden from the accessibility tree).
    @Test func theRenderedBubbleShowsNotConfirmed() {
        func labels(_ reach: ConnectionReach) -> [String] {
            let view = PhotoBubble(
                message: Self.photo, name: "Ada", generation: 0, reach: reach, actions: PhotoActions(), onDelete: {}
            )
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
            window.rootViewController = UIHostingController(rootView: view.vettIDTheme())
            window.isHidden = false
            window.layoutIfNeeded()
            return Self.accessibilityLabels(window)
        }
        #expect(labels(.outOfReach).contains { $0.hasSuffix("Not confirmed") })
        #expect(labels(.reachable).contains { $0.hasSuffix("Sending") })
    }

    static func accessibilityLabels(_ view: NSObject) -> [String] {
        var out: [String] = []
        if let l = view.accessibilityLabel, !l.isEmpty { out.append(l) }
        if let v = view as? UIView { for sub in v.subviews { out += accessibilityLabels(sub) } }
        let n = view.accessibilityElementCount()
        if n != NSNotFound, n > 0 {
            for i in 0..<n { if let e = view.accessibilityElement(at: i) as? NSObject { out += accessibilityLabels(e) } }
        }
        return out
    }
}
#endif
