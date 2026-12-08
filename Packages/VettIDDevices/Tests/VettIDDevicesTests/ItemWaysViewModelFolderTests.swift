import Foundation
import Testing
@testable import VettIDData
import VettIDDataTesting
@testable import VettIDDevices

// Fixtures stay on one line each.
// swiftlint:disable line_length

/// ANDROID-PLAN 0.1.138 AA9: the run binding's folders on the item's page. Mirrors vettid-android `ItemWaysViewModelTest`'s AA9
/// cases.
extension ItemWaysViewModelTests {
    var withFolders: String {
        #"{"agent_id":"a1","item_id":"i1","version":4,"ways":["use","run"],"run":{"programs":[{"program":"git","env":[]}],"each":true,"folders":[{"path":"/home/al/work","write":false}]}}"#
    }

    /// No folders section, and nothing added, without the vault's `run.folders`; a new run binding has none either.
    @Test func foldersOnlyWhenTheVaultSentThem() async {
        repo.current = #"{"agent_id":"a1","item_id":"i1","version":1,"ways":["use","run"],"run":{"programs":[],"each":true}}"#
        let m = await vm()
        #expect(m.state.draft?.run != nil && m.state.draft?.run?.folders == nil)
        #expect(m.state.shownFolders == nil)
        m.setFolderInput("/home/al/work")
        m.addFolder()
        #expect(m.state.draft?.run?.folders == nil)
        #expect(!m.state.dirty)

        repo.current = #"{"agent_id":"a1","item_id":"i1","version":1,"ways":["use"]}"#
        let n = await vm()
        n.setRun(true)
        #expect(n.state.draft?.run != nil && n.state.draft?.run?.folders == nil)
        #expect(n.state.shownFolders == nil)
    }

    /// A folder is added read only; adding it widens (the password at Save), removing it narrows.
    @Test func aFolderIsAddedReadOnly() async {
        repo.current = withFolders
        let m = await vm()
        #expect(m.state.shownFolders == [RunFolder(path: "/home/al/work", write: false)])
        m.setFolderInput("/home/al/docs")
        #expect(m.state.holdsInput)
        m.addFolder()
        let s = m.state
        #expect(s.draft?.run?.folders?.last == RunFolder(path: "/home/al/docs", write: false))
        #expect(s.folderInput.isEmpty)
        #expect(ItemWaysRules.widens(s.read?.ways, s.draft ?? ItemWays(agentID: "", itemID: "")))
        m.save()
        await m.settle()
        #expect(repo.saves.count == 1 && repo.saves.first?.next.run?.folders?.count == 2)

        m.removeFolder(1)
        #expect(!ItemWaysRules.widens(m.state.read?.ways, m.state.draft ?? ItemWays(agentID: "", itemID: "")))
    }

    /// Each refusal keeps the typed text and adds nothing.
    @Test func aRefusedFolderIsNotAdded() async {
        repo.current = withFolders
        let m = await vm()
        let cases: [(String, FolderProblem)] = [
            ("home/al", .notFullPath),
            ("/", .wholeDrive),
            ("/home/al/Work", .duplicate),
            ("/home/al/work/sub", .nested),
            ("/home/al/...", .dotsOnly),
        ]
        for (path, problem) in cases {
            m.setFolderInput(path)
            m.addFolder()
            #expect(m.state.folderProblem == problem, Comment(rawValue: path))
            #expect(m.state.folderInput == path)
            #expect(m.state.draft?.run?.folders?.count == 1)
            m.setFolderInput("")
            #expect(m.state.folderProblem == nil)
        }
    }

    /// At 16 folders a seventeenth is refused.
    @Test func aSeventeenthFolderIsRefused() async {
        let sixteen = (1...16).map { #"{"path":"/f\#($0)","write":false}"# }.joined(separator: ",")
        repo.current = #"{"agent_id":"a1","item_id":"i1","version":3,"ways":["use","run"],"run":{"programs":[],"each":true,"folders":[\#(sixteen)]}}"#
        let m = await vm()
        #expect(m.state.shownFolders?.count == 16)
        m.setFolderInput("/g")
        m.addFolder()
        #expect(m.state.folderProblem == .tooMany)
        #expect(m.state.draft?.run?.folders?.count == 16)
    }

    /// The folder's page: its switch turns write on (a widening) and off; Remove closes the page; it counts as busy.
    @Test func theFoldersPage() async {
        repo.current = withFolders
        let m = await vm()
        m.openFolder(5)
        #expect(m.state.openFolder == nil)
        m.openFolder(0)
        #expect(m.state.openFolder == 0)
        #expect(m.state.busy)
        m.setFolderWrite(0, true)
        #expect(m.state.draft?.run?.folders?[0].write == true)
        #expect(ItemWaysRules.widens(m.state.read?.ways, m.state.draft ?? ItemWays(agentID: "", itemID: "")))
        m.setFolderWrite(0, false)
        #expect(!m.state.dirty)
        m.removeFolder(0)
        #expect(m.state.openFolder == nil)
        #expect(m.state.draft?.run?.folders == [])
        m.openFolder(0)
        #expect(m.state.openFolder == nil, "no folder left to open")
        repo.current = withFolders
        let n = await vm()
        n.openFolder(0)
        n.closeFolder()
        #expect(n.state.openFolder == nil && !n.state.busy)
    }

    /// A fresh read closes an open folder's page; Run turned off and on again keeps an (empty) folders list.
    @Test func aReadClosesTheFolderAndRunKeepsItsFolders() async {
        repo.current = withFolders
        let m = await vm()
        m.openFolder(0)
        m.load()
        await m.settle()
        #expect(m.state.openFolder == nil)
        m.setRun(false)
        m.confirm()
        #expect(m.state.draft?.run == nil)
        m.setRun(true)
        #expect(m.state.draft?.run?.folders == [])
        #expect(m.state.shownFolders == [])
    }

    /// Folders the vault would refuse make the page read only: no draft, so no folders section and nothing to add to.
    @Test func refusedFoldersMakeThePageReadOnly() async {
        repo.current = #"{"agent_id":"a1","item_id":"i1","version":4,"ways":["use","run"],"run":{"programs":[],"each":true,"folders":[{"path":"/home/al","write":false},{"path":"/home/al/work","write":true}]}}"#
        let m = await vm()
        #expect(m.state.readOnly)
        #expect(m.state.read?.answerHasFolders == true)
        #expect(m.state.shownFolders == nil)
        m.setFolderInput("/srv/x")
        m.addFolder()
        #expect(m.state.draft == nil)
    }
}
// swiftlint:enable line_length
