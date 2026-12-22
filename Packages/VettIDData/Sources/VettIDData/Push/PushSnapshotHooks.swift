import Foundation

/// What the app hears from the vault session for the push snapshot (IOS-PLAN §6.9, 0.1.98), and what it tells the session; set
/// by the app at launch, readable from any thread.
public final class PushSnapshotHooks: @unchecked Sendable {
    private let lock = NSLock()
    private var invalidatedStored: (@Sendable () -> Void)?
    private var beforeLearningStored: (@MainActor @Sendable () -> Void)?
    private var changedStored: (@MainActor @Sendable () -> Void)?

    public init() {}

    /// A `vault.held` or `vault.locking` was collected: the open part must be erased before the message is acked. Runs on the
    /// collecting thread and returns when the erase is done.
    public var invalidated: (@Sendable () -> Void)? {
        get { lock.withLock { invalidatedStored } }
        set { lock.withLock { invalidatedStored = newValue } }
    }

    /// Called just before a request that tells the app the vault's state (an unlock, a status read, an owner check): the push
    /// snapshot's generation and identity are taken then.
    public var beforeLearning: (@MainActor @Sendable () -> Void)? {
        get { lock.withLock { beforeLearningStored } }
        set { lock.withLock { beforeLearningStored = newValue } }
    }

    /// Called when what the keys part copies of the open session changed (the session keys, the relay URL or key, the opening's name).
    public var changed: (@MainActor @Sendable () -> Void)? {
        get { lock.withLock { changedStored } }
        set { lock.withLock { changedStored = newValue } }
    }
}
