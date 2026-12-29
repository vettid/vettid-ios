import Foundation
import Testing
import VettIDData
import VettIDDataTesting
@testable import VettIDMessages

/// "Delete conversation" from the chat's menu (owner-approved 2026-12-28, Ground Control #35969): the view model over the
/// repository's rule. Mirrors vettid-android `DeleteConversationTest`, without its screen.
@MainActor
@Suite struct DeleteConversationTests {
    let messages = FakeMessages()
    let connections = FakeConnections()

    init() {
        connections.connections = [Samples.connection("c1", first: "Sam")]
        messages.connections = connections.connections
    }

    static func note(_ n: Int) -> MessageInfo {
        Samples.message("m\(n)", text: "Message \(n)", at: 1_000 + TimeInterval(n), read: true)
    }

    func open(_ ids: some Sequence<Int>) async -> ConversationViewModel {
        messages.byConnection = ["c1": ids.map(Self.note)]
        let m = ConversationViewModel(connectionID: "c1", messages: messages, connections: connections)
        m.setShown(true)
        await m.settle()
        return m
    }

    var held: [String] { messages.messages("c1").map(\.messageID) }

    func ids(_ r: ClosedRange<Int>) -> [String] { r.map { "m\($0)" } }

    /// The chat displayed these messages, then the question is asked and answered.
    func ask(_ m: ConversationViewModel, displayed: [String]) async {
        m.onDisplayed(displayed)
        await m.settle()
        m.askDeleteAll()
    }

    @Test func theQuestionAndTheDelete() async {
        let m = await open(1...3)
        m.onDisplayed(ids(1...3))
        await m.settle()
        #expect(m.state.canDeleteAll)
        m.askDeleteAll()
        #expect(m.state.deletingAll != nil, "nothing yet")
        #expect(messages.deletedConversations.isEmpty)
        m.confirmDeleteAll()
        await m.settle()
        #expect(messages.deletedConversations.map(\.seen) == [["m1", "m2", "m3"]])
        #expect(m.state.deletingAll == nil && m.state.error == nil)
        #expect(held.isEmpty)
        // Nothing is left to delete: no menu.
        #expect(!m.state.canDeleteAll)
    }

    /// Rows laid out while the chat is covered or the app is in the background are not seen yet; they count once it can be
    /// seen again, without a new layout.
    @Test func rowsLaidOutWhileHiddenCountOnceShown() async {
        let m = await open(1...3)
        m.setShown(false)
        m.onDisplayed(ids(1...3))
        await m.settle()
        m.askDeleteAll()
        #expect(m.state.deletingAll == nil, "nothing displayed while covered")
        m.setShown(true)
        await m.settle()
        m.askDeleteAll()
        #expect(m.state.deletingAll?.seen == Set(ids(1...3)))
        m.cancelDeleteAll()
        m.setForeground(false)
        m.onDisplayed(ids(1...3))
        await m.settle()
        m.setForeground(true)
        await m.settle()
        m.askDeleteAll()
        #expect(m.state.deletingAll != nil)
    }

    @Test func cancelDoesNothing() async {
        let m = await open(1...3)
        await ask(m, displayed: ids(1...3))
        m.cancelDeleteAll()
        #expect(m.state.deletingAll == nil)
        m.confirmDeleteAll() // with no question open
        await m.settle()
        #expect(messages.deletedConversations.isEmpty)
        #expect(held == ids(1...3))
    }

    @Test func aMessageThatArrivesWhileTheDialogIsOpenIsNotInIt() async {
        let m = await open(1...3)
        await ask(m, displayed: ids(1...3))
        messages.byConnection["c1", default: []].append(Self.note(4))
        m.confirmDeleteAll()
        await m.settle()
        #expect(messages.deletedConversations.map(\.seen) == [["m1", "m2", "m3"]])
        #expect(held == ["m4"])
    }

    /// Read to its end, the long conversation goes to its last message; one the chat has not displayed is not seen.
    @Test func seenIsWhatTheChatDisplayed() async {
        let m = await open(1...60)
        m.onDisplayed(ids(51...60))
        await m.settle()
        messages.byConnection["c1", default: []].append(Self.note(61)) // held by the app, and not on the screen yet
        m.askDeleteAll()
        m.confirmDeleteAll()
        await m.settle()
        #expect(messages.deletedConversations.map(\.seen) == [Set(ids(1...60))])
        #expect(held == ["m61"])
    }

