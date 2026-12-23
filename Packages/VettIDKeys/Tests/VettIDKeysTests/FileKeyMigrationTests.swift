import CryptoKit
import Foundation
import Testing
@testable import VettIDKeys

/// A keychain item in memory, with the failures of a crash or a refusal at each step.
final class FakeSlot: KeychainSlot, @unchecked Sendable {
    enum Answer { case normal, unavailable }

    private let lock = NSLock()
    private var value: [UInt8]?
    var answer = Answer.normal
    var addFails = false
    var deleteFails = false
    /// What a read gives after the add (a keychain that does not hold what was written).
    var readBack: [UInt8]?
    private(set) var adds = 0
    private(set) var deletes = 0

    init(_ value: [UInt8]? = nil) { self.value = value }

    var current: [UInt8]? { lock.withLock { value } }

    func lookup(_ protectedData: any ProtectedData) -> ItemLookup<[UInt8]> {
        lock.withLock {
            if answer == .unavailable { return .unavailable }
            if let readBack, adds > 0 { return .found(readBack) }
            return value.map { .found($0) } ?? .missing
        }
    }

    func add(_ new: [UInt8]) throws -> Bool {
        try lock.withLock {
            if addFails { throw KeysError.unavailable("add") }
            guard value == nil else { return false }
            value = new
            adds += 1
            return true
        }
    }

    func delete() throws {
        try lock.withLock {
            if deleteFails { throw KeysError.unavailable("delete") }
            value = nil
            deletes += 1
        }
    }
}

/// The state files' key's move into the push-only access group (IOS-PLAN §6.9, 0.1.98).
@Suite struct FileKeyMigrationTests {
    let on = ProtectedDataFlag(available: true)
    let old = Array(repeating: UInt8(5), count: 32)

    func bytes(_ k: SymmetricKey) -> [UInt8] { k.withUnsafeBytes { Array($0) } }

    func holder(_ new: FakeSlot, _ legacy: FakeSlot) -> KeychainFileKeyHolder {
        KeychainFileKeyHolder(item: new, legacy: legacy, protectedData: on)
    }

    @Test func aFreshInstallMakesTheKeyInThePushGroupOnly() throws {
        let new = FakeSlot(), legacy = FakeSlot()
        let k = try holder(new, legacy).key()
        #expect(new.current == bytes(k) && new.current?.count == 32)
        #expect(legacy.current == nil && legacy.adds == 0)
        // Kept: the same key again.
        #expect(try bytes(holder(new, legacy).key()) == bytes(k))
    }

    @Test func anInstallWithTheKeyInTheOldGroupKeepsOpeningItsFiles() throws {
        let new = FakeSlot(), legacy = FakeSlot(old)
        let k = try holder(new, legacy).key()
        #expect(bytes(k) == old)
        #expect(new.current == old)
        #expect(legacy.current == nil)
        // Idempotent: a later call (and a new process) reads the new item and finds nothing to do.
        #expect(try bytes(holder(new, legacy).key()) == old)
        #expect(legacy.deletes == 1 && new.adds == 1)
    }

    @Test func anAlreadyMigratedInstallReadsTheNewGroup() throws {
        let new = FakeSlot(old), legacy = FakeSlot()
        #expect(try bytes(holder(new, legacy).key()) == old)
        #expect(new.adds == 0 && legacy.deletes == 0)
    }

    @Test func aCrashAfterTheWriteBeforeTheDeleteLeavesBothAndTheNextRunDeletesTheOld() throws {
        let new = FakeSlot(), legacy = FakeSlot(old)
        legacy.deleteFails = true
        // The first process: the key is written to the new group, the old one cannot be deleted (the process ends).
        #expect(try bytes(holder(new, legacy).key()) == old)
        #expect(new.current == old && legacy.current == old)
        // The next process: both present and equal; the old one goes, the key is the same.
        legacy.deleteFails = false
        #expect(try bytes(holder(new, legacy).key()) == old)
        #expect(legacy.current == nil && new.current == old)
    }

