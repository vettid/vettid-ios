import Foundation

/// What notifications show (Settings → "Show in notifications"; IOS-PLAN §6.7), as the snapshot keeps it. The raw values are
/// the app's own (`NotificationPreviews`).
public enum PushPreviews: String, Codable, CaseIterable, Sendable {
    case names
    case namesAndText = "names_and_text"
    case nothing

    /// Whether names may show.
    public var showsNames: Bool { self != .nothing }
    /// Whether message text may show.
    public var showsText: Bool { self == .namesAndText }
}

/// What the app hands the snapshot's keys part (IOS-PLAN §6.9, 0.1.98): the transport state the extension needs to collect and
/// open a wake's items. The `relaySeed` is the mailbox's relay key seed, wrapped by the store; never stored as given.
/// Copies of a value share one ``PushSecret`` (a class): zeroing the seed of one zeroes it in every copy.
public struct PushKeysInput: Sendable, Equatable {
    /// The session keys: the keyring's export, base64.
    public var sessions: String
    public var relayURL: String
    /// The vault's relay key (the sender check), as the device state holds it.
    public var vaultRelayKey: String
    public var relaySeed: [UInt8] { secret.bytes }
    /// The seed's holder: ``wipeSeed()`` zeroes it once it is wrapped.
    let secret: PushSecret
    public var previews: PushPreviews
    /// The `unlock_id` of the vault's latest unlock this phone learned.
    public var unlockID: String?

    public init(
        sessions: String, relayURL: String, vaultRelayKey: String, relaySeed: [UInt8], previews: PushPreviews, unlockID: String?
    ) {
        self.sessions = sessions
        self.relayURL = relayURL
        self.vaultRelayKey = vaultRelayKey
        self.secret = PushSecret(relaySeed)
        self.previews = previews
        self.unlockID = unlockID
    }
}

extension PushKeysInput {
    /// Zeroes the plaintext seed this input holds (called once the seed is wrapped). The input is unusable for a write after.
    public func wipeSeed() { secret.wipe() }
}

/// Secret bytes held by reference so that they can be zeroed in place; equal by content.
final class PushSecret: @unchecked Sendable, Equatable {
    private let lock = NSLock()
    private var stored: [UInt8]

    init(_ bytes: [UInt8]) { stored = bytes }

    var bytes: [UInt8] { lock.withLock { stored } }

    /// Reads the bytes in place, under the lock (no copy is made for the caller).
    func withBytes<T>(_ body: ([UInt8]) -> T) -> T { lock.withLock { body(stored) } }

    func wipe() {
        lock.withLock {
            for i in stored.indices { stored[i] = 0 }
            stored.removeAll()
        }
    }

    static func == (a: PushSecret, b: PushSecret) -> Bool { a.bytes == b.bytes }
}

/// The keys part's content, as the file holds it (before it is encrypted). Fields exactly as IOS-PLAN §6.9 lists them.
public struct PushKeysPart: Codable, Equatable, Sendable {
    public static let version = 1
    public var version = Self.version
    /// Random, new whenever the keys part is created anew (hex, 16 bytes).
    public var identity: String
    public var sessions: String
    public var relayURL: String
    public var vaultRelayKey: String
    /// The mailbox relay key's seed, wrapped under the snapshot's own Secure Enclave key (``SeedCopyWrapper``), base64.
    public var wrappedRelaySeed: String
    /// The device key for PUSH-GATEWAY §11.2 step 5's HMACs, base64 (32 bytes).
    public var hmacKey: String
    public var previews: PushPreviews
    public var unlockID: String?
}

/// A connection's names, as the open part carries them (the Content rules show them; no photo, no message text).
public struct PushConnectionName: Codable, Equatable, Sendable {
    public var id: String
    public var first: String
    public var last: String
    public var display: String

    public init(id: String, first: String, last: String, display: String) {
        self.id = id
        self.first = first
        self.last = last
        self.display = display
    }
}

public struct PushDeviceName: Codable, Equatable, Sendable {
    public var id: String
    public var name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

public struct PushNames: Codable, Equatable, Sendable {
    public var connections: [PushConnectionName]
    public var devices: [PushDeviceName]

    public static let none = PushNames(connections: [], devices: [])

    public init(connections: [PushConnectionName], devices: [PushDeviceName]) {
        self.connections = connections
        self.devices = devices
    }
}

/// When the app lock's cover starts, on the system's continuous clock with the boot it belongs to (IOS-PLAN §6.6, §6.9).
public struct PushCover: Codable, Equatable, Sendable {
    public var boot: String
    /// Seconds on ``PushClock``'s continuous clock.
    public var at: Double

    public init(boot: String, at: Double) {
        self.boot = boot
        self.at = at
    }
}

/// What the app hands the open part: the vault is open and not held (IOS-PLAN §6.9, 0.1.98).
public struct PushOpenInput: Sendable, Equatable {
    public var unlockID: String
    /// The owner check's deadline.
    public var expiresAt: Date
    public var names: PushNames
    public var cover: PushCover?
    /// The previews allowed now (the setting, as the app holds it).
    public var previews: PushPreviews

    public init(unlockID: String, expiresAt: Date, names: PushNames, cover: PushCover?, previews: PushPreviews) {
        self.unlockID = unlockID
        self.expiresAt = expiresAt
        self.names = names
        self.cover = cover
        self.previews = previews
    }
}

/// The open part's content: the previews as two flags, and the names only when names are allowed.
public struct PushOpenPart: Codable, Equatable, Sendable {
    public static let version = 1
    public var version = Self.version
    public var identity: String
    public var generation: UInt64
    public var unlockID: String
    /// Epoch seconds: the owner check's deadline.
    public var expiresAt: Int64
    public var previewNames: Bool
    public var previewText: Bool
    public var cover: PushCover?
    /// Present only while ``previewNames``.
    public var names: PushNames?

    /// Whether the part's expiry has not passed at [now].
    public func holds(at now: Date) -> Bool { Int64(now.timeIntervalSince1970) < expiresAt }
}

/// The generation file: the one durable invalidation point (IOS-PLAN §6.9). The identity ties it to the keys part.
struct PushGenerationFile: Codable, Equatable {
    var version = 1
    var identity: String
    var generation: UInt64
}

/// The generation and the identity the app took before the request or event that told it a state; a write is made only if
/// neither has moved since.
public struct SnapshotCapture: Equatable, Sendable {
    public let identity: String
    public let generation: UInt64
}

/// Whether the open part was written, or dropped because what it was captured against moved.
public enum OpenWrite: Equatable, Sendable {
    case written
    /// The generation or the identity moved since the capture, or there is no keys part.
    case moved
    /// A replace found no open part of the same `unlock_id` (only the vault's opening creates one).
    case notPresent
}

public enum OpenMode: Sendable {
    /// The vault's opening: creates the part.
    case create
    /// A later change: replaces the part only if present with the same `unlock_id`.
    case replace
}

/// What reading the open part found.
public enum OpenRead: Equatable, Sendable {
    case part(PushOpenPart)
    /// No part, or one that is not usable now (the part was erased when [erase] asked for it).
    case none
}

/// What reading the keys part found.
public enum KeysRead: Equatable, Sendable {
    case part(PushKeysPart)
    case missing
    /// There is a file that does not open.
    case unreadable
}
