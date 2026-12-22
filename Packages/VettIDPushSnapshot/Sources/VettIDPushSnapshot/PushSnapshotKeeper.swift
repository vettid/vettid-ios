import Foundation

/// What the app knows that the snapshot copies (IOS-PLAN §6.9, 0.1.98), computed by the app at the moment it asks for a write.
public struct PushSnapshotState: Sendable, Equatable {
    /// Apple push is on (P-1a: notifications allowed): the keys part is written and kept current.
    public var on: Bool
    /// What the keys part copies; nil while there is no vault device.
    public var keys: PushKeysInput?
    /// Set while the vault is open and not held; nil otherwise.
    public var open: PushOpenInput?

    public init(on: Bool, keys: PushKeysInput?, open: PushOpenInput?) {
        self.on = on
        self.keys = keys
        self.open = open
    }
}

/// A background task around a coordinated section (the app holds one so that an erase or a write that has begun finishes
/// before the app is suspended).
public protocol PushSnapshotSection: Sendable {
    func begin() -> Int?
    func end(_ token: Int)
}

public struct NoSection: PushSnapshotSection {
    public init() {}
    public func begin() -> Int? { nil }
    public func end(_ token: Int) {}
}

/// The cover's start (IOS-PLAN §6.9): the app's move to the background plus the app lock's timeout; while the app is in
/// front, now plus the timeout or 2 minutes, whichever is longer (the app rewrites it each minute, so an app that dies in front
/// leaves a cover); none while the app lock is off.
public enum PushCoverRule {
    public static let inFrontMinimum: TimeInterval = 120
    public static let rewriteEvery: TimeInterval = 60

    /// [timeout]: the app lock's timeout in seconds, nil when the app lock is off. [backgroundedAt]: the app's move to the
    /// background on the continuous clock, nil while it is in front.
    public static func cover(
        timeout: TimeInterval?, backgroundedAt: Double?, now: Double = PushClock.now(), boot: String = PushClock.boot()
    ) -> PushCover? {
        guard let timeout, !boot.isEmpty else { return nil }
        if let backgroundedAt { return PushCover(boot: boot, at: backgroundedAt + timeout) }
        return PushCover(boot: boot, at: now + max(timeout, inFrontMinimum))
    }
}

/// The app's side of the push snapshot: decides what to write when, in the order the spec fixes, one job at a time on its own
/// queue (file work never runs on the main thread), each job inside a background task.
///
/// - **Capture** (``beginLearning()``): taken before the request or event that tells the app the vault's state (an unlock, a
///   status read, a passed owner check). Every write until the next capture, a change write included, uses it, and is made
///   only if the generation, the identity and the keeper's own erase count have not moved. A write that is dropped calls
///   ``onDropped``: the app captures again, reads the vault's status and writes again from its answer.
/// - **Creation**: only a learned opening (``apply(_:learned:then:)`` with `learned: true`) creates the open part; a change
///   replaces it only if present with the same `unlock_id`.
/// - **Erase order**: ``closeOpen()`` and ``eraseAll()`` erase first (the generation raised, then the part deleted) and only
///   then call ``removeNamed``, which removes the notifications that carry names or text.
public final class PushSnapshotKeeper: @unchecked Sendable {
    private let store: PushSnapshotStore
    private let section: any PushSnapshotSection
    private let queue = DispatchQueue(label: "org.vettid.push-snapshot")
    private let lock = NSLock()

    /// Removes the delivered and pending notifications that carry names or message text (called after each erase).
    public var removeNamed: @Sendable () -> Void {
        get { lock.withLock { removeNamedStored } }
        set { lock.withLock { removeNamedStored = newValue } }
    }

    /// A write was dropped because what it was captured against moved.
    public var onDropped: @Sendable () -> Void {
        get { lock.withLock { onDroppedStored } }
        set { lock.withLock { onDroppedStored = newValue } }
    }

    private var removeNamedStored: @Sendable () -> Void = {}
    private var onDroppedStored: @Sendable () -> Void = {}
    /// Bumped, synchronously, by every erase this keeper is asked for: a capture from before one is stale.
    private var erases = 0
    private var learning: (erases: Int, capture: SnapshotCapture?)?
    /// ``beginLearning()`` was asked for since the last erase.
    private var learningAsked = false
    private var lastKeys: PushKeysInput?
    /// An erase that failed: it is made again before anything is written.
    private var eraseOwed: EraseKind?

    private enum EraseKind { case open, all }

