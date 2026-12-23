import Foundation

/// POSIX file access for the snapshot's files: "no such file" is told apart from every other answer, writes are atomic and
/// durable, files are `NSFileProtectionCompleteUntilFirstUserAuthentication`, and their directory is excluded from backups.
enum SnapshotFiles {
    enum Read {
        case found([UInt8])
        case missing
        case failed
    }

    static func read(_ url: URL) -> Read {
        let fd = Darwin.open(url.path, O_RDONLY | O_CLOEXEC)
        if fd < 0 { return errno == ENOENT ? .missing : .failed }
        defer { Darwin.close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_size >= 0 else { return .failed }
        var out = [UInt8](repeating: 0, count: Int(st.st_size))
        var done = 0
        while done < out.count {
            let n = out.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress! + done, $0.count - done) }
            if n < 0, errno == EINTR { continue }
            if n <= 0 { return .failed }
            done += n
        }
        return .found(out)
    }

    /// Creates [directory] when needed, with the protection class, and marks it excluded from backups.
    static func prepare(_ directory: URL) throws {
        var attributes: [FileAttributeKey: Any] = [:]
        #if os(iOS)
        attributes[.protectionKey] = FileProtectionType.completeUntilFirstUserAuthentication
        #endif
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: attributes)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var dir = directory
            try dir.setResourceValues(values)
        } catch {
            throw PushSnapshotError.unavailable
        }
    }

    /// Writes [bytes] to a temporary file beside [url], syncs it, renames it over [url] and syncs the directory: durable when it
    /// returns, and a crash leaves the old content or the new.
    static func atomicWrite(_ bytes: [UInt8], to url: URL, full: Bool = false) throws {
        let dir = url.deletingLastPathComponent()
        try prepare(dir)
        let tmp = dir.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        #if os(iOS)
        // Created empty with its protection class first, then filled: the content never sits in a weaker class.
        let attributes: [FileAttributeKey: Any] = [
            .protectionKey: FileProtectionType.completeUntilFirstUserAuthentication, .posixPermissions: 0o600,
        ]
        guard FileManager.default.createFile(atPath: tmp.path, contents: nil, attributes: attributes) else {
            throw PushSnapshotError.unavailable
        }
        let fd = Darwin.open(tmp.path, O_WRONLY | O_TRUNC | O_CLOEXEC)
        #else
        let fd = Darwin.open(tmp.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        #endif
        guard fd >= 0 else {
            unlink(tmp.path)
            throw PushSnapshotError.unavailable
        }
        var ok = writeAll(fd, bytes) && flush(fd, full: full)
        ok = Darwin.close(fd) == 0 && ok
        guard ok, rename(tmp.path, url.path) == 0 else {
            unlink(tmp.path)
            throw PushSnapshotError.unavailable
        }
        // A write that is `full` (the generation file) must be durable in its directory too: the raise comes before the delete.
        let synced = syncDirectory(dir, full: full)
        if full, !synced { throw PushSnapshotError.unavailable }
    }

    /// Removes [url]; a file already gone is not an error. The directory is synced, so a removal is durable too (a directory that is
    /// not there is not created or synced).
    /// With [durable] the removal fails when the directory cannot be opened or synced (the open part's: it must be gone for good).
    static func remove(_ url: URL, durable: Bool = false) throws {
        if unlink(url.path) != 0 {
            guard errno == ENOENT else { throw PushSnapshotError.unavailable }
            // Already gone: with [durable] the removal that made it so may not be on the drive yet, so the directory is synced all the
            // same (a directory that is not there has nothing to sync).
            guard durable, FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path) else { return }
            if !syncDirectory(url.deletingLastPathComponent(), full: true) { throw PushSnapshotError.unavailable }
            return
        }
        let synced = syncDirectory(url.deletingLastPathComponent(), full: durable)
        if durable, !synced { throw PushSnapshotError.unavailable }
    }

    /// How a directory is synced: replaced by a test, which holds ``syncOverride`` (a lock-protected box) for its own directory.
    static func directorySync(_ path: String, _ full: Bool) -> Bool {
        if let override = syncOverride.value(for: path) { return override }
        let dfd = Darwin.open(path, O_RDONLY | O_CLOEXEC)
        guard dfd >= 0 else { return false }
        defer { Darwin.close(dfd) }
        return flush(dfd, full: full)
    }

    /// Directories whose sync is made to answer a given way (tests only; nothing is set in the app).
    static let syncOverride = SyncOverride()

    final class SyncOverride: @unchecked Sendable {
        private let lock = NSLock()
        private var answers: [String: Bool] = [:]
        func value(for path: String) -> Bool? { lock.withLock { answers[path] } }
        func set(_ answer: Bool?, for path: String) { lock.withLock { answers[path] = answer } }
    }

    @discardableResult
    private static func syncDirectory(_ dir: URL, full: Bool = false) -> Bool { directorySync(dir.path, full) }

    /// `fsync`, or with [full] `F_FULLFSYNC` (the drive's own cache flushed too; `fsync` where the file system has no such call).
    private static func flush(_ fd: Int32, full: Bool) -> Bool {
        if full, fcntl(fd, F_FULLFSYNC) == 0 { return true }
        return fsync(fd) == 0
    }

    private static func writeAll(_ fd: Int32, _ bytes: [UInt8]) -> Bool {
        var done = 0
        while done < bytes.count {
            let n = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress! + done, $0.count - done) }
            if n < 0, errno == EINTR { continue }
            if n <= 0 { return false }
            done += n
        }
        return true
    }
}
