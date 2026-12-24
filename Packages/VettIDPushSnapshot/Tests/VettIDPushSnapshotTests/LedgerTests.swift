import Foundation
import Testing
@testable import VettIDPushSnapshot

/// The extension's file of HMACs and its coordinated section (PUSH-GATEWAY §11.2 step 5, IOS-PLAN §6.9, 0.1.98).
@Suite struct LedgerTests {
    private let key = Data(repeating: 5, count: 32).base64EncodedString()

    @Test func theHMACsAreKeyedAndSeparatedByKind() throws {
        let a = try #require(HandledLedger.mac(.notified, "item-1", key: key))
        #expect(a.count == 64)
        #expect(a == HandledLedger.mac(.notified, "item-1", key: key))
        #expect(a != HandledLedger.mac(.handled, "item-1", key: key))
        #expect(a != HandledLedger.mac(.notified, "item-2", key: key))
        #expect(a != HandledLedger.mac(.notified, "item-1", key: Data(repeating: 6, count: 32).base64EncodedString()))
        #expect(HandledLedger.mac(.notified, "item-1", key: "short") == nil)
        #expect(!a.contains("item-1"))
    }

    @Test func anEntryIsKeptSevenDaysAndTheOldestGoBeyondTheBound() {
        var l = HandledLedger(identity: "i")
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        l.record(.notified, "m1", now: t0)
        #expect(l.contains(.notified, "m1", now: t0.addingTimeInterval(6 * 86_400)))
        #expect(!l.contains(.notified, "m1", now: t0.addingTimeInterval(7 * 86_400 + 1)))
        #expect(!l.contains(.handled, "m1", now: t0))
        // A record prunes what is past its 7 days.
        l.record(.notified, "m2", now: t0.addingTimeInterval(8 * 86_400))
        #expect(l.counts.notified == 1)
        for i in 0 ..< HandledLedger.maxEntries + 10 { l.record(.handled, "h\(i)", now: t0.addingTimeInterval(9 * 86_400 + Double(i))) }
        #expect(l.counts.handled == HandledLedger.maxEntries)
        #expect(l.contains(.handled, "h\(HandledLedger.maxEntries + 9)", now: t0.addingTimeInterval(10 * 86_400)))
        #expect(!l.contains(.handled, "h0", now: t0.addingTimeInterval(10 * 86_400)))
    }

    @Test func theLedgerIsEncryptedBoundToItsIdentityAndRemovedWithTheKeysPart() throws {
        let f = try Fixture()
        let capture = try f.store.storeKeys(sampleKeys)
        let now = Date()
        try f.store.section { s in
            var l = try s.ledger(identity: capture.identity, now: now)
            l.record(.notified, "aa", now: now)
            try s.save(l)
        }
        let raw = try f.bytes(PushSnapshotStore.handledName)
        #expect(raw.first == 0x01 && raw.range(of: Data("aa".utf8)) == nil)
        let (mine, theirs) = try f.store.section { s in
            (try s.ledger(identity: capture.identity, now: now), try s.ledger(identity: "other", now: now))
        }
        #expect(mine.contains(.notified, "aa", now: now))
        // Another identity's ledger is not this snapshot's.
        #expect(!theirs.contains(.notified, "aa", now: now))
        // Another file's bytes under the ledger's name do not open (another purpose).
        #expect(try f.store.writeOpen(sampleOpen(), capture: capture, mode: .create) == .written)
        try f.bytes(PushSnapshotStore.openName).write(to: f.url(PushSnapshotStore.handledName))
        let wrongPurpose = try f.store.section { try $0.ledger(identity: capture.identity, now: now) }
        #expect(wrongPurpose.counts.notified == 0)
        // The keys part created anew removes it.
        try f.store.section { s in
            var l = try s.ledger(identity: capture.identity, now: now)
            l.record(.handled, "bb", now: now)
            try s.save(l)
        }
        try f.store.eraseAll()
        #expect(!f.exists(PushSnapshotStore.handledName))
    }

    @Test func invalidatingRaisesTheGenerationEvenWithNoOpenPart() throws {
        let f = try Fixture()
        let capture = try f.store.storeKeys(sampleKeys)
        let raised = try f.store.section { try $0.invalidate() }
        #expect(raised)
        #expect(try f.store.capture()?.generation == capture.generation + 1)
        // With an open part: raised first, then the part is gone, and the part of the old generation is never used.
        let now = try #require(try f.store.capture())
        #expect(try f.store.writeOpen(sampleOpen(), capture: now, mode: .create) == .written)
        let again = try f.store.section { try $0.invalidate() }
        #expect(again)
        #expect(!f.exists(PushSnapshotStore.openName))
        #expect(try f.store.capture()?.generation == capture.generation + 2)
    }

