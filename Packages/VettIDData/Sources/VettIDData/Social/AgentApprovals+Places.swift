import Foundation
import VettIDCrypto
import VettIDVault

/// AA9: a run's member folder and files, read from the approval (ANDROID-PLAN 0.1.138 AA9; VAULT-MESSAGING 0.93.2 §10.11 "The
/// approval"). Mirrors vettid-android `AgentApprovals`.
extension AgentApprovals {
    struct Places {
        var cwdEntry: RunFolder?
        var inputs: [RunInput] = []
        var output: RunOutput?
    }

    private static func names(_ n: String...) -> Set<[UInt8]> { Set(n.map { Array($0.utf8) }) }

    /// AA9: `folders`' members, an entry's, an input's and `output`'s (VAULT-MESSAGING 0.93.2 §10.11).
    private static let foldersMembers = names("cwd", "output")
    private static let entryMembers = names("path", "write")
    private static let inputMembers = names("path", "size")
    private static let outputMembers = names("folder", "names")

    /// `inputs` and `output.names`: at most 16 each; a file at most 16 MiB, all of them 64 MiB; the input paths 16,384 bytes.
    private static let maxFiles = 16
    private static let maxFile = 16_777_216
    private static let maxFilesTotal = 67_108_864
    private static let maxInputPaths = 16_384
    private static let maxNameBytes = 255

    private static func exactly(_ o: JsonObject, _ expected: Set<[UInt8]>) -> Bool {
        let keys = o.members.map { Array($0.name.utf8) }
        return keys.count == expected.count && Set(keys) == expected
    }

    // swiftlint:disable cyclomatic_complexity
    /// A run's folder and files, or nil (deny only). `member_folder` is exactly a `cwd` with `folders.cwd`, and `member_files`
    /// exactly non-empty `inputs` or an `output` with `folders.output`, which can change files; `folders` comes with one of the
    /// flags and only then. The `cwd` and the output folder lie in their entries (the vault's comparison: element by element,
    /// exactly), the names are flat and not reserved, the sizes within the vault's caps. The vault refuses all of these before
    /// it holds a run; the checks only refuse more.
    static func places(_ flags: Set<RunFlag>, _ p: JsonObject, _ body: JsonObject, _ cwd: String?) -> Places? {
        var inputs: [RunInput] = []
        if body.has("inputs") {
            guard let i = self.inputs(body["inputs"]) else { return nil }
            inputs = i
        }
        var output: JsonObject?
        if body.has("output") {
            guard case .object(let o)? = body["output"] else { return nil }
            output = o
        }
        let memberFolder = flags.contains(.memberFolder)
        let memberFiles = flags.contains(.memberFiles)
        if memberFiles != (!inputs.isEmpty || output != nil) { return nil }
        // A member folder's `cwd` is clean and absolute, as the vault requires (a `..` could leave its entry).
        if memberFolder, cwd == nil || RunFolders.problem(cwd ?? "") != nil { return nil }
        if !memberFolder && !memberFiles { return p.has("folders") ? nil : Places() }
        // From a vault that carries `run.folders`, every `cwd` is a member folder.
        if cwd != nil && !memberFolder { return nil }
        guard case .object(let folders)? = p["folders"], folders.members.allSatisfy({ foldersMembers.contains(Array($0.name.utf8)) })
        else { return nil }
        var cwdEntry: RunFolder?
        if folders.has("cwd") {
            guard let e = entry(folders["cwd"]) else { return nil }
            cwdEntry = e
        }
        if memberFolder != (cwdEntry != nil) { return nil }
        if let cwd, let cwdEntry, !within(cwd, cwdEntry.path) { return nil }
        var outEntry: RunFolder?
        if folders.has("output") {
            guard let e = entry(folders["output"]) else { return nil }
            outEntry = e
        }
        if (output != nil) != (outEntry != nil) { return nil }
        var out: RunOutput?
        if let output, let outEntry {
            guard let o = self.output(output, outEntry) else { return nil }
            out = o
        }
        return Places(cwdEntry: cwdEntry, inputs: inputs, output: out)
    }
    // swiftlint:enable cyclomatic_complexity

    /// A `folders` entry: `{path, write}`, both there, the path one the vault accepts in a binding.
    private static func entry(_ v: JsonValue?) -> RunFolder? {
        guard case .object(let o)? = v, exactly(o, entryMembers), let path = str(o, "path"), RunFolders.problem(path) == nil,
              case .bool(_, let write)? = o["write"] else { return nil }
        return RunFolder(path: path, write: write)
    }

