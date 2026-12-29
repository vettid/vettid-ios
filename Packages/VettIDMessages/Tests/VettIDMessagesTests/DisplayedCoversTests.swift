import Foundation
import Testing
import VettIDData
import VettIDDataTesting
@testable import VettIDMessages

/// Rows laid out under a cover are not seen: they count once it is gone. The covers are the ones that keep the arrivals
/// unannounced and unread messages unmarked (the app lock, the owner check, the camera, the prepared photos, the photo picker,
/// a call, another screen, the background; ``ReadWhenSeeableTests`` has the marking). A delete never goes through a message
/// the member could not see.
@MainActor
@Suite struct DisplayedCoversTests {
    let messages = FakeMessages()
    let connections = FakeConnections()

    init() {
        connections.connections = [Samples.connection("c1", first: "Sam")]
        messages.connections = connections.connections
        messages.byConnection = ["c1": (1...3).map { Samples.message("m\($0)", read: true) }]
    }

    func open() async -> ConversationViewModel {
        let m = ConversationViewModel(connectionID: "c1", messages: messages, connections: connections)
        await m.settle()
        m.setForeground(true)
        m.setShown(true)
        return m
    }

    /// [cover] goes over the chat, rows are laid out, the cover goes: nothing before, everything after.
    func check(_ name: String, _ on: (ConversationViewModel) -> Void, _ off: (ConversationViewModel) -> Void) async {
        let m = await open()
        on(m)
        m.onDisplayed(["m1", "m2", "m3"])
        await m.settle()
        #expect(!m.state.canDeleteAll, "\(name): not seen under the cover")
        m.askDeleteAll()
        #expect(m.state.deletingAll == nil, "\(name): no question")
        off(m)
        await m.settle()
        #expect(m.state.canDeleteAll, "\(name): seen once uncovered")
    }

    @Test func theAppLockOrTheOwnerCheck() async { await check("app cover", { $0.setCovered(true) }, { $0.setCovered(false) }) }
    @Test func theOwnersDailyCheckOrTheCallWindow() async {
        await check("overlaid", { $0.setCovered(false, overlaid: true) }, { $0.setCovered(false) })
    }

    /// The cover is told in the same update as the layout, after the rows: they were not seen.
    @Test func rowsLaidOutInTheUpdateThatBringsACoverAreNotSeen() async {
        let m = await open()
        m.onDisplayed(["m1", "m2", "m3"])
        m.setCovered(true)
        await m.settle()
        #expect(!m.state.canDeleteAll)
        m.setCovered(false)
        await m.settle()
        #expect(m.state.canDeleteAll, "counted once the cover is gone")
    }

    /// Rows staged, the cover comes, a newer layout is reported under it, the cover goes: only the newer rows count.
    @Test func aNewerHiddenLayoutWinsOverOneStagedBeforeTheCover() async {
        let m = await open()
        m.onDisplayed(["m3"]) // staged: the old layout
        m.setCovered(true)
        m.onDisplayed(["m1"]) // laid out under the cover, before the staged turn: the new one
        await m.settle()
        #expect(!m.state.canDeleteAll)
        m.setCovered(false)
        await m.settle()
        m.askDeleteAll()
        #expect(m.state.deletingAll?.seen == ["m1"], "m3 was not on screen any more")
    }

    @Test func theCamera() async { await check("camera", { $0.startCapture() }, { $0.stopCapture() }) }
    @Test func thePreparedPhotos() async {
        await check("photos", { $0.local.photoDraft = PhotoDraft(preparing: true) }, { $0.local.photoDraft = nil })
    }
    @Test func thePhotoPicker() async { await check("picker", { $0.setPicking(true) }, { $0.setPicking(false) }) }
    @Test func aCall() async {
        await check("call", { $0.local.callAvailability = .inCall }, { $0.local.callAvailability = .ready })
    }
    @Test func anotherScreenOverTheChat() async { await check("screen", { $0.setShown(false) }, { $0.setShown(true) }) }
    @Test func theBackground() async { await check("background", { $0.setForeground(false) }, { $0.setForeground(true) }) }

    @Test func nothingCoveringCountsAtOnce() async {
        let m = await open()
        m.onDisplayed(["m1"])
        await m.settle()
        #expect(m.state.canDeleteAll)
    }
}