    /// Until the chat has displayed a message (calls can fill the screen) nothing is seen: no menu that could do nothing.
    @Test func noMenuBeforeAMessageWasDisplayed() async {
        let m = await open(1...3)
        m.onDisplayed(["day-1", "call-1"])
        await m.settle()
        #expect(m.state.messages.count == 3)
        #expect(!m.state.canDeleteAll)
        m.askDeleteAll()
        #expect(m.state.deletingAll == nil, "no question without a menu")
        m.onDisplayed(["m2"])
        await m.settle()
        #expect(m.state.canDeleteAll)
        m.askDeleteAll()
        #expect(m.state.deletingAll?.seen == ["m1", "m2"], "m3 is held and was not displayed")
        // The delete leaves m3 alone, which was not displayed: no entry again, until it is.
        m.confirmDeleteAll()
        await m.settle()
        #expect(held == ["m3"])
        #expect(!m.state.canDeleteAll)
        m.onDisplayed(["m3"])
        await m.settle()
        #expect(m.state.canDeleteAll)
    }

    /// The first load runs or failed: a message that came by itself is no conversation to delete. The load brings the menu.
    @Test func noMenuUntilTheConversationIsLoaded() async {
        messages.unread = ["c1"]
        let m = await open(1...1)
        m.onDisplayed(["m1"])
        await m.settle()
        #expect(!m.state.canDeleteAll)
        messages.unread = []
        #expect(m.state.canDeleteAll)
    }

    @Test func aFailureKeepsEverythingAndSaysSo() async {
        let m = await open(1...3)
        messages.fail["deleteConversation"] = VaultFailure(.noResponse)
        await ask(m, displayed: ids(1...3))
        m.confirmDeleteAll()
        await m.settle()
        #expect(m.state.error == .noResponse)
        #expect(held == ids(1...3))
        // And it can be asked for again.
        #expect(m.state.canDeleteAll)
        m.dismissError()
        m.askDeleteAll()
        #expect(m.state.deletingAll != nil)
    }

    @Test func anEmptyChatHasNoMenu() async {
        let m = await open([Int]())
        m.onDisplayed(["day-1"])
        await m.settle()
        #expect(!m.state.canDeleteAll)
    }

    /// A read put m30 above what was displayed: the tap says that the chat changed and goes there; then the question comes.
    @Test func aMessagePutAboveIsLookedAtFirst() async {
        let m = await open(Array(1...60).filter { $0 != 30 })
        m.onDisplayed(ids(51...60))
        await m.settle()
        messages.above = ["m30"]
        messages.byConnection["c1"] = (1...60).map(Self.note)
        m.askDeleteAll()
        #expect(m.state.deletingAll == nil)
        #expect(m.state.error == .conflict && m.state.lookAt == "m30")
        // The chat scrolled to it and it was displayed.
        m.onDisplayed(["m30"])
        await m.settle()
        m.onLookedAt("m30")
        #expect(messages.above.isEmpty)
        #expect(m.state.lookAt == nil, "the scroll was once")
        m.dismissError()
        m.askDeleteAll()
        #expect(m.state.deletingAll != nil)
        m.confirmDeleteAll()
        await m.settle()
        #expect(messages.deletedConversations.first?.seen.count == 60)
    }

    /// The vault's list had such a message only when the delete was asked for: the conflict's text and the same scroll.
    @Test func afterAConflictTheChatGoesToWhatIsNew() async {
        let m = await open(Array(1...60).filter { $0 != 30 })
        m.onDisplayed(ids(51...60))
        await m.settle()
        messages.fail["deleteConversation"] = VaultFailure(.conflict)
        m.askDeleteAll()
        messages.above = ["m30"]
        messages.byConnection["c1"] = (1...60).map(Self.note)
        m.confirmDeleteAll()
        await m.settle()
        #expect(m.state.error == .conflict && m.state.lookAt == "m30")
        #expect(held.count == 60)
        #expect(messages.deletedConversations.isEmpty)
    }
}