    /// `inputs`: 1-16 of `{path, size}` (an empty list is deny only: AA8 "Fail closed"), each path clean and absolute with a flat
    /// last name, the names distinct.
    private static func inputs(_ v: JsonValue?) -> [RunInput]? {
        guard case .array(_, let items)? = v, !items.isEmpty, items.count <= maxFiles else { return nil }
        var out: [RunInput] = []
        for i in items {
            guard case .object(let o) = i, exactly(o, inputMembers), let path = str(o, "path"), RunFolders.problem(path) == nil,
                  let size = size(o["size"]) else { return nil }
            out.append(RunInput(path: path, size: size))
        }
        if out.reduce(0, { $0 + $1.size }) > maxFilesTotal { return nil }
        if out.reduce(0, { $0 + $1.path.utf8.count }) > maxInputPaths { return nil }
        return distinctFlat(out.map(\.name)) ? out : nil
    }

    /// `output`: `{folder, names}`, 1-16 flat names, distinct; the folder in its entry, which can change files.
    private static func output(_ o: JsonObject, _ entry: RunFolder) -> RunOutput? {
        guard exactly(o, outputMembers), entry.write, let folder = str(o, "folder"), RunFolders.problem(folder) == nil,
              within(folder, entry.path), case .array(_, let items)? = o["names"] else { return nil }
        var names: [String] = []
        for i in items {
            guard case .string(_, let s) = i else { return nil }
            names.append(s)
        }
        guard (1...maxFiles).contains(names.count), distinctFlat(names) else { return nil }
        return RunOutput(folder: folder, names: names, entry: entry)
    }

    /// Flat names (§10.11), distinct on the folder key ("No entry may be equal to, under or above another").
    private static func distinctFlat(_ names: [String]) -> Bool {
        names.allSatisfy(flatName) && Set(names.map { Array(RunFolders.elementKey($0).utf8) }).count == names.count
    }

    /// A flat name: 1-255 bytes of UTF-8, no control, Cf, Zl or Zp character, no `/`, `\`, or `:`, not `.` or `..`, no trailing dot
    /// or space, and not a reserved Windows name (``reserved(_:)``).
    public static func flatName(_ n: String) -> Bool {
        (1...maxNameBytes).contains(n.utf8.count) && ItemWaysRules.showable(n)
            && !n.unicodeScalars.contains { $0 == "/" || $0 == "\\" || $0 == ":" } && n != "." && n != ".."
            && !trailingDotOrSpace(n) && !reserved(n)
    }

    /// Whether [n]'s last scalar is a dot or a space, as the vault judges it (its last byte): never by Character, since a
    /// Prepend character (U+0D4E, U+111C2) joins the dot or space after it into one grapheme that is neither.
    private static func trailingDotOrSpace(_ n: String) -> Bool {
        n.unicodeScalars.last == "." || n.unicodeScalars.last == " "
    }

    /// §10.11's reserved names, wider than Microsoft's: judged up to the first dot, trailing spaces dropped, upper-cased.
    private static let reservedNames: Set<String> = {
        var s: Set<String> = ["CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$"]
        for d in ["0", "1", "2", "3", "4", "5", "6", "7", "8", "9", "\u{00B9}", "\u{00B2}", "\u{00B3}"] {
            s.insert("COM" + d)
            s.insert("LPT" + d)
        }
        return s
    }()

    /// Whether [n] is a reserved name: its part before the first dot, trailing spaces dropped, upper-cased rune by rune by the
    /// simple mapping (Go's `strings.ToUpper`, locale-independent; here ``FolderFold``, which is Go's `fold(ToUpper(r))`: the same
    /// for every rune of the reserved names), is one of the reserved names.
    public static func reserved(_ n: String) -> Bool {
        var base = Array(n.unicodeScalars.prefix { $0 != "." })
        while base.last == " " { base.removeLast() }
        var up = String.UnicodeScalarView()
        for c in base { up.append(FolderFold.key(c)) }
        return reservedNames.contains(String(up))
    }

    /// [path] equals [entry] or lies under it: element by element, exactly (`/` and `\` both separate), never as a text prefix.
    private static func within(_ path: String, _ entry: String) -> Bool {
        let a = elements(path)
        let e = elements(entry)
        return a.count >= e.count && zip(a, e).allSatisfy { $0.elementsEqual($1) }
    }

    private static func elements(_ s: String) -> [[UInt8]] {
        s.utf8.split(omittingEmptySubsequences: false, whereSeparator: { $0 == 0x2F || $0 == 0x5C }).map { Array($0) }
    }

    /// A file's size: a whole number as JSON writes it (no sign, fraction or exponent), at most 16 MiB.
    private static func size(_ v: JsonValue?) -> Int? {
        guard case .number(let raw)? = v, !raw.isEmpty, raw.utf8.count <= 8, raw.utf8.allSatisfy({ (0x30...0x39).contains($0) }),
              raw == "0" || raw.utf8.first != 0x30, let n = Int(raw), n <= maxFile else { return nil }
        return n
    }
}
