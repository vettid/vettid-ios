import Foundation
import Testing
import VettIDCrypto
@testable import VettIDData

// Event bodies and fixtures stay on one line each.
// swiftlint:disable line_length

private let sha = String(repeating: "1a2b3c4d5e6f7a8b", count: 4)
private let runBody = #"{"op":"item.run","item_id":"i1","field_id":"f1","program":"/usr/bin/git","sha256":"\#(sha)","argv":["git","push","origin"],"how":"env","name":"GH_TOKEN","env":{"GIT_DIR":"/tmp/x","A":"b"}}"#

/// JSON text of two backslashes: one backslash once read.
private let bs2 = #"\\"#

private func held(_ change: (String) -> String, top: String) throws -> HeldApproval {
    let a = try StrictJson.parseObject(Array(#"{"approval_id":"h1","device_id":"A","role":"agent","name":"Bot","type":"agent.request","body":\#(change(runBody)),"exp":"2026-11-02T12:05:00.000Z"\#(top)}"#.utf8))
    guard case .device(let d)? = ApprovalParser.parse("approval.pending", a, at: Date()) else { throw CocoaError(.featureUnsupported) }
    return try #require(d.held)
}

private func run(_ change: @escaping (String) -> String = { $0 }, _ top: String = "") throws -> HeldApproval { try held(change, top: top) }

private func itemRun(_ h: HeldApproval) throws -> ItemRun {
    guard case .itemRun(let r) = h else { throw CocoaError(.featureUnsupported) }
    return r
}

private let inFolder = #","flags":["member_folder"],"folders":{"cwd":{"path":"/home/me/work","write":false}}"#
private let inputsOnly = #","flags":["member_files"],"folders":{}"#
private let oneInput = #"[{"path":"/home/me/docs/report.pdf","size":2048}]"#
private let anOutput = #"{"folder":"/home/me/out/run1","names":["result.csv"]}"#
private let outEntry = #""output":{"path":"/home/me/out","write":true}"#
private let outFiles = #","flags":["member_files"],"folders":{\#(outEntry)}"#

private func withCwd(_ cwd: String) -> (String) -> String {
    { $0.replacingOccurrences(of: #""how":"env""#, with: #""cwd":"\#(cwd)","how":"env""#) }
}

private func withFiles(_ inputs: String? = nil, output: String? = nil) -> (String) -> String {
    let extra = [inputs.map { #""inputs":\#($0)"# }, output.map { #""output":\#($0)"# }].compactMap { $0 }.joined(separator: ",")
    return { $0.replacingOccurrences(of: #""how":"env""#, with: #"\#(extra),"how":"env""#) }
}

private func fileOf(_ path: String, _ size: Int = 1) -> String { #"[{"path":"\#(path)","size":\#(size)}]"# }

/// ANDROID-PLAN 0.1.138 AA9: a run's member folder and files, read strictly from the approval. Mirrors vettid-android
/// `HeldRequestsTest`'s AA9 cases.
@Suite struct AgentApprovalsPlacesTests {
    @Test func aRunInAMemberFolderReadsItsEntry() throws {
        let r = try itemRun(run(withCwd("/home/me/work/src"), inFolder))
        #expect(r.cwdEntry == RunFolder(path: "/home/me/work", write: false))
        #expect(r.cwd == "/home/me/work/src")
        #expect(!r.hasCwd, "judged by the approval's own entry, not the settings")
        #expect(try itemRun(run(withCwd("/home/me/work"), inFolder)).cwd == "/home/me/work")
        // A cwd without member_folder is still judged by the settings.
        #expect(try itemRun(run(withCwd("/home/me"), "")).hasCwd)
    }

    @Test func aRunWithFilesReadsTheInputsAndTheOutput() throws {
        let r = try itemRun(run(withFiles(oneInput, output: anOutput), outFiles))
        #expect(r.inputs == [RunInput(path: "/home/me/docs/report.pdf", size: 2048)])
        #expect(r.inputs[0].name == "report.pdf" && r.inputs[0].folder == "/home/me/docs")
        #expect(r.output == RunOutput(folder: "/home/me/out/run1", names: ["result.csv"], entry: RunFolder(path: "/home/me/out", write: true)))
        #expect(r.cwdEntry == nil)
        // Inputs only: `folders` is {} and no output.
        let i = try itemRun(run(withFiles(oneInput), inputsOnly))
        #expect(i.inputs.count == 1 && i.output == nil)
        // An empty `inputs` is deny only (AA8 "Fail closed"), flagged or not.
        #expect(try run(withFiles("[]")) == .unshown)
        #expect(try run(withFiles("[]", output: anOutput), outFiles) == .unshown)
        // Both flags, a folder and files.
        let both = try itemRun(run(
            { withFiles(oneInput, output: anOutput)(withCwd("/home/me/work")($0)) },
            #","flags":["member_folder","member_files"],"folders":{"cwd":{"path":"/home/me/work","write":false},\#(outEntry)}"#
        ))
        #expect(both.cwdEntry?.path == "/home/me/work" && both.output?.entry.path == "/home/me/out")
    }

    /// ANDROID-PLAN 0.1.138 AA9: each malformed or contradicting case is deny only.
    @Test func aRunsFoldersFailClosed() throws {
        let cases: [(String, HeldApproval)] = try [
            ("member_folder without cwd", run({ $0 }, inFolder)),
            ("member_folder without folders", run(withCwd("/home/me/work"), #","flags":["member_folder"]"#)),
            ("member_folder without folders.cwd", run(withCwd("/home/me/work"), #","flags":["member_folder"],"folders":{}"#)),
            ("folders.cwd without member_folder", run(withFiles(oneInput), #","flags":["member_files"],"folders":{"cwd":{"path":"/home/me/work","write":false}}"#)),
            ("a cwd outside its entry", run(withCwd("/home/me/other"), inFolder)),
            ("a cwd beside its entry by text prefix", run(withCwd("/home/me/work2"), inFolder)),
            ("a cwd differing by case", run(withCwd("/home/me/Work"), inFolder)),
            ("a cwd with a dot-dot", run(withCwd("/home/me/work/../../etc"), inFolder)),
            ("a cwd with a trailing separator", run(withCwd("/home/me/work/"), inFolder)),
            ("a cwd with an empty element", run(withCwd("/home/me/work//x"), inFolder)),
            ("a cwd that is not absolute", run(withCwd("\(bs2)home\(bs2)me\(bs2)work"), inFolder)),
        ]
        for (why, h) in cases { #expect(h == .unshown, Comment(rawValue: why)) }
        #expect(cases.count == 11)
    }

    /// Entries, `folders` and the files, each malformed or contradicting case.
    @Test func aRunsFilesAndEntriesFailClosed() throws {
        let manyPaths = "[" + (1...5).map { #"{"path":"/home/me/\#(String(repeating: "d", count: 3300))/f\#($0)","size":1}"# }.joined(separator: ",") + "]"
        let seventeen = "[" + (1...17).map { #"{"path":"/home/me/f\#($0)","size":1}"# }.joined(separator: ",") + "]"
        let fiveBig = "[" + (1...5).map { #"{"path":"/home/me/f\#($0)","size":16777216}"# }.joined(separator: ",") + "]"
        let names17 = (1...17).map { "\"f\($0)\"" }.joined(separator: ",")
        let entryOnly = #","flags":["member_folder"],"folders":{"cwd":{"path":"/home/me/work","write":false"#
        let cases: [(String, HeldApproval)] = try [
            ("folders.cwd on a plain run", run({ $0 }, #","folders":{"cwd":{"path":"/home/me/work","write":false}}"#)),
            ("folders on a plain run", run({ $0 }, #","folders":{}"#)),
            ("input paths over 16,384 bytes", run(withFiles(manyPaths), inputsOnly)),
            ("a cwd without member_folder beside files", run({ withFiles(oneInput)(withCwd("/home/me/work")($0)) }, inputsOnly)),
            ("an entry without write", run(withCwd("/home/me/work"), #","flags":["member_folder"],"folders":{"cwd":{"path":"/home/me/work"}}"#)),
            ("an entry with a string write", run(withCwd("/home/me/work"), #","flags":["member_folder"],"folders":{"cwd":{"path":"/home/me/work","write":"no"}}"#)),
            ("an entry at the root", run(withCwd("/home"), #","flags":["member_folder"],"folders":{"cwd":{"path":"/","write":false}}"#)),
            ("an unknown entry member", run(withCwd("/home/me/work"), entryOnly + #","x":1}}"#)),
            ("an unknown folders member", run(withCwd("/home/me/work"), entryOnly + #"},"x":{}}"#)),
            ("member_files without files", run({ $0 }, inputsOnly)),
            ("files without member_files", run(withFiles(oneInput), #","folders":{}"#)),
            ("member_files without folders", run(withFiles(oneInput), #","flags":["member_files"]"#)),
            ("an output without folders.output", run(withFiles(output: anOutput), inputsOnly)),
            ("folders.output without an output", run(withFiles(oneInput), outFiles)),
            ("an output entry that is read only", run(withFiles(output: anOutput), #","flags":["member_files"],"folders":{"output":{"path":"/home/me/out","write":false}}"#)),
            ("an output folder outside its entry", run(withFiles(output: #"{"folder":"/home/me/elsewhere","names":["a"]}"#), outFiles)),
            ("no output names", run(withFiles(output: #"{"folder":"/home/me/out","names":[]}"#), outFiles)),
            ("17 output names", run(withFiles(output: #"{"folder":"/home/me/out","names":[\#(names17)]}"#), outFiles)),
            ("an output name with a slash", run(withFiles(output: #"{"folder":"/home/me/out","names":["a/b"]}"#), outFiles)),
            ("a reserved output name", run(withFiles(output: #"{"folder":"/home/me/out","names":["con.log"]}"#), outFiles)),
            ("an output name ending in a dot", run(withFiles(output: #"{"folder":"/home/me/out","names":["a."]}"#), outFiles)),
            ("the same output name twice by case", run(withFiles(output: #"{"folder":"/home/me/out","names":["A.txt","a.TXT"]}"#), outFiles)),
            ("an unknown output member", run(withFiles(output: #"{"folder":"/home/me/out","names":["a"],"x":1}"#), outFiles)),
            ("an output name that is not a string", run(withFiles(output: #"{"folder":"/home/me/out","names":[1]}"#), outFiles)),
            ("an output that is not an object", run(withFiles(output: "[]"), outFiles)),
            ("an input without size", run(withFiles(#"[{"path":"/home/me/a.txt"}]"#), inputsOnly)),
            ("a negative size", run(withFiles(fileOf("/home/me/a.txt", -1)), inputsOnly)),
            ("a fraction size", run(withFiles(#"[{"path":"/home/me/a.txt","size":1.5}]"#), inputsOnly)),
            ("an exponent size", run(withFiles(#"[{"path":"/home/me/a.txt","size":1e3}]"#), inputsOnly)),
            ("a file over 16 MiB", run(withFiles(fileOf("/home/me/a.txt", 16_777_217)), inputsOnly)),
            ("over 64 MiB in all", run(withFiles(fiveBig), inputsOnly)),
            ("17 inputs", run(withFiles(seventeen), inputsOnly)),
            ("a relative input", run(withFiles(fileOf("me/a.txt")), inputsOnly)),
            ("a reserved input name", run(withFiles(fileOf("/home/me/NUL .txt")), inputsOnly)),
            ("two inputs of one name", run(withFiles(#"[{"path":"/home/me/a/x.txt","size":1},{"path":"/home/me/b/X.txt","size":1}]"#), inputsOnly)),
            ("an unknown input member", run(withFiles(#"[{"path":"/home/me/a.txt","size":1,"x":1}]"#), inputsOnly)),
            ("inputs not a list", run(withFiles(#"{"path":"/home/me/a.txt","size":1}"#), inputsOnly)),
            ("an input that is not an object", run(withFiles("[1]"), inputsOnly)),
        ]
        for (why, h) in cases { #expect(h == .unshown, Comment(rawValue: why)) }
        #expect(cases.count == 38)
    }

    /// The trailing dot or space by the last scalar, as the vault judges a flat name, and the other names and entries the
    /// vault refuses.
    @Test func namesAndEntriesTheVaultRefusesFailClosed() throws {
        let cases: [(String, HeldApproval)] = try [
            // A Prepend character before the last dot or space makes one grapheme of them: judged by the last scalar.
            ("an output name ending in a dot after U+0D4E", run(withFiles(output: #"{"folder":"/home/me/out","names":["r\u0D4E."]}"#), outFiles)),
            ("an output name ending in a space after U+111C2", run(withFiles(output: #"{"folder":"/home/me/out","names":["r\uD804\uDDC2 "]}"#), outFiles)),
            ("an output name ending in a space", run(withFiles(output: #"{"folder":"/home/me/out","names":["a "]}"#), outFiles)),
            ("an output name with a control character", run(withFiles(output: #"{"folder":"/home/me/out","names":["a\u0007b"]}"#), outFiles)),
            ("an input name ending in a dot", run(withFiles(fileOf("/home/me/a.")), inputsOnly)),
            ("an input name ending in a dot after U+0D4E", run(withFiles(fileOf("/home/me/x\u{0D4E}.")), inputsOnly)),
            ("an entry with a dots-only element", run(withCwd("/home/me/..."), #","flags":["member_folder"],"folders":{"cwd":{"path":"/home/me/...","write":false}}"#)),
            ("a cwd that matches its entry only canonically", run(withCwd("/home/me/caf\u{00E9}"), #","flags":["member_folder"],"folders":{"cwd":{"path":"/home/me/cafe\u0301","write":false}}"#)),
        ]
        for (why, h) in cases { #expect(h == .unshown, Comment(rawValue: why)) }
        #expect(cases.count == 8)
    }

    /// §10.11's reserved names, judged up to the first dot, trailing spaces dropped, upper-cased rune by rune.
    @Test func reservedNames() {
        let sup1 = "\u{00B9}"
        let dotless = "\u{0131}"
        for n in ["CON", "con", "Con.txt", "CON .txt", "nul  .log", "COM0", "lpt9.x", "COM" + sup1, "conin$", "CONOUT$.txt"] {
            #expect(AgentApprovals.reserved(n), Comment(rawValue: n))
        }
        for n in ["CONSOLE", "COM10", "a.CON", " CON", "LPT", "CONIN"] { #expect(!AgentApprovals.reserved(n), Comment(rawValue: n)) }
        #expect(AgentApprovals.reserved("con" + dotless + "n$"), "con\u{131}n$ upper-cases to CONIN$")
        #expect(!AgentApprovals.flatName("."))
        #expect(!AgentApprovals.flatName(".."))
        #expect(!AgentApprovals.flatName("a b "))
        #expect(!AgentApprovals.flatName(""))
        #expect(!AgentApprovals.flatName("x" + String(repeating: "x", count: 255)))
        #expect(!AgentApprovals.flatName(String(repeating: "x", count: 256)))
        #expect(AgentApprovals.flatName(String(repeating: "x", count: 255)))
        #expect(!AgentApprovals.flatName("a\u{202E}"))
        #expect(!AgentApprovals.flatName("a:b") && !AgentApprovals.flatName("a\\b") && !AgentApprovals.flatName("a/b"))
        #expect(AgentApprovals.flatName(".hidden"))
    }

    /// `\` separates as `/` does, also in drive paths; the 16 MiB file and a root input's folder.
    @Test func separatorsSizesAndRoots() throws {
        let driveEntry = #","flags":["member_folder"],"folders":{"cwd":{"path":"C:\\work","write":true}}"#
        let drive = try itemRun(run(withCwd("C:/work/x"), driveEntry))
        #expect(drive.cwdEntry?.path == "C:\\work")
        let back = try itemRun(run(withCwd("/home/me/work\(bs2)src"), inFolder))
        #expect(back.cwd == "/home/me/work\\src")
        #expect(try run(withCwd("C:/other"), driveEntry) == .unshown)
        let max = try itemRun(run(withFiles(fileOf("/home/me/a.bin", 16_777_216)), inputsOnly))
        #expect(max.inputs[0].size == 16_777_216)
        #expect(RunInput(path: "/a.txt", size: 1).folder == "/")
        #expect(RunInput(path: "C:\\a.txt", size: 1).folder == "C:\\")
        #expect(RunInput(path: "/home/me/a.txt", size: 1).folder == "/home/me")
        // A pending.list entry that differs only in its files is another request.
        let a = try run(withFiles(oneInput), inputsOnly)
        let b = try run(withFiles(oneInput.replacingOccurrences(of: "2048", with: "2049")), inputsOnly)
        let a2 = try run(withFiles(oneInput), inputsOnly)
        #expect(a != b && a == a2)
        // ... as is one that differs only in the folder entry, or the output.
        let e1 = try run(withCwd("/home/me/work"), inFolder)
        let e2 = try run(withCwd("/home/me/work"), inFolder.replacingOccurrences(of: #""write":false"#, with: #""write":true"#))
        #expect(e1 != e2)
        let o1 = try run(withFiles(output: anOutput), outFiles)
        let o2 = try run(withFiles(output: anOutput.replacingOccurrences(of: "result.csv", with: "result2.csv")), outFiles)
        let o3 = try run(withFiles(output: anOutput), outFiles)
        #expect(o1 != o2 && o1 == o3)
    }

    /// The caps are inclusive: 16 inputs, 16 output names and exactly 64 MiB in all are shown; 64 MiB and a byte is deny only
    /// (17 inputs and 17 names in ``aRunsFilesAndEntriesFailClosed()``, the input paths' cap in ``theInputPathsCapCountsBytes()``).
    @Test func theLimitsAreAcceptedExactly() throws {
        let sixteen = "[" + (1...16).map { #"{"path":"/home/me/f\#($0)","size":4194304}"# }.joined(separator: ",") + "]"
        let all = try itemRun(run(withFiles(sixteen), inputsOnly))
        #expect(all.inputs.count == 16 && all.inputs.reduce(0) { $0 + $1.size } == 67_108_864, "16 inputs, 64 MiB exactly")
        let overByOne = "[" + (1...4).map { #"{"path":"/home/me/f\#($0)","size":16777216}"# }.joined(separator: ",")
            + #",{"path":"/home/me/f5","size":1}]"#
        #expect(try run(withFiles(overByOne), inputsOnly) == .unshown, "64 MiB and a byte")
        let names16 = (1...16).map { "\"f\($0)\"" }.joined(separator: ",")
        let out = try itemRun(run(withFiles(output: #"{"folder":"/home/me/out","names":[\#(names16)]}"#), outFiles))
        #expect(out.output?.names.count == 16)
    }

    /// The input paths' cap counts UTF-8 bytes, not characters: paths of two-byte characters that are exactly 16,384 bytes
    /// are shown, a byte more is deny only (counted in characters, both would be about half).
    @Test func theInputPathsCapCountsBytes() throws {
        func inputs(extra: Int) -> String {
            "[" + (1...16).map { i -> String in
                let name = "f\(i)"
                let pad = 1_024 - "/home/me/".utf8.count - 1 - name.utf8.count + (i == 16 ? extra : 0)
                let dir = String(repeating: "\u{00E9}", count: pad / 2) + (pad % 2 == 1 ? "d" : "")
                return #"{"path":"/home/me/\#(dir)/\#(name)","size":1}"#
            }.joined(separator: ",") + "]"
        }
        let exact = try itemRun(run(withFiles(inputs(extra: 0)), inputsOnly))
        #expect(exact.inputs.reduce(0) { $0 + $1.path.utf8.count } == 16_384)
        #expect(exact.inputs.reduce(0) { $0 + $1.path.count } < 16_384, "the fixture is not ASCII")
        #expect(try run(withFiles(inputs(extra: 1)), inputsOnly) == .unshown)
    }

    /// A flat name's 255 counts UTF-8 bytes: 85 three-byte characters are shown, 86 are deny only.
    @Test func aFlatNamesCapCountsBytes() throws {
        let at = String(repeating: "\u{20AC}", count: 85)
        #expect(at.utf8.count == 255 && AgentApprovals.flatName(at))
        #expect(!AgentApprovals.flatName(at + "\u{20AC}"), "258 bytes, 86 characters")
        let shown = try itemRun(run(withFiles(output: #"{"folder":"/home/me/out","names":["\#(at)"]}"#), outFiles))
        #expect(shown.output?.names == [at])
        #expect(try run(withFiles(output: #"{"folder":"/home/me/out","names":["\#(at)x"]}"#), outFiles) == .unshown)
    }

    /// A cwd or an output folder above its entry, and an output folder with its own path problem, are deny only.
    @Test func foldersAboveTheirEntriesOrUncleanFailClosed() throws {
        #expect(try run(withCwd("/home/me"), inFolder) == .unshown, "the cwd above its entry")
        #expect(try run(withCwd("/home"), inFolder) == .unshown)
        #expect(try run(withFiles(output: #"{"folder":"/home/me","names":["a"]}"#), outFiles) == .unshown, "the output above its entry")
        #expect(try run(withFiles(output: #"{"folder":"/home/me/out/../../etc","names":["a"]}"#), outFiles) == .unshown, "a dot-dot")
        #expect(try run(withFiles(output: #"{"folder":"/home/me/out/./x","names":["a"]}"#), outFiles) == .unshown, "a dot")
        #expect(try run(withFiles(output: #"{"folder":"/home/me/out//x","names":["a"]}"#), outFiles) == .unshown, "an empty element")
    }

    @Test func nothingOfTheFilesIsPrinted() throws {
        let r = try itemRun(run(withFiles(oneInput, output: anOutput), outFiles))
        let text = "\(r) \(String(reflecting: r)) \(r.inputs[0]) \(String(reflecting: r.output as Any)) \(r.cwdEntry as Any)"
        #expect(!text.contains("report") && !text.contains("/home") && !text.contains("result"))
    }
}

// swiftlint:enable line_length
