import Foundation
import Testing
import VettIDCrypto
@testable import VettIDData
@testable import VettIDVault

/// VAULT-MESSAGING 0.101.4 §8.3 "Each message's outcome": as parsed, and as the vault's copies meet the ones held here.
/// Mirrors vettid-android `MessageOutcomeTest`.
@Suite struct MessageOutcomeTests {
    func wire(_ outcome: String?, direction: String = "out", delivered: Bool = false, attachment: JsonObject? = nil) -> Message {
        Message(
            connectionID: "c1", messageID: "m1", direction: direction, text: "hi", sentAt: "2026-12-27T12:00:00Z", delivered: delivered,
            read: false, attachment: attachment, outcome: outcome
        )
    }

    func m(_ outcome: MessageOutcome? = nil, delivered: Bool = false, read: Bool = false, id: String = "m1") -> MessageInfo {
        var i = MessageInfo.of(wire(nil))
        i.messageID = id
        i.delivered = delivered
        i.read = read
        i.outcome = outcome
        return i
    }

    func newest(_ page: MessageInfo, _ held: MessageInfo) -> MessageInfo {
        MessagePages.newest([page], nextBefore: nil, current: [held], paging: MessagePaging(), known: [held.messageID]).messages[0]
    }

    @Test func refusedIsNotDeliveredFromTheParserOn() {
        #expect(MessageInfo.of(wire("not_delivered")).outcome == .notDelivered)
        #expect(MessageInfo.of(wire("not_confirmed")).outcome == .notConfirmed)
        let refused = MessageInfo.of(wire("refused"))
        #expect(refused == MessageInfo.of(wire("not_delivered")))
        #expect(!"\(refused)".localizedCaseInsensitiveContains("refused"), "the reason is nowhere")
    }

    @Test func anUnknownValueIsNone() {
        for v in [nil, "", "later", "REFUSED"] { #expect(MessageInfo.of(wire(v)).outcome == nil, "\(v ?? "nil")") }
    }

    @Test func onlyATextOfTheMembersWithoutAReceiptHasOne() throws {
        #expect(MessageInfo.of(wire("not_delivered", direction: "in")).outcome == nil)
        #expect(MessageInfo.of(wire("not_delivered", delivered: true)).outcome == nil)
        let photo = try StrictJson.parseObject(#"{"att_id":"a1","state":"sending"}"#)
        #expect(MessageInfo.of(wire("not_delivered", attachment: photo)).outcome == nil)
    }

    @Test func aFreshListTakesTheVaultsOutcomeUnlessAReceiptCame() {
        let lost = m(.notDelivered)
        #expect(newest(lost, m()) == lost, "a new outcome")
        #expect(newest(lost, m(.notConfirmed)) == lost, "another one")
        #expect(newest(m(), m(.notConfirmed)) == m(), "sent again: the vault has none any more")
        // A receipt that came while the list was on its way is kept, and ends the list's outcome.
        #expect(newest(lost, m(delivered: true)) == m(delivered: true))
        #expect(newest(m(.notConfirmed), m(delivered: true, read: true)) == m(delivered: true, read: true))
        // And the list's receipt ends the one held.
        #expect(newest(m(delivered: true), lost) == m(delivered: true))
    }

    @Test func aMessageHeldBeforeThePageAndNotInItIsGoneAndALaterOneStays() {
        let a = m(id: "a"), b = m(id: "b"), late = m(id: "late")
        func page(_ p: [MessageInfo]) -> [String] {
            let merged = MessagePages.newest(p, nextBefore: nil, current: [a, b, late], paging: MessagePaging(), known: ["a", "b"])
            return merged.messages.map(\.messageID)
        }
        #expect(page([a]) == ["a", "late"], "b was deleted on another device")
        #expect(page([]) == ["late"], "all of it was")
    }
}
