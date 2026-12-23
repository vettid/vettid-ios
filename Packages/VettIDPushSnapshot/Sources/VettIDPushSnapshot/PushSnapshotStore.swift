import CryptoKit
import Foundation

/// The state files' key (IOS-PLAN §6.1, §6.9), in the push-only keychain access group: the app reads it through its keychain
/// holder, the extension (later) straight from the keychain.
public protocol SnapshotKeyProvider: Sendable {
    /// The 32-byte key. Throws ``PushSnapshotError/unavailable`` while it cannot be read.
    func key() throws -> SymmetricKey
}

/// The push snapshot's files in the app group container (IOS-PLAN §6.9, 0.1.98): the keys part, the open part and the
/// generation file, each `0x01 ‖ iv ‖ AES-GCM` under the state files' key, atomically replaced, protected until first user
/// authentication, in a directory excluded from backups. Every operation is one short section under the coordination.
///
/// **The generation file** is the one durable invalidation point. An erase of the open part first raises the generation
/// (durably), then deletes the part. A part whose generation or identity is not the current one, or read while the generation
/// file is missing or unreadable, is never used, and is erased by whoever reads it. Only the app creates the generation file
/// (``storeKeys(_:)``), and it starts again only with a new identity (the keys part created anew).
public final class PushSnapshotStore: @unchecked Sendable {
    public static let directoryName = "PushSnapshot"
    public static let keysName = "keys"
    public static let openName = "open"
    public static let generationName = "generation"
    /// The extension's HMAC file (PUSH-GATEWAY §11.2 step 5), beside the others: the app only removes it.
    public static let handledName = "handled"

    static let keysPurpose = "push-snapshot.keys"
    static let openPurpose = "push-snapshot.open"
    static let generationPurpose = "push-snapshot.generation"

    /// The directory of the snapshot inside the app group's container [container].
    public static func directory(in container: URL) -> URL {
        container.appendingPathComponent(directoryName, isDirectory: true)
    }

    public let directory: URL
    private let keys: any SnapshotKeyProvider
    /// The key as an erase reads it (a key provider that never makes one); [keys] when none is given.
    private let erasingKeys: any SnapshotKeyProvider
    private let wrapper: any SeedCopyWrapper
    private let coordination: any SnapshotCoordination

    public init(
        directory: URL, keys: any SnapshotKeyProvider, erasingKeys: (any SnapshotKeyProvider)? = nil, wrapper: any SeedCopyWrapper,
        coordination: any SnapshotCoordination
    ) {
        self.directory = directory
        self.keys = keys
        self.erasingKeys = erasingKeys ?? keys
        self.wrapper = wrapper
        self.coordination = coordination
    }

    private func url(_ name: String) -> URL { directory.appendingPathComponent(name) }

    // MARK: Reading

    /// The generation and identity now in force: nil when the generation file or the keys part is missing, unreadable, or when
    /// their identities differ (nothing may be written against them).
    public func capture() throws -> SnapshotCapture? {
        try coordination.run { try currentCapture() }
    }

    public func readKeys() throws -> KeysRead {
        try coordination.run { try loadKeys() }
    }

    /// The open part if it is usable at [now]: it opens, carries the current generation and identity, and has not expired.
    /// Otherwise none, and the part is erased (generation raised first) when [erasing] and there is one.
    public func readOpen(now: Date, erasing: Bool) throws -> OpenRead {
        try coordination.run {
            switch try loadOpen() {
            case .missing:
                return .none
            case .part(let part):
                if let current = try currentCapture(), part.identity == current.identity, part.generation == current.generation,
                   part.holds(at: now) { return .part(part) }
            case .unreadable:
                break
            }
            if erasing { try eraseOpenLocked() }
            return .none
        }
    }

    // MARK: Writing (the app)

    /// Writes the keys part. With a keys part and a generation file that agree, the identity, the generation and the HMAC key
    /// stay and the rest is replaced; otherwise the keys part is created anew: a new identity, the generation file started
    /// again, a new HMAC key, no open part and no handled file of the old identity. Returns what to capture for writes of the
    /// open part.
    @discardableResult
    public func storeKeys(_ input: PushKeysInput) throws -> SnapshotCapture {
        try storeKeysReporting(input).capture
    }

