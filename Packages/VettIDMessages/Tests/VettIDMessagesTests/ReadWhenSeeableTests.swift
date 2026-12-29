import Foundation
import Testing
import VettIDData
import VettIDDataTesting
@testable import VettIDMessages

/// An incoming message is marked read (the sender sees "Read") only while the chat can be seen: under every cover an unread
/// message is not marked, and once the cover is gone it is marked exactly once. Mirrors vettid-android #534.
@MainActor
@Suite struct ReadWhenSeeableTests {
    let messages = FakeMessages()
    let connections = FakeConnections()

    init() {
        connections.connections = [Samples.connection("c1", first: "Sam")]
        messages.connections = connections.connections
        messages.byConnection = ["c1": []]
    }

    private var marks: Int { messages.calls.filter { $0 == "markRead:c1" }.count }

    /// [cover] is over the chat when it is opened and a message is there; another arrives under it; the cover goes.
    func check(_ name: String, _ on: (ConversationViewModel) -> Void, _ off: (ConversationViewModel) -> Void) async {
        let m = ConversationViewModel(connectionID: "c1", messages: messages, connections: connections)
        await m.settle()
        m.setForeground(true)
        on(m)
        m.setShown(true)
        messages.byConnection["c1", default: []].append(Samples.message("m1"))
        await m.settle()
        messages.byConnection["c1", default: []].append(Samples.message("m2"))
        await m.settle()
        #expect(marks == 0, "\(name): nothing is marked under the cover")
        #expect(m.state.messages.allSatisfy { !$0.read }, "\(name): not read")
        off(m)
        await m.settle()
        #expect(marks == 1, "\(name): marked once the cover is gone")
        #expect(m.state.messages.allSatisfy { $0.read }, "\(name): read")
        // Nothing more once it is all marked.
        off(m)
        await m.settle()
        #expect(marks == 1, "\(name): no second mark")
    }

    @Test func theAppLockOrTheOwnerCheck() async { await check("app cover", { $0.setCovered(true) }, { $0.setCovered(false) }) }
    @Test func theOwnersDailyCheckOrTheCallWindow() async {
        await check("overlaid", { $0.setCovered(false, overlaid: true) }, { $0.setCovered(false) })
    }
    @Test func theCamera() async { await check("camera", { $0.startCapture() }, { $0.stopCapture() }) }
    @Test func thePreparedPhotos() async {
        await check("photos", { $0.local.photoDraft = PhotoDraft(preparing: true) }, { $0.local.photoDraft = nil })
    }
    @Test func thePhotoPicker() async { await check("picker", { $0.setPicking(true) }, { $0.setPicking(false) }) }
    @Test func aCall() async {
        await check("call", { $0.local.callAvailability = .inCall }, { $0.local.callAvailability = .ready })
    }
    @Test func theBackground() async { await check("background", { $0.setForeground(false) }, { $0.setForeground(true) }) }

    /// Another screen over the chat: shown again marks.
    @Test func anotherScreenOverTheChat() async {
        let m = ConversationViewModel(connectionID: "c1", messages: messages, connections: connections)
        await m.settle()
        m.setShown(true)
        m.setShown(false)
        messages.byConnection["c1"] = [Samples.message("m1")]
        await m.settle()
        #expect(marks == 0)
        m.setShown(true)
        await m.settle()
        #expect(marks == 1)
    }

    /// A cover that comes while a mark is under way marks nothing more; what arrived under it is marked once it is gone.
    @Test func aCoverDuringAMarkHoldsTheNext() async {
        let slow = SlowReads()
        slow.connections = connections.connections
        slow.byConnection = ["c1": [Samples.message("m1")]]
        let m = ConversationViewModel(connectionID: "c1", messages: slow, connections: connections)
        await m.settle()
        m.setShown(true)
        #expect(await eventually { slow.started == 1 })
        m.setCovered(true)
        slow.byConnection["c1", default: []].append(Samples.message("m2"))
        slow.release()
        for _ in 0..<20 { await Task.yield() }
        #expect(slow.started == 1, "nothing more under the cover")
        #expect(slow.byConnection["c1"]?.allSatisfy { !$0.read } == true, "the cover during the wait stopped the mark")
        m.setCovered(false)
        #expect(await eventually { slow.started == 2 })
        slow.release()
        await m.settle()
        #expect(slow.started == 2 && slow.byConnection["c1"]?.allSatisfy(\.read) == true)
    }

