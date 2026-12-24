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
    ///
    /// The part is erased even when the generation cannot be read (a transient read or key failure): that failure is then thrown, so
    /// the caller knows nothing may be recorded and shows nothing that names anyone.
    public func invalidate() throws -> Bool {
        let current: SnapshotCapture?
        var failure: (any Error)?
        do {
            current = try store.currentCapture()
        } catch {
            current = nil
            failure = error
        }
        try store.eraseOpenLocked()
        if let failure { throw failure }
        return current != nil
    }

    /// ``invalidate()`` for the keys part of [identity] only: where the keys part now readable is another identity's (the app linked
    /// again since the wake collected), nothing is raised or erased, so the new account's part stays, and false is returned.
    public func invalidate(identity: String) throws -> Bool {
        // A keys part that cannot be read (a transient key failure) does not stop the erase: the part is erased all the same.
        if let read = try? store.loadKeys(), case .part(let keys) = read, keys.identity != identity { return false }
        return try invalidate()
    }

    /// The ledger: empty when there is none, when it does not open, or when it is another identity's. [pruning]: false keeps the
    /// entries past their retention and beyond the bound: its answers at [now] are the same, except that an entry the bound would drop
    /// still counts. The extension reads it so before its hand-over, and prunes only by its records, which come after.
    public func ledger(identity: String, now: Date, pruning: Bool = true) throws -> HandledLedger {
        switch try store.load(HandledLedger.self, purpose: PushSnapshotStore.handledPurpose, name: PushSnapshotStore.handledName) {
        case .part(let l) where l.identity == identity && l.version == HandledLedger.version: return pruning ? l.pruned(now: now) : l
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

    /// The items the extension notified, as the app can ask about them: the ledger's HMACs and the keys part's device key, read in one
    /// coordinated section. nil where there is no snapshot, keys part or ledger, or when any of them cannot be read: the app then posts
    /// as it would without an extension.
    public func notifiedSet(now: Date = Date()) -> NotifiedSet? {
        guard exists else { return nil }
        return try? section { s -> NotifiedSet? in
            guard case .part(let keys) = try s.keys() else { return nil }
            return NotifiedSet(key: keys.hmacKey, macs: try s.ledger(identity: keys.identity, now: now).macs(.notified, now: now))
        }
    }

    /// Whether the extension already notified [itemID] (see ``notifiedSet(now:)``).
    public func wasNotified(_ itemID: String, now: Date = Date()) -> Bool { notifiedSet(now: now)?.contains(itemID) ?? false }

    /// Whether the snapshot's directory is there at all (the extension coordinates nothing before the app made it).
    public var exists: Bool { FileManager.default.fileExists(atPath: directory.path) }
}

/// What the extension's ledger held when it was read: asks "was this item notified" without any more reading.
public struct NotifiedSet: Sendable {
    let key: String
    let macs: Set<String>

    public func contains(_ itemID: String) -> Bool {
        guard let mac = HandledLedger.mac(.notified, itemID, key: key) else { return false }
        return macs.contains(mac)
    }
}

/// The app's questions to the extension's ledger, one read for a batch: the read runs off the caller's thread, is shared by the
/// questions that come while it runs and for [freshFor] after it, and the whole wait of a question, the read of the section included,
/// ends after [timeout]: a question not answered then is "not notified" (the item posts as it would without an extension).
public final class NotifiedLookup: @unchecked Sendable {
    private let read: @Sendable () -> NotifiedSet?
    private let timeout: Duration
    private let freshFor: Duration
    private let lock = NSLock()
    private var cached: (set: NotifiedSet?, at: ContinuousClock.Instant)?
    private var inFlight: Task<NotifiedSet?, Never>?

    public init(timeout: Duration = .seconds(1), freshFor: Duration = .seconds(1), read: @escaping @Sendable () -> NotifiedSet?) {
        self.timeout = timeout
        self.freshFor = freshFor
        self.read = read
    }

    public func contains(_ itemID: String) async -> Bool {
        await current()?.contains(itemID) ?? false
    }

    private func current() async -> NotifiedSet? {
        let task: Task<NotifiedSet?, Never> = lock.withLock {
            if let cached, cached.at.duration(to: .now) < freshFor { return Task { cached.set } }
            if let inFlight { return inFlight }
            let read = read
            let started = Task.detached { () -> NotifiedSet? in
                let set = read()
                self.finished(set)
                return set
            }
            inFlight = started
            return started
        }
        return await Self.first(task, within: timeout)
    }

    private func finished(_ set: NotifiedSet?) {
        lock.withLock {
            cached = (set, .now)
            inFlight = nil
        }
    }

    /// [task]'s answer, or nil when it is not there in [wait]; the first of the two wins and the caller does not wait for the other.
    private static func first(_ task: Task<NotifiedSet?, Never>, within wait: Duration) async -> NotifiedSet? {
        await withCheckedContinuation { (continuation: CheckedContinuation<NotifiedSet?, Never>) in
            let once = Once(continuation)
            Task { once.finish(await task.value) }
            Task {
                try? await Task.sleep(for: wait)
                once.finish(nil)
            }
        }
    }

    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<NotifiedSet?, Never>?

        init(_ continuation: CheckedContinuation<NotifiedSet?, Never>) { self.continuation = continuation }

        func finish(_ answer: NotifiedSet?) {
            let c = lock.withLock { () -> CheckedContinuation<NotifiedSet?, Never>? in
                defer { continuation = nil }
                return continuation
            }
            c?.resume(returning: answer)
        }
    }
}