    /// ``storeKeys(_:)``, also saying whether the keys part was created anew (a new identity, the generation file started again).
    public func storeKeysReporting(_ input: PushKeysInput) throws -> (capture: SnapshotCapture, created: Bool) {
        try coordination.run {
            let wrapped = Data(try wrapper.wrap(input.relaySeed)).base64EncodedString()
            if let current = try currentCapture(), case .part(let existing) = try loadKeys() {
                var part = existing
                part.sessions = input.sessions
                part.relayURL = input.relayURL
                part.vaultRelayKey = input.vaultRelayKey
                part.wrappedRelaySeed = wrapped
                part.previews = input.previews
                part.unlockID = input.unlockID
                try save(part, purpose: Self.keysPurpose, name: Self.keysName)
                return (current, false)
            }
            let identity = Self.newIdentity()
            // The old identity's leftovers go first; the new generation file then makes anything that remains unusable.
            try SnapshotFiles.remove(url(Self.openName), durable: true)
            try SnapshotFiles.remove(url(Self.handledName))
            try save(
                PushGenerationFile(identity: identity, generation: 1), purpose: Self.generationPurpose, name: Self.generationName,
                full: true
            )
            let part = PushKeysPart(
                identity: identity, sessions: input.sessions, relayURL: input.relayURL, vaultRelayKey: input.vaultRelayKey,
                wrappedRelaySeed: wrapped, hmacKey: Data(Self.randomBytes(32)).base64EncodedString(), previews: input.previews,
                unlockID: input.unlockID
            )
            try save(part, purpose: Self.keysPurpose, name: Self.keysName)
            return (SnapshotCapture(identity: identity, generation: 1), true)
        }
    }

    /// Writes the open part against [capture], within one coordinated section: only if the generation and the identity are the
    /// ones captured and a keys part of that identity exists. [mode] `.create` is the vault's opening; `.replace` replaces a
    /// part only if present (readable, current) with the same `unlock_id`.
    public func writeOpen(_ input: PushOpenInput, capture: SnapshotCapture, mode: OpenMode) throws -> OpenWrite {
        try coordination.run {
            guard let current = try currentCapture(), current == capture else { return .moved }
            if mode == .replace {
                guard case .part(let existing) = try loadOpen(), existing.identity == capture.identity,
                      existing.generation == capture.generation, existing.unlockID == input.unlockID else { return .notPresent }
            }
            let names = input.previews.showsNames ? input.names : nil
            let part = PushOpenPart(
                identity: capture.identity, generation: capture.generation, unlockID: input.unlockID,
                expiresAt: Int64(input.expiresAt.timeIntervalSince1970), previewNames: input.previews.showsNames,
                previewText: input.previews.showsText, cover: input.cover, names: names
            )
            try save(part, purpose: Self.openPurpose, name: Self.openName)
            return .written
        }
    }

    /// Erases the open part: the generation is raised first, durably, and only then is the part deleted. With no readable
    /// generation file there is nothing to raise (only the app creates it), and the part is deleted.
    public func eraseOpen() throws {
        try coordination.run(creating: false) { try eraseOpenLocked() }
    }

    /// Erases everything of the snapshot (a wipe, Off, an unlink, a transfer away, an account change): the open part (the
    /// generation raised first), the keys part, its Secure Enclave key, the handled file and, last, the generation file. Goes
    /// on past a failure and throws the first at the end, so that a later call finishes it.
    public func eraseAll() throws {
        try coordination.run(creating: false) { try eraseAllLocked() }
    }

    private func eraseAllLocked() throws {
        var failure: (any Error)?
        func attempt(_ step: () throws -> Void) {
            do { try step() } catch { failure = failure ?? error }
        }
        attempt { try eraseOpenLocked() }
        attempt { try SnapshotFiles.remove(url(Self.keysName)) }
        attempt { try wrapper.deleteKey() }
        attempt { try SnapshotFiles.remove(url(Self.handledName)) }
        attempt { try SnapshotFiles.remove(url(Self.generationName)) }
        if let failure { throw failure }
    }

    // MARK: Inside a section

    private enum Loaded<T> {
        case part(T)
        case missing
        case unreadable
    }

