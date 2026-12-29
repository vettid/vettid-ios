#if os(iOS)
import Foundation
import SwiftUI
import Testing
import UIKit
import VettIDData
import VettIDMessages
import VettIDUI
@testable import VettIDMessagesUI

// Expected texts and fixtures stay on one line each.
// swiftlint:disable line_length

/// A message's own outcome as its line, and the chat's "Delete conversation" (owner-approved 2026-12-28, Ground Control #35969):
/// the texts word for word, and which rows count as displayed. Mirrors vettid-android `MessageOutcomeScreenTest` and the screen
/// parts of `DeleteConversationTest`.
@MainActor
@Suite struct DeleteConversationScreenTests {
    static func note(_ outcome: MessageOutcome?, delivered: Bool = false, read: Bool = false) -> MessageInfo {
        MessageInfo(
            connectionID: "c1", messageID: "m1", outgoing: true, text: "On my way", sentAt: Date(timeIntervalSince1970: 1_798_103_200),
            delivered: delivered, read: read, outcome: outcome
        )
    }

    @Test func eachOutcomeAndItsPlaceInTheOrder() {
        func says(_ m: MessageInfo, _ reach: ConnectionReach = .reachable) -> String? { MessageList.status(m, reach: reach) }
        #expect(says(Self.note(nil)) == "Sent")
        #expect(says(Self.note(.notDelivered)) == "Couldn't be delivered")
        #expect(says(Self.note(.notConfirmed)) == "Not confirmed")
        // Before what the connection's state gives.
        #expect(says(Self.note(.notDelivered), .outOfReach) == "Couldn't be delivered")
        #expect(says(Self.note(nil), .outOfReach) == "Not confirmed")
        // Never over a receipt.
        for o in MessageOutcome.allCases {
            #expect(says(Self.note(o, delivered: true), .outOfReach) == "Delivered")
            #expect(says(Self.note(o, delivered: true, read: true), .outOfReach) == "Read")
        }
        var incoming = Self.note(nil)
        incoming.outgoing = false
        #expect(says(incoming, .outOfReach) == nil, "an incoming message has no status")
    }

    /// The line is in the bubble, to the eye and to VoiceOver.
    @Test func theBubbleSaysItAloudToo() {
        let status = MessageList.status(Self.note(.notDelivered), reach: .reachable) ?? ""
        let label = MessagesStrings.outgoingLabel("On my way", "9:00", status)
        #expect(label.hasSuffix("Couldn't be delivered") && label.contains("On my way"))
    }

    @Test func theTextsAreTheOwnersWordForWord() {
        #expect(MessagesStrings.deleteAll == "Delete conversation")
        #expect(MessagesStrings.deleteAllTitle == "Delete this conversation?")
        let name = "\u{2068}Sam Lee\u{2069}"
        #expect(MessagesStrings.deleteAllBody(name) == "All messages and photos are removed from your vault only; \(name) keeps their copy. This can't be undone.")
        #expect(MessagesStrings.deleteConfirm == "Delete")
        #expect(MessagesStrings.more == "More options")
        #expect(FailureKind.conflict.message(timeScale: 1) == "This changed on another device. Look again and retry.")
    }

    /// A row of which less than half shows at the list's end is not displayed yet; one with more than half is.
    @Test func aRowOfWhichOnlyAnEdgeShowsIsNotDisplayed() {
        func shown(_ frames: [String: CGRect], _ viewport: CGFloat = 800) -> Set<String> { Set(DisplayedRows.keys(frames, viewport: viewport)) }
        let row = { (y: CGFloat) in CGRect(x: 0, y: y, width: 390, height: 100) }
        #expect(shown(["a": row(0), "b": row(100)]) == ["a", "b"])
        #expect(shown(["edge": row(780)]).isEmpty, "a fifth of it")
        #expect(shown(["half": row(750)]) == ["half"], "exactly half")
        #expect(shown(["more": row(740)]) == ["more"])
        #expect(shown(["top": row(-80)]).isEmpty, "a fifth of it above")
        #expect(shown(["top": row(-40)]) == ["top"])
        #expect(shown(["gone": row(900), "above": row(-200)]).isEmpty)
        #expect(shown(["tall": CGRect(x: 0, y: -100, width: 390, height: 2_000)]) == ["tall"], "a row taller than the list: half of the list")
        #expect(shown(["a": row(0)], 0).isEmpty, "not measured yet")
    }

    @Test func theMenuAndTheQuestionRenderOnTheChat() {
        var state = ConversationState(connectionID: "c1")
        var sam = ConnectionInfo(id: "c1", name: "", state: .active)
        sam.firstName = "Sam"
        sam.lastName = "Lee"
        state.connection = sam
        state.loading = false
        state.messages = [Self.note(.notDelivered)]
        state.deletable = true
        #expect(state.canDeleteAll)
        state.deleteRunning = true
        #expect(!state.canDeleteAll, "not asked for again meanwhile")
        state.deleteRunning = false
        state.deletingAll = SeenConversation(connectionID: "c1", seen: ["m1"], oldestLoaded: nil)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = UIHostingController(rootView: ConversationScreen(state: state, actions: ConversationActions()).vettIDTheme())
        window.isHidden = false
        window.layoutIfNeeded()
        #expect(window.rootViewController?.view != nil)
    }
}
// swiftlint:enable line_length
#endif
