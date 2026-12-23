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
        let w = World(heldFor: .milliseconds(300))
        let start = ContinuousClock.now
        await w.holdOne()
        try? await Task.sleep(for: .milliseconds(200))
        await w.holdOne()
        #expect(w.snapshot.heldCount == 2)
        // The limit counts from the first: it has passed by 420 ms, though the second was held only 220 ms before.
        await poll(.milliseconds(420) - (ContinuousClock.now - start)) { w.snapshot.heldCount == 0 }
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
    }
}