    private func load<T: Decodable>(
        _ type: T.Type, purpose: String, name: String, using provider: (any SnapshotKeyProvider)? = nil
    ) throws -> Loaded<T> {
        switch SnapshotFiles.read(url(name)) {
        case .missing: return .missing
        case .failed: throw PushSnapshotError.unavailable
        case .found(let blob):
            // A key that cannot be read is "unavailable", never "unreadable" (a file is not judged damaged for it).
            let key = try (provider ?? keys).key()
            guard let plain = try? SnapshotBlob.open(key, purpose: purpose, blob),
                  let part = try? JSONDecoder().decode(T.self, from: Data(plain)) else { return .unreadable }
            return .part(part)
        }
    }

    /// [full]: the generation file's writes go to the drive (`F_FULLFSYNC`): it is the one durable invalidation point.
    private func save(
        _ value: some Encodable, purpose: String, name: String, full: Bool = false, using provider: (any SnapshotKeyProvider)? = nil
    ) throws {
        let plain = Array(try JSONEncoder().encode(value))
        let sealed = try SnapshotBlob.seal(try (provider ?? keys).key(), purpose: purpose, plain)
        try SnapshotFiles.atomicWrite(sealed, to: url(name), full: full)
    }

    private func loadKeys() throws -> KeysRead {
        switch try load(PushKeysPart.self, purpose: Self.keysPurpose, name: Self.keysName) {
        case .missing: .missing
        case .unreadable: .unreadable
        case .part(let part): part.version == PushKeysPart.version ? .part(part) : .unreadable
        }
    }

    private func loadOpen() throws -> Loaded<PushOpenPart> {
        switch try load(PushOpenPart.self, purpose: Self.openPurpose, name: Self.openName) {
        case .part(let part) where part.version != PushOpenPart.version: .unreadable
        case let other: other
        }
    }

    private func loadGeneration(using provider: (any SnapshotKeyProvider)? = nil) throws -> Loaded<PushGenerationFile> {
        try load(PushGenerationFile.self, purpose: Self.generationPurpose, name: Self.generationName, using: provider)
    }

    private func currentCapture() throws -> SnapshotCapture? {
        guard case .part(let generation) = try loadGeneration(), case .part(let keys) = try loadKeys(),
              generation.identity == keys.identity else { return nil }
        return SnapshotCapture(identity: generation.identity, generation: generation.generation)
    }

    private func eraseOpenLocked() throws {
        // The generation first. When it cannot be raised the part is deleted all the same, and the failure is thrown after, so
        // that the caller raises it as soon as it can.
        var failure: (any Error)?
        do {
            if case .part(var generation) = try loadGeneration(using: erasingKeys) {
                generation.generation &+= 1
                try save(generation, purpose: Self.generationPurpose, name: Self.generationName, full: true, using: erasingKeys)
            }
        } catch PushSnapshotError.keyMissing {
            // No key: nothing can read the part (the extension's side included), so there is nothing to raise; the part goes.
        } catch {
            failure = error
        }
        try SnapshotFiles.remove(url(Self.openName), durable: true)
        if let failure { throw failure }
    }

    /// From the system's secure generator.
    static func randomBytes(_ count: Int) -> [UInt8] { (0 ..< count).map { _ in UInt8.random(in: 0 ... 255) } }

    static func newIdentity() -> String { randomBytes(16).map { String(format: "%02x", $0) }.joined() }
}

extension PushSnapshotStore {
    /// The first-run cleanup's and a wipe's erase of the app group's files (IOS-PLAN §6.9: "the first-run cleanup covers that
    /// group and the app group's files"): everything ``eraseAll()`` removes, best effort and with the generation raised first
    /// when the key is still readable, then the whole directory, whatever it holds (a stale file, a temporary file of an
    /// interrupted write). Throws only when the directory cannot be removed. Idempotent.
    public func eraseDirectory() throws {
        // Nothing there: nothing to coordinate on, and no directory is made to be removed.
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        try coordination.run(creating: false) {
            // The key may be gone or unreadable (a stale installation): the files go all the same.
            try? eraseAllLocked()
            do {
                try FileManager.default.removeItem(at: directory)
            } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
                return
            } catch {
                throw PushSnapshotError.unavailable
            }
        }
    }
}
