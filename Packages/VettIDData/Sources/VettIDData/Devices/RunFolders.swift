import Foundation

/// Why a folder can't be added (ANDROID-PLAN 0.1.138 AA9 "Add a folder"), each with its own text.
public enum FolderProblem: Sendable, CaseIterable {
    case notFullPath, wholeDrive, duplicate, nested, tooMany, dotsOnly
}

/// The run binding's folders (VAULT-MESSAGING 0.93.2 §10.11 "Member folders for runs"; ANDROID-PLAN 0.1.138 AA9), checked as the
/// vault checks them, so a folder the app accepts is one the vault accepts. Pure. Mirrors vettid-android `RunFolders`.
public enum RunFolders {
    private static let maxBytes = 4096
    /// A drive path's root, `X:\` or `X:/`, is this long.
    private static let driveRoot = 3
    private static let slash: Unicode.Scalar = "/"
    private static let backslash: Unicode.Scalar = "\\"
    private static let dotSpace: Set<Unicode.Scalar> = [".", " "]

    private static func isSeparator(_ c: Unicode.Scalar) -> Bool { c == slash || c == backslash }

    private static func string(_ s: some Collection<Unicode.Scalar>) -> String {
        var out = String.UnicodeScalarView()
        out.append(contentsOf: s)
        return String(out)
    }

    /// The path's elements, split on `/` and `\`, empty ones kept.
    private static func elements(_ s: some Collection<Unicode.Scalar>) -> [[Unicode.Scalar]] {
        s.split(omittingEmptySubsequences: false, whereSeparator: isSeparator).map { Array($0) }
    }

    /// Why [path] can't be a folder entry, or nil: as a run's `cwd` ("Program strings": at most 4,096 bytes, no control, Cf, Zl or
    /// Zp character, absolute, clean, no `:` after the root), not the root itself, and (0.93.1) no element made only of dots and
    /// spaces. A `.` or `..` element is "Give a full path." (AA9), the other dots-and-spaces ones their own.
    public static func problem(_ path: String) -> FolderProblem? {
        if path.isEmpty || path.utf8.count > maxBytes { return .notFullPath }
        if !ItemWaysRules.showable(path) || !ItemWaysRules.isAbsolute(path) { return .notFullPath }
        let s = Array(path.unicodeScalars)
        let rest = s.first == slash ? s.dropFirst() : s.dropFirst(driveRoot)
        if rest.isEmpty { return .wholeDrive }
        let parts = elements(rest)
        let unclean = parts.contains { e in e.isEmpty || e == ["."] || e == [".", "."] || e.contains(":") }
        if unclean { return .notFullPath }
        if parts.contains(where: { $0.allSatisfy(dotSpace.contains) }) { return .dotsOnly }
        return nil
    }

    /// Why [path] can't be added to [folders]: its own problem, the same folder or one inside another (by ``key(_:)``), the limit.
    public static func addProblem(_ folders: [RunFolder], _ path: String) -> FolderProblem? {
        if let p = problem(path) { return p }
        let k = key(path)
        let keys = folders.map { key($0.path) }
        if keys.contains(where: { sameKey($0, k) }) { return .duplicate }
        if keys.contains(where: { nested($0, k) }) { return .nested }
        if folders.count >= ItemWaysRules.maxFolders { return .tooMany }
        return nil
    }

    /// Folders as the vault accepts them in a binding: at most 16, each well formed, none equal to, under or above another.
    public static func valid(_ folders: [RunFolder]) -> Bool {
        if folders.count > ItemWaysRules.maxFolders || folders.contains(where: { problem($0.path) != nil }) { return false }
        let keys = folders.map { key($0.path) }
        for i in keys.indices {
            for j in keys.indices where i < j {
                if sameKey(keys[i], keys[j]) || nested(keys[i], keys[j]) { return false }
            }
        }
        return true
    }

    /// Two keys are the same element by element, by their bytes (never Swift's canonical equivalence).
    private static func sameKey(_ a: [String], _ b: [String]) -> Bool {
        a.count == b.count && zip(a, b).allSatisfy { same($0, $1) }
    }

    /// One of [a] and [b] lies under the other (strictly), element by element.
    private static func nested(_ a: [String], _ b: [String]) -> Bool {
        let (short, long) = a.count <= b.count ? (a, b) : (b, a)
        return short.count < long.count && sameKey(short, Array(long.prefix(short.count)))
    }

    /// The key entries are compared by (0.93.2): the root (`/` or the drive, folded), then each element as
    /// `NFD(fold(upper(NFD(e))))` with its trailing dots and spaces dropped. `/` and `\` both separate.
    public static func key(_ path: String) -> [String] {
        elements(path.unicodeScalars).enumerated().map { i, e in i == 0 && e.isEmpty ? "/" : elementKey(string(e)) }
    }

    /// `NFD(fold(upper(NFD(e))))`, trailing dots and spaces dropped; `fold(upper(r))` is Go's own (``FolderFold``), never
    /// Foundation's case-insensitive or locale comparisons. The NFD steps (Foundation's `decomposedStringWithCanonicalMapping`)
    /// and the character classes (``ItemWaysRules/showable(_:)``) are the phone's: on an OS whose Unicode is older or newer than
    /// the vault's, a mark added since may order differently than the vault orders it, so the app can accept a folder the vault
    /// refuses as a duplicate. That fails safe: the vault refuses the save and its message is shown.
    public static func elementKey(_ e: String) -> String {
        var folded = String.UnicodeScalarView()
        for c in e.decomposedStringWithCanonicalMapping.unicodeScalars { folded.append(FolderFold.key(c)) }
        var out = Array(String(folded).decomposedStringWithCanonicalMapping.unicodeScalars)
        while let l = out.last, dotSpace.contains(l) { out.removeLast() }
        return string(out)
    }
}