    @Test func invalidatingForAnotherIdentityRaisesAndErasesNothing() throws {
        let f = try Fixture()
        let capture = try f.store.storeKeys(sampleKeys)
        #expect(try f.store.writeOpen(sampleOpen(), capture: capture, mode: .create) == .written)
        // A wake that collected under an earlier identity: the keys part now is another account's.
        let other = try f.store.section { try $0.invalidate(identity: capture.identity + "-earlier") }
        #expect(!other)
        #expect(f.exists(PushSnapshotStore.openName), "the new account's part stays")
        #expect(try f.store.capture()?.generation == capture.generation)
        let same = try f.store.section { try $0.invalidate(identity: capture.identity) }
        #expect(same)
        #expect(!f.exists(PushSnapshotStore.openName))
        #expect(try f.store.capture()?.generation == capture.generation + 1)
    }

    @Test func invalidatingWithNoGenerationFileRecordsNothingButStillErasesThePart() throws {
        let f = try Fixture()
        let capture = try f.store.storeKeys(sampleKeys)
        #expect(try f.store.writeOpen(sampleOpen(), capture: capture, mode: .create) == .written)
        try FileManager.default.removeItem(at: f.url(PushSnapshotStore.generationName))
        let raised = try f.store.section { try $0.invalidate() }
        #expect(!raised)
        #expect(!f.exists(PushSnapshotStore.openName))
        // No generation file: the extension uses no open part, and the app has to create the keys part anew.
        let read = try f.store.section { try $0.open(now: Date(), erasing: false) }
        #expect(read == .none)
    }

    @Test func theSectionReadsAnOpenPartAndErasesAnExpiredOne() throws {
        let f = try Fixture()
        let capture = try f.store.storeKeys(sampleKeys)
        #expect(try f.store.writeOpen(sampleOpen(), capture: capture, mode: .create) == .written)
        let ok = try f.store.section { try $0.open(now: Date(), erasing: true) }
        guard case .part = ok else { Issue.record("no part"); return }
        let later = Date().addingTimeInterval(7200)
        let expired = try f.store.section { try $0.open(now: later, erasing: true) }
        #expect(expired == .none)
        #expect(!f.exists(PushSnapshotStore.openName))
        #expect(try f.store.capture()?.generation == capture.generation + 1)
    }

    @Test func theAppFindsWhatTheExtensionNotifiedAndNothingWhereThereIsNoLedger() throws {
        let f = try Fixture()
        // No keys part yet: nothing notified.
        #expect(!f.store.wasNotified("m1"))
        let capture = try f.store.storeKeys(sampleKeys)
        #expect(!f.store.wasNotified("m1"))
        let now = Date()
        let key = try #require(try f.store.section { s -> String? in
            guard case .part(let k) = try s.keys() else { return nil }
            return k.hmacKey
        })
        try f.store.section { s in
            var l = try s.ledger(identity: capture.identity, now: now)
            l.record(.notified, try #require(HandledLedger.mac(.notified, "m1", key: key)), now: now)
            try s.save(l)
        }
        #expect(f.store.wasNotified("m1", now: now) && !f.store.wasNotified("m2", now: now))
        // Past its 7 days, or with a ledger that does not open, it is not found.
        #expect(!f.store.wasNotified("m1", now: now.addingTimeInterval(8 * 86_400)))
        try Data("garbage".utf8).write(to: f.url(PushSnapshotStore.handledName))
        #expect(!f.store.wasNotified("m1", now: now))
        // Where the directory is not there, nothing is made.
        try FileManager.default.removeItem(at: f.directory)
        #expect(!f.store.wasNotified("m1") && !f.exists(PushSnapshotStore.keysName))
    }
}

@Suite struct NotifiedLookupTests {
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var reads = 0
        func hit() { lock.withLock { reads += 1 } }
    }

    private func set(with id: String) -> NotifiedSet {
        let key = Data(repeating: 5, count: 32).base64EncodedString()
        return NotifiedSet(key: key, macs: Set([HandledLedger.mac(.notified, id, key: key)].compactMap { $0 }))
    }

    @Test func oneReadServesABatchAndWhatItHoldsIsFound() async {
        let counter = Counter()
        let held = set(with: "a1")
        let lookup = NotifiedLookup(freshFor: .seconds(5)) {
            counter.hit()
            return held
        }
        async let a = lookup.contains("a1")
        async let b = lookup.contains("b2")
        async let c = lookup.contains("a1")
        let (x, y, z) = await (a, b, c)
        #expect(x && !y && z && counter.reads == 1)
        #expect(await lookup.contains("a1") && counter.reads == 1, "still fresh")
    }

    @Test func aReadThatNeverEndsAnswersNotNotifiedWithinTheTimeoutAndIsNotStartedAgainWhileItRuns() async {
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let counter = Counter()
        let lookup = NotifiedLookup(timeout: .milliseconds(300)) {
            counter.hit()
            gate.wait()
            return nil
        }
        let start = Date()
        #expect(await lookup.contains("a1") == false)
        #expect(Date().timeIntervalSince(start) < 2)
        #expect(await lookup.contains("a1") == false && counter.reads == 1)
    }

    @Test func aReadThatFindsNothingMeansNotNotified() async {
        let lookup = NotifiedLookup { nil }
        #expect(await lookup.contains("a1") == false)
    }
}
