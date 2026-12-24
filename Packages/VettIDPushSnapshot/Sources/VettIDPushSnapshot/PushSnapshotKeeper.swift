import CryptoKit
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

/// Where the app lock stands when the cover is written.
public enum PushLockPosition: Sendable, Equatable {
    /// The app lock is off: no cover.
    case off
    /// The app lock covers the app (locked, or its preferences not read yet).
    case covering
    /// The app is in front again after the background and the app lock has not applied the return yet: it may lock the moment it does.
    case returnNotJudged
    /// On, and the app is in front (judged) or in the background.
    case clear
}

/// The cover's start (IOS-PLAN §6.9): the app's move to the background plus the app lock's timeout; while the app is in
/// front, now plus the timeout or 2 minutes, whichever is longer (the app rewrites it each minute, so an app that dies in front
/// leaves a cover); none while the app lock is off. A cover that is none fails open, so where the app lock covers the app, has not
/// judged a return, or the boot session cannot be read, the cover has already passed.
public enum PushCoverRule {
    public static let inFrontMinimum: TimeInterval = 120
    public static let rewriteEvery: TimeInterval = 60

    /// A cover that has passed on any clock: its boot is not one the clock can have (chosen; not in the spec: the reader takes a
    /// cover of another boot session as passed).
    public static let passed = PushCover(boot: "", at: 0)

    /// [timeout]: the app lock's timeout in seconds. [backgroundedAt]: the app's move to the background on the continuous clock, nil
    /// while it is in front.
    public static func cover(
        _ position: PushLockPosition, timeout: TimeInterval, backgroundedAt: Double?,
        now: Double = PushClock.now(), boot: String = PushClock.boot()
    ) -> PushCover? {
        guard position != .off else { return nil }
        guard !boot.isEmpty else { return passed }
        switch position {
        case .off: return nil
        case .covering, .returnNotJudged: return PushCover(boot: boot, at: now)
        case .clear:
            if let backgroundedAt { return PushCover(boot: boot, at: backgroundedAt + timeout) }
            return PushCover(boot: boot, at: now + max(timeout, inFrontMinimum))
        }
    }
}

/// What one ``PushSnapshotKeeper/apply(_:learned:then:outcome:)`` did to the open part.
public enum ApplyOutcome: Sendable, Equatable {
    /// The open part was written.
    case wroteOpen
    /// Nothing to write to the open part (no open state, no capture since the last erase, or a replace with no part there).
    case noOpen
    /// The write was dropped: what it was captured against moved (or no usable capture), and the app is told (``onDropped``).
    case dropped
    /// A write or the erase owed failed; written again at the next change or learning.
    case failed
    /// Apple push is off or there are no keys: nothing is kept.
    case skipped
}

/// The app's side of the push snapshot: decides what to write when, in the order the spec fixes, one job at a time on its own
/// queue (file work never runs on the main thread), each job inside a background task.
///
/// - **Capture** (``beginLearning()``): taken, and awaited, before the request or event that tells the app the vault's state (an
///   unlock, a status read, a passed owner check). Every write until the next capture, a change write included, uses it, and is
///   made only if the generation, the identity and the keeper's own erase count have not moved. A capture that failed is a failed
///   capture: nothing is created against it. A write that is dropped calls ``onDropped``: the app captures again, reads the
///   vault's status and writes again from its answer.
/// - **Creation**: only a learned opening (``apply(_:learned:then:outcome:)`` with `learned: true`) creates the open part; a
///   change replaces it only if present with the same `unlock_id`.
/// - **Erase order**: ``closeOpen()`` and ``eraseAll()`` erase first (the generation raised, then the part deleted) and only
///   then call ``removeNamed``, which removes the notifications that carry names or text. An erase that failed is owed: it is made
///   again before anything is written and by ``retryOwed()``.
public final class PushSnapshotKeeper: @unchecked Sendable {
    private let store: PushSnapshotStore
    private let section: any PushSnapshotSection
    private let queue = DispatchQueue(label: "org.vettid.push-snapshot")
    private let lock = NSLock()
    /// Keys the digest of the last keys part written (the plaintext of what was written is not kept).
    private let digestKey = SymmetricKey(size: .bits256)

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

    private enum Captured {
        /// A generation and an identity were read.
        case value(SnapshotCapture)
        /// There was no snapshot at the capture (nothing, or a keys part and generation that do not agree).
        case nothing
        /// The capture could not be read: nothing is created against it.
        case failed
    }

    private var learning: (erases: Int, captured: Captured)?
    /// ``beginLearning()`` was asked for since the last erase.
    private var learningAsked = false
    /// The captures asked for and not yet answered by a learned write: while one is outstanding the oldest capture stands, so that
    /// a stale answer of the vault cannot be written against a newer capture (a generation taken after it was learned).
    private var outstanding = 0
    private var lastDigest: Data?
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

    /// How long the capture may take before it counts as failed.
    public static let captureTimeout: TimeInterval = 2

