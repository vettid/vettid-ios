import CryptoKit
import Foundation

/// The extension's file beside the snapshot (PUSH-GATEWAY §11.2 step 5, IOS-PLAN §6.9, 0.1.98): HMACs of the item ids it
/// notified, so that a later wake does not repeat them, and HMACs of the relay `msg_id` of each `vault.held` and `vault.locking` it
/// handled. Each entry is kept for 7 days. Nothing else is in it: no id, no name, no text. The HMACs are keyed by the keys part's
/// device key, so the file shows nothing of the ids themselves. The file is encrypted under the state files' key, like the others.
public struct HandledLedger: Codable, Equatable, Sendable {
    public static let version = 1
    /// How long an entry is kept (PUSH-GATEWAY §11.2 step 5).
    public static let retention: TimeInterval = 7 * 86_400
    /// A bound on each list (chosen; not in the spec: the oldest entries go first, so that the file stays small).
    public static let maxEntries = 2_048

    public enum Kind: String, Sendable {
        /// An item id notified.
        case notified
        /// A `vault.held` or `vault.locking`'s relay `msg_id` handled.
        case handled
    }

    var version = Self.version
    /// The snapshot's identity: a ledger of another identity is not this snapshot's.
    public var identity: String
    /// Hex HMAC → when it was recorded (epoch seconds).
    var notified: [String: Int64]
    var handled: [String: Int64]

    public init(identity: String) {
        self.identity = identity
        notified = [:]
        handled = [:]
    }

    /// The HMAC of [value] under [key] (the keys part's `hmacKey`, base64), in the [kind]'s domain: an id notified and a message
    /// handled never match each other. nil when the key is not 32 bytes.
    public static func mac(_ kind: Kind, _ value: String, key: String) -> String? {
        guard let raw = Data(base64Encoded: key), raw.count == 32 else { return nil }
        let data = Data("vettid/push-ledger/1".utf8) + [0] + Data(kind.rawValue.utf8) + [0] + Data(value.utf8)
        return HMAC<SHA256>.authenticationCode(for: data, using: SymmetricKey(data: raw)).map { String(format: "%02x", $0) }.joined()
    }

    public func contains(_ kind: Kind, _ mac: String, now: Date) -> Bool {
        guard let at = entries(kind)[mac] else { return false }
        return Double(at) + Self.retention > now.timeIntervalSince1970
    }

    public mutating func record(_ kind: Kind, _ mac: String, now: Date) {
        var e = entries(kind)
        e[mac] = Int64(now.timeIntervalSince1970)
        set(kind, Self.pruned(e, now: now))
    }

    /// Without the entries older than the retention, and without the oldest beyond the bound.
    public func pruned(now: Date) -> HandledLedger {
        var l = self
        l.notified = Self.pruned(notified, now: now)
        l.handled = Self.pruned(handled, now: now)
        return l
    }

    public var counts: (notified: Int, handled: Int) { (notified.count, handled.count) }

    /// The HMACs recorded under [kind] and not yet past their retention at [now].
    public func macs(_ kind: Kind, now: Date) -> Set<String> {
        Set(entries(kind).filter { Double($0.value) + Self.retention > now.timeIntervalSince1970 }.keys)
    }

    private func entries(_ kind: Kind) -> [String: Int64] { kind == .notified ? notified : handled }

    private mutating func set(_ kind: Kind, _ e: [String: Int64]) {
        if kind == .notified { notified = e } else { handled = e }
    }

    private static func pruned(_ e: [String: Int64], now: Date) -> [String: Int64] {
        let cutoff = Int64(now.timeIntervalSince1970 - retention)
        var kept = e.filter { $0.value > cutoff }
        if kept.count > maxEntries {
            let newest = kept.sorted { $0.value > $1.value }.prefix(maxEntries)
            kept = Dictionary(uniqueKeysWithValues: newest.map { ($0.key, $0.value) })
        }
        return kept
    }
}

/// What the extension does inside one coordinated section on the snapshot (IOS-PLAN §6.9: "the app and the extension read, write
/// and erase the snapshot under one file coordination"; the extension "reads the open part again, and hands its notification to
/// the system, inside that coordination"). Valid only inside ``PushSnapshotStore/section(creating:_:)``.
public struct SnapshotSection {
    let store: PushSnapshotStore

    public func keys() throws -> KeysRead { try store.loadKeys() }

    /// The open part if it is usable at [now]; otherwise none, and with [erasing] the part is erased (the generation raised first).
    public func open(now: Date, erasing: Bool) throws -> OpenRead {
        switch try store.loadOpen() {
        case .missing: return .none
        case .part(let part):
            if let current = try store.currentCapture(), part.identity == current.identity, part.generation == current.generation,
               part.holds(at: now) { return .part(part) }
        case .unreadable: break
        }
        if erasing { try store.eraseOpenLocked() }
        return .none
    }

    /// A `vault.held` or `vault.locking` is handled: the generation is raised (even with no open part) and the part erased, durably.
    /// Returns whether the generation was raised: false when there is no readable generation file of the keys part's identity (only
    /// the app creates it), and then nothing may be recorded as handled.
    public func invalidate() throws -> Bool {
        let current = try store.currentCapture()
        try store.eraseOpenLocked()
        return current != nil
    }

    /// The ledger: empty when there is none, when it does not open, or when it is another identity's.
    public func ledger(identity: String, now: Date) throws -> HandledLedger {
        switch try store.load(HandledLedger.self, purpose: PushSnapshotStore.handledPurpose, name: PushSnapshotStore.handledName) {
        case .part(let l) where l.identity == identity && l.version == HandledLedger.version: return l.pruned(now: now)
        case .part, .missing, .unreadable: return HandledLedger(identity: identity)
        }
    }

    public func save(_ ledger: HandledLedger) throws {
        try store.save(ledger, purpose: PushSnapshotStore.handledPurpose, name: PushSnapshotStore.handledName)
    }
}

extension PushSnapshotStore {
    static let handledPurpose = "push-snapshot.handled"

    /// Runs [body] in one coordinated section (short; it never spans a suspension). [creating]: false never makes the snapshot's
    /// directory (the extension reads what the app made).
    public func section<T>(creating: Bool = false, _ body: (SnapshotSection) throws -> T) throws -> T {
        try coordination.run(creating: creating) { try body(SnapshotSection(store: self)) }
    }

    /// Whether the extension already notified [itemID] (its ledger, with the device key of the keys part): the app checks it before it
    /// posts an item's notification, so that one the extension showed is not shown twice. False where there is no snapshot, keys
    /// part or ledger, or when any of them cannot be read: the app then posts as it would without an extension.
    public func wasNotified(_ itemID: String, now: Date = Date()) -> Bool {
        guard exists else { return false }
        let found: Bool? = try? section { s in
            guard case .part(let keys) = try s.keys(),
                  let mac = HandledLedger.mac(.notified, itemID, key: keys.hmacKey) else { return false }
            return try s.ledger(identity: keys.identity, now: now).contains(.notified, mac, now: now)
        }
        return found ?? false
    }

    /// Whether the snapshot's directory is there at all (the extension coordinates nothing before the app made it).
    public var exists: Bool { FileManager.default.fileExists(atPath: directory.path) }
}