    /// A cover that comes in the same turn as the showing: the launched mark is not sent; the cover going sends it once.
    @Test func aCoverInTheTurnOfTheShowingMarksNothing() async {
        let m = ConversationViewModel(connectionID: "c1", messages: messages, connections: connections)
        await m.settle()
        messages.byConnection["c1"] = [Samples.message("m1")]
        m.setShown(true)
        m.setCovered(true)
        await m.settle()
        #expect(marks == 0)
        m.setCovered(false)
        await m.settle()
        #expect(marks == 1)
    }

    /// The same for the photo picker: it closes and a cover comes in one turn.
    @Test func aCoverInTheTurnThePickerClosesMarksNothing() async {
        let m = ConversationViewModel(connectionID: "c1", messages: messages, connections: connections)
        await m.settle()
        m.setPicking(true)
        m.setShown(true)
        messages.byConnection["c1"] = [Samples.message("m1")]
        await m.settle()
        #expect(marks == 0)
        m.setPicking(false)
        m.setCovered(true)
        await m.settle()
        #expect(marks == 0)
        m.setCovered(false)
        await m.settle()
        #expect(marks == 1)
    }

    /// A failed mark is not tried again by a keystroke, a caption or the history: only by a cover going, an arrival or a showing.
    @Test func aFailedMarkIsNotRetriedByTyping() async {
        messages.byConnection["c1"] = [Samples.message("m1")]
        messages.fail["markRead"] = VaultFailure(.network)
        let m = ConversationViewModel(connectionID: "c1", messages: messages, connections: connections)
        await m.settle()
        m.setShown(true)
        await m.settle()
        #expect(marks == 1)
        for text in ["a", "ab", "abc"] { m.setDraft(text) }
        await m.settle()
        #expect(marks == 1, "no retry on each keystroke")
        m.startCapture()
        m.stopCapture()
        await m.settle()
        #expect(marks == 2 && m.state.messages.allSatisfy { $0.read }, "a cover going retries")
    }

    /// A cover that went while a mark was under way, and that mark then fails: it is tried once more.
    @Test func aMarkThatFailsAfterACoverWentIsTriedAgain() async {
        let slow = SlowReads()
        slow.connections = connections.connections
        slow.byConnection = ["c1": [Samples.message("m1")]]
        let m = ConversationViewModel(connectionID: "c1", messages: slow, connections: connections)
        await m.settle()
        m.setShown(true)
        #expect(await eventually { slow.started == 1 })
        m.setCovered(true)
        m.setCovered(false)
        slow.failNext = true
        slow.release()
        #expect(await eventually { slow.started == 2 }, "tried once more")
        slow.release()
        await m.settle()
        #expect(slow.byConnection["c1"]?.allSatisfy { $0.read } == true)
    }

    /// The app lock is read live: it covers in the update that brings the app to the front, before the screen tells.
    @Test func theLiveLockHoldsTheMark() async {
        let locked = Flag()
        let m = ConversationViewModel(connectionID: "c1", messages: messages, connections: connections, isLocked: { locked.on })
        await m.settle()
        locked.on = true
        messages.byConnection["c1"] = [Samples.message("m1")]
        m.setShown(true)
        await m.settle()
        #expect(marks == 0)
        locked.on = false
        m.setCovered(false)
        await m.settle()
        #expect(marks == 1)
    }
}

@MainActor private final class Flag { var on = false }
