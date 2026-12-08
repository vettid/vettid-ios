import CryptoKit
import Foundation
import Testing
@testable import VettIDData

/// AA9's folder rules, as VAULT-MESSAGING 0.93.2 §10.11 "Member folders for runs" has them. Mirrors vettid-android `RunFoldersTest`.
@Suite struct RunFoldersTests {
    private func cp(_ c: UInt32...) -> String {
        var s = String.UnicodeScalarView()
        for v in c { if let u = Unicode.Scalar(v) { s.append(u) } }
        return String(s)
    }

    private let bs = "\\"

    @Test func eachRefusalHasItsProblem() {
        let cases: [(String, FolderProblem)] = [
            ("", .notFullPath),
            ("relative/path", .notFullPath),
            ("//server/share", .notFullPath),
            ("\(bs)\(bs)server\(bs)share", .notFullPath),
            ("C:", .notFullPath),
            ("/a//b", .notFullPath),
            ("/a/b/", .notFullPath),
            ("/a/./b", .notFullPath),
            ("/a/../b", .notFullPath),
            ("/a/b:c", .notFullPath),
            ("C:\(bs)a:b", .notFullPath),
            ("/a/b" + cp(0x202E), .notFullPath),
            ("/a/b" + cp(0x0A), .notFullPath),
            ("/" + String(repeating: "a", count: 4096), .notFullPath),
            ("/", .wholeDrive),
            ("C:\(bs)", .wholeDrive),
            ("d:/", .wholeDrive),
            ("/a/...", .dotsOnly),
            ("/a/. ", .dotsOnly),
            ("/a/ ", .dotsOnly),
            ("C:\(bs).. \(bs)x", .dotsOnly),
        ]
        for (path, want) in cases { #expect(RunFolders.problem(path) == want, Comment(rawValue: path)) }
        for ok in ["/home/you/project", "C:\(bs)Users\(bs)you\(bs)project", "C:/Users/you", "/a/b.", "/a/.git", "/a/x y"] {
            #expect(RunFolders.problem(ok) == nil, Comment(rawValue: ok))
        }
        #expect(RunFolders.problem("/" + String(repeating: "a", count: 4095)) == nil)
        // The cap is in bytes of UTF-8, not characters: 2,048 two-byte characters and the slash are 4,097 bytes.
        #expect(RunFolders.problem("/" + String(repeating: cp(0xE9), count: 2048)) == .notFullPath)
        #expect(RunFolders.problem("/" + String(repeating: cp(0xE9), count: 2047)) == nil)
        // Line and paragraph separators. (A lone surrogate can't be held in a Swift string: the JSON reading refuses it first.)
        #expect(RunFolders.problem("/a" + cp(0x2028)) == .notFullPath)
        #expect(RunFolders.problem("/a" + cp(0x2029)) == .notFullPath)
    }

    @Test func addingChecksTheListToo() {
        let list = [RunFolder(path: "/home/al/Work", write: false), RunFolder(path: "C:\(bs)Users\(bs)al", write: true)]
        #expect(RunFolders.addProblem(list, "/home/al/work") == .duplicate)
        #expect(RunFolders.addProblem(list, "/home/al/Work.") == .duplicate)
        #expect(RunFolders.addProblem(list, "c:/users/AL") == .duplicate)
        #expect(RunFolders.addProblem(list, "/home/al/WORK/sub") == .nested)
        #expect(RunFolders.addProblem(list, "/home") == .nested)
        #expect(RunFolders.addProblem(list, "C:\(bs)Users") == .nested)
        // Element by element, never as a text prefix.
        #expect(RunFolders.addProblem(list, "/home/al/Work2") == nil)
        #expect(RunFolders.addProblem(list, "/home/al/Wor") == nil)
        // A deeper path elsewhere is neither under nor above an entry: the whole prefix counts, not the root.
        #expect(RunFolders.addProblem(list, "/home/bob/x/y/z") == nil)
        #expect(RunFolders.addProblem(list, "C:\(bs)Users\(bs)bob\(bs)x") == nil)
        let full = (1...16).map { RunFolder(path: "/f\($0)", write: false) }
        #expect(RunFolders.addProblem(full, "/g") == .tooMany)
        // The path's own problem comes first.
        #expect(RunFolders.addProblem(full, "/") == .wholeDrive)
    }

    /// The key's examples from VAULT-MESSAGING 0.93.2, compared by their bytes.
    @Test func theKeyIsTheVaults() {
        func key(_ s: String) -> [UInt8] { Array(RunFolders.elementKey(s).utf8) }
        func pair(_ a: String, _ b: String) -> Comment {
            Comment(rawValue: "\(a.unicodeScalars.map(\.value)) / \(b.unicodeScalars.map(\.value))")
        }
        func same(_ a: String, _ b: String) { #expect(key(a) == key(b), pair(a, b)) }
        func differ(_ a: String, _ b: String) { #expect(key(a) != key(b), pair(a, b)) }
        // Composed and decomposed forms are one: café, ǰ against J + U+030C.
        same("caf" + cp(0xE9), "cafe" + cp(0x301))
        same(cp(0x1F0), "J" + cp(0x30C))
        // The dotless ı keys as I, so it merges with I and i (the upper step).
        same(cp(0x131), "I")
        same(cp(0x131), "i")
        // İ is I + U+0307 after NFD: never plain i, but one with i + U+0307.
        differ(cp(0x130), "i")
        same(cp(0x130), "i" + cp(0x307))
        // Simple folding orbits: K and the Kelvin sign, ſ and s, ß and ẞ, the three sigmas.
        same("k", cp(0x212A))
        same("s", cp(0x17F))
        same(cp(0xDF), cp(0x1E9E))
        same(cp(0x3C3), cp(0x3C2))
        same(cp(0x3A3), cp(0x3C2))
        // The U+0345 orbit folds to the mark: αί and άι merge.
        same(cp(0x3B1, 0x3AF), cp(0x3AC, 0x3B9))
        // Trailing dots and spaces are dropped; leading ones are not.
        same("Work", "work. .")
        differ("Work", ".Work")
        differ("a", "b")
    }

    /// The vault's `TestFoldKeyPairs` (vettid-vault `features/itemspec/folders_test.go`), pair for pair: whole paths through the
    /// folder key, the names' key, and the dotless and dotted i through the folders list.
    @Test func theVaultsFoldKeyPairs() {
        func win(_ a: String, _ b: String) -> String { a + bs + b }
        func pathKey(_ p: String) -> [UInt8] { Array(RunFolders.key(p).joined(separator: "/").utf8) }
        func name(_ n: String) -> [UInt8] { Array(RunFolders.elementKey(n).utf8) }
        func list(_ a: String, _ b: String) -> [RunFolder] { [RunFolder(path: a, write: false), RunFolder(path: b, write: false)] }
        var same: [(String, String)] = [
            ("/a/caf" + cp(0xE9), "/a/cafe" + cp(0x301)), ("/a/J" + cp(0x30C), "/a/" + cp(0x1F0)),
            ("/home/al/Work", "/home/al/work"), ("/a/" + cp(0x61, 0x3B9, 0x301), "/a/" + cp(0x61, 0x345, 0x301)),
            ("/a/" + cp(0x17F), "/a/S"),
            ("/a/" + cp(0x212A), "/a/k"), ("/a/x.", "/a/x"), ("/a/x ", "/a/x"), ("/a/b", "/a" + win("", "b")),
            (win("C:", "x"), win("c:", "X")), (win("C:", "x"), "C:/x")
        ]
        // 0.93.2: the dotless i keys as I (the upper step); the dotted capital I stays I + U+0307, apart from i.
        let dotless = cp(0x131), dotted = cp(0x130)
        same += [("/a/" + dotless, "/a/I"), ("/a/" + dotless, "/a/i"), ("/a/" + dotted, "/a/i" + cp(0x307))]
        for (a, b) in same { #expect(pathKey(a) == pathKey(b), Comment(rawValue: "\(a) and \(b): two keys")) }
        let differ: [(String, String)] = [
            ("/a/" + cp(0xDF), "/a/ss"), ("/a/work", "/a/work2"), ("/a/e", "/a/" + cp(0xE9)), ("/x", win("C:", "x")),
            ("/a/" + dotted, "/a/i")
        ]
        for (a, b) in differ { #expect(pathKey(a) != pathKey(b), Comment(rawValue: "\(a) and \(b): one key")) }
        #expect(name(cp(0x1F0) + ".txt") == name("J" + cp(0x30C) + ".TXT") && name("a.txt") != name("b.txt"))
        #expect(name(dotless + ".txt") == name("I.TXT") && name(dotted + ".txt") != name("i.txt"))
        // Through the list: /a/ı against /a/I (and /a/i) is refused, /a/İ against /a/i is two entries.
        for other in ["/a/I", "/a/i"] { #expect(!RunFolders.valid(list(other, "/a/" + dotless)), Comment(rawValue: other)) }
        #expect(RunFolders.valid(list("/a/" + dotted, "/a/i")))
    }

    @Test func validListsAreTheVaultsToo() {
        #expect(RunFolders.valid([]))
        #expect(RunFolders.valid([RunFolder(path: "/a", write: false), RunFolder(path: "/b", write: true)]))
        #expect(!RunFolders.valid([RunFolder(path: "/a", write: false), RunFolder(path: "/A", write: true)]))
        #expect(!RunFolders.valid([RunFolder(path: "/a/b", write: false), RunFolder(path: "/a", write: true)]))
        #expect(!RunFolders.valid([RunFolder(path: "/", write: false)]))
        #expect(!RunFolders.valid((1...17).map { RunFolder(path: "/f\($0)", write: false) }))
    }

    /// The per-rune step is Go's own table (Unicode 15.0), not the phone's.
    @Test func theFoldIsGosTable() {
        // The generated data, pinned: 1,455 runes, Go 1.26's tables (Unicode 15.0.0), the same bytes as vettid-android's.
        #expect(FolderFold.size == 1455)
        let sha = SHA256.hash(data: Data(FolderFold.data.utf8)).map { String(format: "%02x", $0) }.joined()
        #expect(sha == "9b24f7b602e22b0a25b5cca5794dbcf91dc2b028037bcb1be819d0bf51890626")
        // Vithkuqi (Unicode 14).
        #expect(FolderFold.key(UInt32(0x10597)) == 0x10570)
        #expect(FolderFold.key(UInt32(0x10570)) == 0x10570)
        #expect(Array(RunFolders.elementKey("x" + cp(0x10570)).utf8) == Array(RunFolders.elementKey("x" + cp(0x10597)).utf8))
        // Latin A7C0/A7C1 (Unicode 14).
        #expect(FolderFold.key(UInt32(0xA7C1)) == 0xA7C0)
        // Go keeps İ apart (it never reaches the fold: NFD makes it I + U+0307 first); ı upper-cases to I.
        #expect(FolderFold.key(UInt32(0x130)) == 0x130)
        #expect(FolderFold.key(UInt32(0x131)) == 0x49)
        #expect(FolderFold.key(UInt32(0x3B9)) == 0x345)
        #expect(FolderFold.key(UInt32(0x61)) == 0x41)
        #expect(FolderFold.key(UInt32(0x41)) == 0x41)
        #expect(FolderFold.key(UInt32(0x31)) == 0x31)
    }
}
