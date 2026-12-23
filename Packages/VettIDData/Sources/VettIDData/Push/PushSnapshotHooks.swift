import Foundation

/// The capture a request took before it learned the vault's state (``PushSnapshotHooks/beforeLearning``), handed back to the end
/// of that request (``PushSnapshotHooks/learningEnded``) so that each end counts for its own begin only. `none`: no capture was
/// taken (the push snapshot was not ready), and the end counts for nothing.
public struct PushLearningToken: Sendable, Equatable {
    public let epoch: Int?
    public init(epoch: Int?) { self.epoch = epoch }
    public static let none = PushLearningToken(epoch: nil)
}

/// What the app hears from the vault session for the push snapshot (IOS-PLAN §6.9, 0.1.98), and what it tells the session; set
/// by the app at launch, readable from any thread.
public final class PushSnapshotHooks: @unchecked Sendable {
    private let lock = NSLock()
    private var invalidatedStored: (@Sendable () -> Bool)?
    private var beforeLearningStored: (@MainActor @Sendable () async -> PushLearningToken)?
    private var learningEndedStored: (@MainActor @Sendable (PushLearningToken, Bool) -> Void)?
    private var learntStored: (@MainActor @Sendable () -> Void)?
    private var changedStored: (@MainActor @Sendable () -> Void)?

    public init() {}

    /// A `vault.held` or `vault.locking` was collected: the open part must be erased before the message is acked. Runs on the
    /// collecting thread and returns whether the erase was made (false: the message stays unacked, for its redelivery).
    public var invalidated: (@Sendable () -> Bool)? {
        get { lock.withLock { invalidatedStored } }
        set { lock.withLock { invalidatedStored = newValue } }
    }

    /// Awaited just before a request that tells the app the vault's state (an unlock, a status read, an owner check) is sent: the
    /// push snapshot's generation and identity are taken, and have been when this returns. The token it returns goes to the end.
    public var beforeLearning: (@MainActor @Sendable () async -> PushLearningToken)? {
        get { lock.withLock { beforeLearningStored } }
        set { lock.withLock { beforeLearningStored = newValue } }
    }

    /// Called once for each ``beforeLearning``, with its token, when the request it was taken for is over, on every path (an answer, an error, a
    /// cancellation): the next capture is then a new one. [learnedWrite]: the request ended in a state that is written as learned (an
    /// unlock that opened, a check that passed), and that write comes after this call, from the app's observation of the answer: the
    /// capture then stands until that write is done, so that a capture begun in between does not replace the one the answer was
    /// learned against.
    public var learningEnded: (@MainActor @Sendable (PushLearningToken, Bool) -> Void)? {
        get { lock.withLock { learningEndedStored } }
        set { lock.withLock { learningEndedStored = newValue } }
    }

    /// Called when a status read has finished and the phase it read is set (the push snapshot writes from what it learned).
    public var learnt: (@MainActor @Sendable () -> Void)? {
        get { lock.withLock { learntStored } }
        set { lock.withLock { learntStored = newValue } }
    }

    /// Called when what the keys part copies of the open session changed (the session keys, the relay URL or key, the opening's name).
    public var changed: (@MainActor @Sendable () -> Void)? {
        get { lock.withLock { changedStored } }
        set { lock.withLock { changedStored = newValue } }
    }
}