    @Test func aCrashBeforeTheWriteChangesNothing() throws {
        let new = FakeSlot(), legacy = FakeSlot(old)
        new.addFails = true
        // The add fails (not "already there"): the app keeps working on the old key, which stays where it is.
        #expect(try bytes(holder(new, legacy).key()) == old)
        #expect(legacy.current == old && legacy.deletes == 0 && new.current == nil)
        new.addFails = false
        #expect(try bytes(holder(new, legacy).key()) == old)
        #expect(new.current == old && legacy.current == nil)
    }

    /// A fresh key is never made while an old one exists anywhere the app can reach (a look with no access group named).
    @Test func noFreshKeyIsMadeWhileOneExistsAnywhere() throws {
        let new = FakeSlot(), legacy = FakeSlot(), anywhere = FakeSlot(old)
        let h = KeychainFileKeyHolder(item: new, legacy: legacy, anywhere: anywhere, protectedData: on)
        #expect(try bytes(h.key()) == old)
        #expect(new.current == old, "copied to the push group, the other left alone")
        #expect(anywhere.current == old && anywhere.deletes == 0)
        // Not readable: no key is made either.
        let new2 = FakeSlot(), blind = FakeSlot(old)
        blind.answer = .unavailable
        let h2 = KeychainFileKeyHolder(item: new2, legacy: FakeSlot(), anywhere: blind, protectedData: on)
        #expect(throws: KeysError.self) { try h2.key() }
        #expect(new2.current == nil)
        // Nowhere: a fresh key, in the push group.
        let new3 = FakeSlot()
        let h3 = KeychainFileKeyHolder(item: new3, legacy: FakeSlot(), anywhere: FakeSlot(), protectedData: on)
        #expect(try bytes(h3.key()).count == 32 && new3.current?.count == 32)
    }

    @Test func theOldItemIsNeverDeletedUnlessTheNewOneReadsBackEqual() throws {
        let new = FakeSlot(), legacy = FakeSlot(old)
        new.readBack = Array(repeating: 9, count: 32)
        #expect(throws: KeysError.self) { try holder(new, legacy).key() }
        #expect(legacy.current == old && legacy.deletes == 0)
    }

    @Test func bothPresentAndDifferentKeepsBothAndUsesThePushGroupsKey() throws {
        let other = Array(repeating: UInt8(6), count: 32)
        let new = FakeSlot(other), legacy = FakeSlot(old)
        #expect(try bytes(holder(new, legacy).key()) == other)
        #expect(legacy.current == old && legacy.deletes == 0)
    }

    @Test func anOldGroupThatCannotBeReadNowNeverMakesAFreshKey() throws {
        let new = FakeSlot(), legacy = FakeSlot(old)
        legacy.answer = .unavailable
        #expect(throws: KeysError.unavailable("file key")) { try holder(new, legacy).key() }
        #expect(new.current == nil && new.adds == 0)
        // Nor a new group that cannot be read.
        let locked = FakeSlot(old)
        locked.answer = .unavailable
        #expect(throws: KeysError.unavailable("file key")) { try holder(locked, FakeSlot(old)).key() }
    }

    @Test func aKeyOfTheWrongSizeIsDamagedNotReplaced() throws {
        let new = FakeSlot(), legacy = FakeSlot([1, 2, 3])
        #expect(throws: KeysError.corrupt("file key")) { try holder(new, legacy).key() }
        #expect(new.current == nil && legacy.current == [1, 2, 3])
    }

    @Test func theExistingKeyIsNeverMade() throws {
        let new = FakeSlot(), legacy = FakeSlot()
        #expect(try holder(new, legacy).existingKey() == nil)
        #expect(new.current == nil)
        legacy.answer = .normal
        let migrating = FakeSlot(), oldOnly = FakeSlot(old)
        let k = try #require(try holder(migrating, oldOnly).existingKey())
        #expect(bytes(k) == old && migrating.current == nil && oldOnly.current == old)
    }

    @Test func aWipeDeletesBothPlaces() throws {
        let new = FakeSlot(old), legacy = FakeSlot(old)
        try holder(new, legacy).deleteAll()
        #expect(new.current == nil && legacy.current == nil)
    }
}
