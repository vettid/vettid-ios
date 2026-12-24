import CryptoKit
import Foundation
import Testing
import VettIDData
import VettIDPushSnapshot
@testable import VettID

/// The captures an unlock or a passed check keeps until its learned write is done (``AppPushSnapshot/captureEnded(_:learnedWrite:)``):
/// the limit after which they end, and what ends them (IOS-PLAN §6.9).
@MainActor @Suite(.serialized) struct PushSnapshotHeldTests {
    private struct Key: SnapshotKeyProvider {
        func key() throws -> SymmetricKey { SymmetricKey(data: Array(repeating: 7, count: 32)) }
    }

    private struct Wrapper: SeedCopyWrapper {
        func wrap(_ seed: [UInt8]) throws -> [UInt8] { seed }
        func unwrap(_ blob: [UInt8]) throws -> [UInt8] { blob }
        func deleteKey() throws {}
    }

    @MainActor private struct World {
        let keeper: PushSnapshotKeeper
        let snapshot: AppPushSnapshot

        init(heldFor: Duration = .seconds(30)) {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("vettid-held-\(UUID().uuidString)", isDirectory: true)
                .appendingPathComponent(PushSnapshotStore.directoryName, isDirectory: true)
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            keeper = PushSnapshotKeeper(
                store: PushSnapshotStore(directory: directory, keys: Key(), wrapper: Wrapper(), coordination: NoCoordination())
            )
            snapshot = AppPushSnapshot(keeper: keeper)
            snapshot.heldFor = heldFor
        }

        /// A request that took a capture and ended in a state to be written as learned.
        func holdOne() async {
            let token = PushLearningToken(epoch: await keeper.beginLearning().epoch)
            snapshot.captureEnded(token, learnedWrite: true)
        }
    }