    /// The app is about to ask for the vault's state: the generation and the identity are taken now, and this returns only when
    /// they have been (so the request that follows goes out after the capture, never before it). A capture that is not done within
    /// [timeout] is a failed one (nothing is created against it); the late result is dropped.
    @discardableResult
    public func beginLearning(timeout: TimeInterval = PushSnapshotKeeper.captureTimeout) async -> LearningToken {
        let (mark, overlapping) = lock.withLock { () -> (Int, Bool) in
            learningAsked = true
            outstanding += 1
            return (erases, outstanding > 1)
        }
        // (chosen; not in the spec) An overlapping request keeps the capture already held for this erase count, whatever it says.
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            let once = Once()
            job { [self] in
                let captured: Captured
                do {
                    captured = try store.capture().map { .value($0) } ?? .nothing
                } catch {
                    captured = .failed
                }
                guard once.claim() else { return }
                // An erase asked for since: this capture is from before it.
                lock.withLock { if erases == mark, !(overlapping && learning?.erases == mark) { learning = (mark, captured) } }
                done.resume()
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [self] in
                guard once.claim() else { return }
                lock.withLock { if erases == mark, !(overlapping && learning?.erases == mark) { learning = (mark, .failed) } }
                done.resume()
            }
        }
        return LearningToken(epoch: mark)
    }

    /// What ``beginLearning(timeout:)`` gives back: the erase count at the begin. The end it is passed to counts only while that
    /// count still stands, so that the end of a request begun before an erase cannot end a newer request's capture.
    public struct LearningToken: Sendable, Equatable {
        public let epoch: Int
        public init(epoch: Int) { self.epoch = epoch }
        /// A request that took no capture (the app was not ready): its end counts for nothing.
        public static let none = LearningToken(epoch: -1)
    }

    /// The request that ``beginLearning(timeout:)`` was taken for is over (its answer is in, or it failed): the next capture is a
    /// new one and replaces this one. Called once for each begin, on every path, with the begin's own token; an erase since the
    /// begin zeroed the count this end would take from, so it counts for nothing.
    public func endLearning(_ token: LearningToken) {
        lock.withLock { if token.epoch == erases { outstanding = max(0, outstanding - 1) } }
    }

    /// Decides, once, which of two racing ends resumes a continuation.
    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var claimed = false
        func claim() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if claimed { return false }
            claimed = true
            return true
        }
    }

    /// How many erases were asked for so far: the epoch a capture's token carries.
    public var eraseEpoch: Int { lock.withLock { erases } }

    /// How many captures were asked for and not ended since the last erase.
    public var outstandingCaptures: Int { lock.withLock { outstanding } }

    /// Whether a capture has been asked for since the last erase: only then can a state be written.
    public var hasCapture: Bool { lock.withLock { learningAsked } }

    // MARK: Writing

    /// Writes what [state] says, against the last capture. [learned]: the app has just learned the vault is open and not
    /// held (an unlock's result, a passed check that ends a hold or a due check, a status read, Apple push turned on): it
    /// creates the open part. Otherwise the open part is only replaced. [then] runs after the writes, whatever they did;
    /// [outcome] says what they did.
    public func apply(
        _ state: PushSnapshotState, learned: Bool, then: (@Sendable () -> Void)? = nil,
        outcome: (@Sendable (ApplyOutcome) -> Void)? = nil
    ) {
        job { [self] in
            let result = perform(state, learned: learned)
            outcome?(result)
            then?()
        }
    }

    /// A narrower setting: written, in both parts, before it takes effect; when the write fails or none is made the open part is erased (the
    /// generation raised first) so that the wider setting cannot go on showing; [then] (the removal of the notifications that
    /// show more than it allows) runs after.
    public func narrow(_ state: PushSnapshotState, then: @escaping @Sendable () -> Void) {
        job { [self] in
            defer { then() }
            // Erased unless the write reached the open part, whatever else happened (off, no capture, a moved generation, no part of
            // this opening, a failed write): a valid wider part must not stay.
            guard perform(state, learned: false) != .wroteOpen else { return }
            lock.withLock {
                erases += 1
                learning = nil
                learningAsked = false
                outstanding = 0
            }
            performErase(.open)
        }
    }

    private func perform(_ state: PushSnapshotState, learned: Bool) -> ApplyOutcome {
        defer { state.keys?.wipeSeed() }
        guard state.on, let keys = state.keys else { return .skipped }
        retryOwedErase()
        guard lock.withLock({ eraseOwed }) == nil else { return .failed }
        let mark = lock.withLock { learning }
        let digest = digest(of: keys)
        do {
            var resolved = resolve(mark?.captured)
            if lock.withLock({ lastDigest }) != digest || (mark != nil && resolved.capture == nil) {
                let stored = try store.storeKeysReporting(keys)
                lock.withLock { lastDigest = digest }
                if let mark, resolved.capture == nil, !resolved.failed { resolved = adopt(stored, mark: mark) }
            }
            // No capture since the last erase (or since the app started): nothing is written to the open part.
            guard mark != nil else { return .noOpen }
            if resolved.failed || resolved.dropped {
                onDropped()
                return .dropped
            }
            guard let open = state.open, let usable = resolved.capture else { return .noOpen }
            return try writeOpen(open, usable, learned: learned)
        } catch {
            // Written again at the next change or learning.
            lock.withLock { lastDigest = nil }
            return .failed
        }
    }

    private func writeOpen(_ open: PushOpenInput, _ capture: SnapshotCapture, learned: Bool) throws -> ApplyOutcome {
        switch try store.writeOpen(open, capture: capture, mode: learned ? .create : .replace) {
        case .written: return .wroteOpen
        case .notPresent: return .noOpen
        case .moved:
            onDropped()
            return .dropped
        }
    }

    private struct Resolved {
        var capture: SnapshotCapture?
        var failed = false
        var dropped = false
    }

    private func resolve(_ captured: Captured?) -> Resolved {
        switch captured {
        case .value(let value)?: Resolved(capture: value)
        case .failed?: Resolved(failed: true)
        case .nothing?, nil: Resolved()
        }
    }

    /// Nothing was there at the capture. A keys part made anew starts a generation no older write can race; one that was there
    /// already appeared since (another process), and nothing is created against it.
    private func adopt(_ stored: (capture: SnapshotCapture, created: Bool), mark: (erases: Int, captured: Captured)) -> Resolved {
        guard stored.created else { return Resolved(dropped: true) }
        // The capture of the following writes, unless an erase came since.
        lock.withLock { if erases == mark.erases { learning = (mark.erases, .value(stored.capture)) } }
        return Resolved(capture: stored.capture)
    }

    /// A keyed digest of what the keys part copies, fed piece by piece (no buffer holding the seed is built).
    private func digest(of keys: PushKeysInput) -> Data {
        var mac = HMAC<SHA256>(key: digestKey)
        func add(_ bytes: some Sequence<UInt8>) {
            let array = Array(bytes)
            mac.update(data: withUnsafeBytes(of: UInt64(array.count).bigEndian) { Array($0) })
            mac.update(data: array)
        }
        add(keys.sessions.utf8)
        add(keys.relayURL.utf8)
        add(keys.vaultRelayKey.utf8)
        keys.secret.withBytes { add($0) }
        add(keys.previews.rawValue.utf8)
        add((keys.unlockID ?? "").utf8)
        add([keys.unlockID == nil ? 0 : 1])
        return Data(mac.finalize())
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
    ///
    /// Returns whether the erase was made (an erase owed from before is made with it): false when the open part may still be there,
    /// and the caller must not ack.
    @discardableResult
    public func closeOpenAndWait() -> Bool { eraseAndWait(.open) }

    /// ``eraseAll()``, returning when it is done: a wipe erases the keychain right after.
    @discardableResult
    public func eraseAllAndWait() -> Bool { eraseAndWait(.all) }

    private func eraseAndWait(_ kind: EraseKind) -> Bool {
        let result = Box<Bool>(false)
        erase(kind) { result.value = $0 }
        flush()
        return result.value
    }

    private final class Box<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: T
        init(_ value: T) { stored = value }
        var value: T {
            get { lock.withLock { stored } }
            set { lock.withLock { stored = newValue } }
        }
    }

    /// The erase every launch makes (IOS-PLAN §6.9: "at every launch").
    public func launch() {
        erase(.open)
    }

    /// Makes an owed erase again (and removes the notifications after it): called at lifecycle events and on a short timer while the
    /// app runs, so that an erase that failed twice is not left to the next write.
    public func retryOwed() {
        guard lock.withLock({ eraseOwed }) != nil else { return }
        job { [self] in
            guard lock.withLock({ eraseOwed }) != nil else { return }
            retryOwedErase()
            if lock.withLock({ eraseOwed }) == nil { removeNamed() }
        }
    }

    /// Whether an erase is owed (tests).
    public var owesErase: Bool { lock.withLock { eraseOwed != nil } }

    private func erase(_ kind: EraseKind, done: (@Sendable (Bool) -> Void)? = nil) {
        lock.withLock {
            erases += 1
            learning = nil
            learningAsked = false
            outstanding = 0
            if kind == .all { lastDigest = nil }
        }
        job { [self] in
            let made = performErase(kind)
            done?(made)
            removeNamed()
        }
    }

    /// Inside a job: erases, and owes the erase when it fails. An owed `.all` is made with it: a successful `.open` erase never clears
    /// an owed `.all`, it carries it out.
    @discardableResult
    private func performErase(_ kind: EraseKind) -> Bool {
        let effective: EraseKind = kind == .all || lock.withLock({ eraseOwed }) == .all ? .all : .open
        do {
            switch effective {
            case .open: try store.eraseOpen()
            case .all: try store.eraseAll()
            }
            lock.withLock {
                eraseOwed = nil
                if effective == .all { lastDigest = nil }
            }
            return true
        } catch {
            lock.withLock { eraseOwed = (effective == .all) ? .all : (eraseOwed ?? .open) }
            return false
        }
    }

    private func retryOwedErase() {
        guard let owed = lock.withLock({ eraseOwed }) else { return }
        performErase(owed)
    }

    private func job(_ work: @escaping @Sendable () -> Void) {
        let token = section.begin()
        queue.async { [section] in
            work()
            if let token { section.end(token) }
        }
    }
}
