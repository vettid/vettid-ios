import Foundation
import Testing
import VettIDApprovals
@testable import VettIDApprovalsUI
@testable import VettIDData

// Texts and fixtures stay on one line each.
// swiftlint:disable line_length

/// ANDROID-PLAN 0.1.138 AA9: a run's member folder and files on its approval screen, as rows. Mirrors vettid-android's
/// `AgentWayScreenTest` AA9 cases (the scroll gate's key is in `WayLogicTests`).
@Suite struct WayRowsFilesTests {
    let bot = AccountNames.isolate("Build bot")
    let workEntry = RunFolder(path: "/home/me/work", write: false)
    let outEntry = RunFolder(path: "/home/me/out", write: true)
    /// A program with no advice of its own (git would add the #636 line first).
    let plain = "/usr/local/bin/report"

    func base(cwd: String? = nil, flags: Set<RunFlag> = []) -> ItemRun {
        ItemRun(
            itemID: "i1", fieldID: "f1", program: plain, sha256: WayRowsTests.sha, argv: [plain], cwd: cwd, how: .env, name: "GH_TOKEN", env: [],
            flags: flags, previousSha256: nil, previousPath: nil, replaces: nil
        )
    }

    func folderRun() -> ItemRun {
        var r = base(cwd: "/home/me/work/src", flags: [.memberFolder])
        r.cwdEntry = workEntry
        return r
    }

    func filesRun(output: Bool = true) -> ItemRun {
        var r = base(flags: [.memberFiles])
        r.inputs = [RunInput(path: "/home/me/docs/report.pdf", size: 2_048)]
        if output { r.output = RunOutput(folder: "/home/me/out/run1", names: ["result.csv"], entry: outEntry) }
        return r
    }

    func twoFiles() -> ItemRun {
        var r = filesRun()
        r.inputs = [RunInput(path: "/home/me/docs/report.pdf", size: 2_048), RunInput(path: "/home/me/data/notes.txt", size: 900)]
        r.output = RunOutput(folder: "/home/me/out/run1", names: ["result.csv", "log.txt"], entry: outEntry)
        return r
    }

    func rows(_ r: ItemRun) -> [WayRow] { WayRows.rows(.run(r, item: "GitHub token", field: "Token"), who: bot, whoInline: bot, expired: false) }

    func parts(_ rows: [WayRow]) -> [WayPart] { rows.flatMap(\.parts) }

    func line(_ rows: [WayRow], _ tag: String) -> String? {
        for p in parts(rows) { if case .line(let t, let g, _, _, _) = p, g == tag { return t } }
        return nil
    }

    func box(_ rows: [WayRow], _ tag: String) -> String? {
        for p in parts(rows) { if case .box(let t, let g) = p, g == tag { return t } }
        return nil
    }

    func inline(_ s: String) -> String { ShownString.inline(s, empty: "(empty)") }

    @Test func aRunInAMemberFolderShowsItsEntryAndWarning() {
        let r = rows(folderRun())
        let warn = "This runs in a folder of yours. The agent can change what is in it, and the program runs what it finds there."
        #expect(line(r, "agent_way_folder") == "Folder: \(inline("/home/me/work")) · Read only")
        #expect(box(r, "agent_way_cwd") == "/home/me/work/src")
        #expect(line(r, "agent_way_warning_top_0") == warn && line(r, "agent_way_warning_end_0") == warn)
        #expect(r.last?.id == "warn_end_0")
        // The entry sits under "Runs in", with the cwd.
        #expect(r.first { $0.id == "cwd" }?.tags == ["agent_way_cwd", "agent_way_folder"])
        var write = folderRun()
        write.cwdEntry = RunFolder(path: "/home/me/work", write: true)
        #expect(line(rows(write), "agent_way_folder") == "Folder: \(inline("/home/me/work")) · Can change files")
        // A run without a member folder shows none.
        #expect(line(rows(base()), "agent_way_folder") == nil && line(rows(base()), "agent_way_warning_top_0") == nil)
    }

    @Test func aRunWithFilesShowsWhatIsCopiedInAndBack() {
        let r = rows(filesRun())
        let warn = "Files saved to \(inline("/home/me/out/run1")) are new copies; nothing there is overwritten. A file that held the secret is changed before it is copied back."
        #expect(line(r, "agent_way_warning_top_0") == warn)
        #expect(parts(r).contains(.heading("Copied in, read only:")))
        #expect(line(r, "agent_way_input_0") == "\(inline("report.pdf")) · 2.0 KB")
        #expect(box(r, "agent_way_input_folder_0") == "/home/me/docs")
        #expect(parts(r).contains(.heading("Copied back to \(inline("/home/me/out/run1")) when it ends:")))
        #expect(line(r, "agent_way_output_entry") == "Folder: \(inline("/home/me/out")) · Can change files")
        #expect(box(r, "agent_way_output_0") == "result.csv")
        #expect(line(r, "agent_way_warning_end_0") == warn)
        #expect(line(r, "agent_way_folder") == nil)
    }

    /// Every input's name, size and folder and each name copied back, with two of each.
    @Test func everyInputAndEveryNameIsShown() {
        let r = rows(twoFiles())
        #expect(line(r, "agent_way_input_0") == "\(inline("report.pdf")) · 2.0 KB" && box(r, "agent_way_input_folder_0") == "/home/me/docs")
        #expect(line(r, "agent_way_input_1") == "\(inline("notes.txt")) · 900 bytes" && box(r, "agent_way_input_folder_1") == "/home/me/data")
        #expect(box(r, "agent_way_output_0") == "result.csv" && box(r, "agent_way_output_1") == "log.txt")
        #expect(line(r, "agent_way_input_2") == nil && box(r, "agent_way_output_2") == nil)
    }

    /// An input's name is escaped as an argument is (the string rule's inline form).
    @Test func anInputsNameIsEscapedByTheStringRule() {
        var r = filesRun()
        r.inputs = [RunInput(path: "/home/me/a b .txt", size: 1)]
        #expect(line(rows(r), "agent_way_input_0") == "\(inline("a b .txt")) · 1 byte")
    }

    /// Inputs only: nothing is copied back, so neither that line nor its warning.
    @Test func inputsOnlyHaveNoCopyBack() {
        let r = rows(filesRun(output: false))
        #expect(line(r, "agent_way_input_0") != nil)
        #expect(!parts(r).contains { if case .heading(let t) = $0 { t.contains("when it ends:") } else { false } })
        #expect(line(r, "agent_way_warning_top_0") == nil && line(r, "agent_way_output_entry") == nil)
    }

    /// Both flags: the folder's warning first, then the files'.
    @Test func aFolderAndFilesShowBothWarningsInOrder() {
        var r = filesRun()
        r.flags = [.memberFolder, .memberFiles]
        r.cwd = "/home/me/work"
        r.cwdEntry = workEntry
        let rs = rows(r)
        #expect(line(rs, "agent_way_warning_top_0")?.hasPrefix("This runs in a folder of yours.") == true)
        #expect(line(rs, "agent_way_warning_top_1")?.hasPrefix("Files saved to") == true)
        #expect(line(rs, "agent_way_warning_end_1") == line(rs, "agent_way_warning_top_1"))
    }
}

// swiftlint:enable line_length