    /// Waits until [done] or [wait] is over.
    private func poll(_ wait: Duration, until done: () -> Bool) async {
        let end = ContinuousClock.now + wait
        while !done(), ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(5)) }
    }

    @Test func aCaptureHeldForALearnedWriteEndsAtTheLimit() async {
        let w = World(heldFor: .milliseconds(100))
        await w.holdOne()
        #expect(w.snapshot.heldCount == 1 && w.keeper.outstandingCaptures == 1)
        await poll(.seconds(3)) { w.snapshot.heldCount == 0 }
        #expect(w.snapshot.heldCount == 0 && w.keeper.outstandingCaptures == 0, "ended whatever happened")
    }

    @Test func aLaterCaptureHeldDoesNotExtendTheLimitOfTheOldest() async {
        let w = World(heldFor: .seconds(1))
        let start = ContinuousClock.now
        await w.holdOne()
        try? await Task.sleep(for: .milliseconds(600))
        await w.holdOne()
        #expect(w.snapshot.heldCount == 2)
        // The limit counts from the first: it ends both at about 1 s, not 1.6 s after the second was held.
        await poll(.seconds(5)) { w.snapshot.heldCount == 0 }
        let took = ContinuousClock.now - start
        #expect(w.snapshot.heldCount == 0 && w.keeper.outstandingCaptures == 0)
        #expect(took >= .milliseconds(950), "not before the limit")
        #expect(took < .milliseconds(1550), "not counted from the second")
    }

    @Test func aHoldLeftAfterAPartialReleaseKeepsItsOwnLimit() async {
        let w = World(heldFor: .seconds(3))
        let start = ContinuousClock.now
        await w.holdOne()
        let applied = (epoch: w.keeper.eraseEpoch, holds: w.snapshot.holdCount)
        try? await Task.sleep(for: .seconds(1))
        await w.holdOne()
        try? await Task.sleep(for: .seconds(1))
        w.snapshot.learned(.wroteOpen, epoch: applied.epoch, holds: applied.holds)
        #expect(w.snapshot.heldCount == 1)
        // The one left was held at 1 s: it ends at about 4 s, not 3 s after the release (5 s).
        await poll(.seconds(8)) { w.snapshot.heldCount == 0 }
        let took = ContinuousClock.now - start
        #expect(w.snapshot.heldCount == 0 && w.keeper.outstandingCaptures == 0)
        #expect(took >= .milliseconds(3900), "not before its limit")
        #expect(took < .milliseconds(4700), "not counted from the release")
    }

    /// The limit set before an erase is void with it: it drops the holds that erase made void and does not end a hold taken after the
    /// erase before that hold's own limit (the drop the erase's hook queues may not have run yet).
    @Test func aLimitSetBeforeAnEraseDoesNotEndAHoldTakenAfterIt() async {
        // A 3 s limit with 1.8 s waits: 1.2 s of margin on each side.
        let w = World(heldFor: .seconds(3))
        await w.holdOne()
        // An erase whose drop of the void holds has not run: the hold of the earlier epoch is still listed.
        _ = w.keeper.closeOpenAndWait()
        try? await Task.sleep(for: .milliseconds(1800))
        await w.holdOne()
        #expect(w.snapshot.heldCount == 2)
        // The first limit runs out at 3 s: only the void hold goes.
        try? await Task.sleep(for: .milliseconds(1800))
        #expect(w.snapshot.heldCount == 1, "the hold taken after the erase waits for its own limit (ends at about 4.8 s)")
        await poll(.seconds(5)) { w.snapshot.heldCount == 0 }
        #expect(w.snapshot.heldCount == 0 && w.keeper.outstandingCaptures == 0)
    }

    @Test func aRequestThatLearnedNothingEndsAtOnce() async {
        let w = World()
        let token = PushLearningToken(epoch: await w.keeper.beginLearning().epoch)
        w.snapshot.captureEnded(token)
        #expect(w.snapshot.heldCount == 0 && w.keeper.outstandingCaptures == 0)
    }

    @Test func aWriteThatUsedTheCaptureEndsTheHeldOnesAndOtherResultsDoNot() async {
        let w = World()
        await w.holdOne()
        for other in [ApplyOutcome.noOpen, .skipped, .failed] {
            w.snapshot.learned(other)
            #expect(w.snapshot.heldCount == 1, "\(other) is not this request's write")
        }
        w.snapshot.learned(.wroteOpen)
        #expect(w.snapshot.heldCount == 0)
        await w.holdOne()
        w.snapshot.learned(.dropped)
        #expect(w.snapshot.heldCount == 0)
    }

    @Test func anEraseOrTheVaultNotBeingOpenEndsTheHeldOnes() async {
        let w = World()
        await w.holdOne()
        w.snapshot.cleared(.lock)
        #expect(w.snapshot.heldCount == 0, "a lock")
        await w.holdOne()
        w.snapshot.cleared(.hold)
        #expect(w.snapshot.heldCount == 0, "a hold")
        await w.holdOne()
        w.snapshot.cleared(.wipe)
        #expect(w.snapshot.heldCount == 0, "a wipe")
        await w.holdOne()
        w.snapshot.off()
        #expect(w.snapshot.heldCount == 0, "off")
        await w.holdOne()
        w.snapshot.wiped()
        #expect(w.snapshot.heldCount == 0, "wiped")
        await w.holdOne()
        w.snapshot.stoppedBeingOpen()
        #expect(w.snapshot.heldCount == 0, "the vault stopped being open")
        #expect(!w.snapshot.heldLimitRunning)
        await w.holdOne()
        w.snapshot.erasedForSignOut()
        #expect(w.snapshot.heldCount == 0 && !w.snapshot.heldLimitRunning, "a sign-out")
    }

    /// A narrower setting that had to erase the open part makes the holds void: they and their limit go.
    @Test func aNarrowErasingTheOpenPartDropsTheHeldOnesAndTheirLimit() async {
        let w = World()
        await w.holdOne()
        w.snapshot.dropVoidHolds()
        #expect(w.snapshot.heldCount == 1 && w.snapshot.heldLimitRunning, "no erase: the hold stands")
        w.keeper.closeOpenAndWait()
        w.snapshot.dropVoidHolds()
        #expect(w.snapshot.heldCount == 0 && !w.snapshot.heldLimitRunning)
    }

    /// A learned write's outcome releases the holds taken before it was applied, and only those, and only within the same erase epoch.
    @Test func anOutcomeReleasesOnlyTheHoldsTakenBeforeItsWrite() async {
        let w = World()
        await w.holdOne()
        let applied = (epoch: w.keeper.eraseEpoch, holds: w.snapshot.holdCount)
        await w.holdOne()
        w.snapshot.learned(.wroteOpen, epoch: applied.epoch, holds: applied.holds)
        #expect(w.snapshot.heldCount == 1, "the newer hold waits for its own write")
        #expect(w.snapshot.heldLimitRunning, "and its limit runs")
        w.snapshot.learned(.dropped, epoch: applied.epoch + 1, holds: w.snapshot.holdCount)
        #expect(w.snapshot.heldCount == 1, "an outcome of another epoch releases nothing")
        w.snapshot.learned(.wroteOpen, epoch: applied.epoch, holds: w.snapshot.holdCount)
        #expect(w.snapshot.heldCount == 0 && !w.snapshot.heldLimitRunning)
    }

    /// A capture of an earlier erase epoch is void at its end: it is not held, and no limit runs for it.
    @Test func aCaptureOfAnEarlierEpochIsNotHeldAtItsEnd() async {
        let w = World()
        let token = PushLearningToken(epoch: await w.keeper.beginLearning().epoch)
        w.keeper.closeOpenAndWait()
        w.snapshot.captureEnded(token, learnedWrite: true)
        #expect(w.snapshot.heldCount == 0 && !w.snapshot.heldLimitRunning)
    }

    /// The erase of a collected `vault.held` or `vault.locking` makes the holds void: they are dropped with it.
    @Test func theInvalidationHookDropsTheHoldsTheEraseMadeVoid() async {
        let w = World()
        await w.holdOne()
        #expect(w.snapshot.invalidationHook()())
        await poll(.seconds(3)) { w.snapshot.heldCount == 0 }
        #expect(w.snapshot.heldCount == 0 && !w.snapshot.heldLimitRunning)
    }

    /// When holds survive the drop of the void ones, the limit counts from the oldest of those left.
    @Test func theLimitRestartsFromTheOldestHoldLeftAfterVoidOnesAreDropped() async {
        let w = World(heldFor: .seconds(3))
        let start = ContinuousClock.now
        await w.holdOne()
        try? await Task.sleep(for: .seconds(1))
        w.keeper.closeOpenAndWait()
        await w.holdOne()
        w.snapshot.dropVoidHolds()
        #expect(w.snapshot.heldCount == 1 && w.snapshot.heldLimitRunning)
        // The first hold's limit would end this one at 3 s; counted from its own hold (1 s) it ends at about 4 s.
        await poll(.seconds(8)) { w.snapshot.heldCount == 0 }
        let took = ContinuousClock.now - start
        #expect(w.snapshot.heldCount == 0 && w.keeper.outstandingCaptures == 0)
        #expect(took >= .milliseconds(3900) && took < .milliseconds(4700))
    }

    /// The outcome of a write applied in an earlier erase epoch counts for nothing: the status is not learned from it.
    @Test func anOutcomeOfAnEarlierEpochChangesNothingOfWhatIsLearned() async {
        let w = World()
        w.snapshot.learn.needs = true
        w.snapshot.learned(.wroteOpen, epoch: w.keeper.eraseEpoch + 1, holds: 0)
        #expect(w.snapshot.learn.needs, "still to be learned")
        w.snapshot.learned(.dropped, epoch: w.keeper.eraseEpoch + 1, holds: 0)
        #expect(!w.snapshot.learn.tried, "no re-read counted")
        w.snapshot.learned(.wroteOpen, epoch: w.keeper.eraseEpoch, holds: 0)
        #expect(!w.snapshot.learn.needs, "its own epoch's write learns it")
    }
}
