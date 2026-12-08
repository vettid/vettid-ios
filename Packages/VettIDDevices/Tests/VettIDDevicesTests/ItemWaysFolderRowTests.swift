import Foundation
import Testing
@testable import VettIDData
@testable import VettIDDevices

/// AA9: a folder row's write line and the write switch, and the pages that hold the swipe back, pinned without the simulator.
@Suite struct ItemWaysFolderRowTests {
    private let readOnly = RunFolder(path: "/home/al/src", write: false)
    private let writable = RunFolder(path: "/home/al/out", write: true)

    @Test func theLineAndTheSwitchFollowTheWritePermission() {
        #expect(ItemWaysFolderRow.writeLine(readOnly) == "Read only")
        #expect(ItemWaysFolderRow.writeLine(writable) == "Can change files")
        #expect(ItemWaysFolderRow.writeLine(readOnly) == ItemWaysStrings.waysFolderReadOnly)
        #expect(ItemWaysFolderRow.writeLine(writable) == ItemWaysStrings.waysFolderCanChange)
        #expect(!ItemWaysFolderRow.isWarning(readOnly))
        #expect(ItemWaysFolderRow.isWarning(writable))
        #expect(!ItemWaysFolderRow.writeChecked(readOnly))
        #expect(ItemWaysFolderRow.writeChecked(writable))
    }

    @Test func anOpenProgramOrFolderBlocksTheBackGesture() {
        var s = ItemWaysState()
        #expect(!s.blocksBack)
        s.openFolder = 0
        #expect(s.blocksBack)
        s.openFolder = nil
        s.openProgram = 0
        #expect(s.blocksBack)
        s.openFolder = 1
        #expect(s.blocksBack)
        s.openProgram = nil
        s.openFolder = nil
        #expect(!s.blocksBack)
    }

    /// A reading this page cannot edit closes an open folder's page, as it closes an open program's.
    @Test func aReadOnlyReadingClearsTheOpenFolder() {
        let json = #"{"agent_id":"a1","item_id":"i1","version":2,"ways":["use","run"],"#
            + #""run":{"programs":[],"each":true,"folders":[{"path":"/home/al/src","write":false}]}}"#
        var s = ItemWaysState()
        s.read = ItemWaysRules.one(Array(json.utf8))
        s.draft = s.read?.ways
        s.openFolder = 0
        s.openProgram = 0
        let readOnlyReading = ItemWaysRead(agentID: "a1", itemID: "i1", ways: nil, rawWays: ["use", "run"])
        #expect(readOnlyReading.readOnly)
        let after = s.afterRead(readOnlyReading, force: false, keep: false, before: s.draft)
        #expect(after.draft == nil && after.openFolder == nil && after.openProgram == nil)
    }
}