    public init(store: PushSnapshotStore, section: any PushSnapshotSection = NoSection()) {
        self.store = store
        self.section = section
    }

    /// Waits for the jobs queued so far (tests; a caller that must know a write is done).
    public func flush() { queue.sync {} }

    // MARK: Capture

    /// The app is about to ask for the vault's state: the generation and the identity are taken now.
    public func beginLearning() {
        let mark = lock.withLock { () -> Int in
            learningAsked = true
            return erases
        }
        job { [self] in
            let capture = (try? store.capture()) ?? nil
            // An erase asked for since: this capture is from before it.
            lock.withLock { if erases == mark { learning = (mark, capture) } }
        }
    }

    /// Whether a capture has been asked for since the last erase: only then can a state be written.
    public var hasCapture: Bool { lock.withLock { learningAsked } }

    // MARK: Writing

    /// Writes what [state] says, against the last capture. [learned]: the app has just learned the vault is open and not
    /// held (an unlock's result, a passed check that ends a hold or a due check, a status read, Apple push turned on): it
    /// creates the open part. Otherwise the open part is only replaced. [then] runs after the writes, whatever they did.
    public func apply(_ state: PushSnapshotState, learned: Bool, then: (@Sendable () -> Void)? = nil) {
        job { [self] in
            defer { then?() }
            guard state.on, let keys = state.keys else { return }
            retryOwedErase()
            guard lock.withLock({ eraseOwed }) == nil else { return }
            let mark = lock.withLock { learning }
            var capture = mark?.capture
            do {
                if lock.withLock({ lastKeys }) != keys || (mark != nil && capture == nil) {
                    let current = try store.storeKeys(keys)
                    lock.withLock { lastKeys = keys }
                    // A keys part made anew (nothing was there at the capture) starts a generation no older write can race.
                    if mark != nil, capture == nil { capture = current }
                }
                // No capture since the last erase (or since the app started): nothing is written to the open part.
                guard let open = state.open, let usable = capture, mark != nil else { return }
                let result = try store.writeOpen(open, capture: usable, mode: learned ? .create : .replace)
                if result == .moved { onDropped() }
            } catch {
                // Written again at the next change or learning.
                lock.withLock { lastKeys = nil }
            }
        }
    }

    /// A narrower setting: written, in both parts, before it takes effect; [then] (the removal of the notifications that
    /// show more than it allows) runs after.
    public func narrow(_ state: PushSnapshotState, then: @escaping @Sendable () -> Void) {
        apply(state, learned: false, then: then)
    }

    // MARK: Erasing

    /// The vault stopped being open (a lock, a hold, a close) or the app starts: the open part is erased, then the notifications
    /// that carry names or text are removed.
    public func closeOpen() {
        erase(.open)
    }

    /// A wipe, Off, this device unlinked or transferred away, an account change: everything of the snapshot is erased, then
    /// the notifications that carry names or text are removed.
    public func eraseAll() {
        erase(.all)
    }

    /// ``closeOpen()``, returning when the erase is done (and the removal asked for): for a caller that must not go on before it, such
    /// as a collector about to ack the message that ended the opening. Never call it from the keeper's own queue.
    public func closeOpenAndWait() {
        erase(.open)
        flush()
    }

    /// ``eraseAll()``, returning when it is done: a wipe erases the keychain right after.
    public func eraseAllAndWait() {
        erase(.all)
        flush()
    }

    /// The erase every launch makes (IOS-PLAN §6.9: "at every launch").
    public func launch() {
        erase(.open)
    }

    private func erase(_ kind: EraseKind) {
        lock.withLock {
            erases += 1
            learning = nil
            learningAsked = false
            if kind == .all { lastKeys = nil }
        }
        job { [self] in
            do {
                switch kind {
                case .open: try store.eraseOpen()
                case .all: try store.eraseAll()
                }
                lock.withLock { eraseOwed = nil }
            } catch {
                lock.withLock { eraseOwed = (eraseOwed == .all || kind == .all) ? .all : .open }
            }
            removeNamed()
        }
    }

    private func retryOwedErase() {
        guard let owed = lock.withLock({ eraseOwed }) else { return }
        do {
            switch owed {
            case .open: try store.eraseOpen()
            case .all: try store.eraseAll()
            }
            lock.withLock { eraseOwed = nil }
        } catch {
            return
        }
    }

    private func job(_ work: @escaping @Sendable () -> Void) {
        let token = section.begin()
        queue.async { [section] in
            work()
            if let token { section.end(token) }
        }
    }
}
