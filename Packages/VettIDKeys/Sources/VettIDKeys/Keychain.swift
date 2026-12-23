import CryptoKit
import Foundation
import Security
import VettIDCrypto

/// One generic-password item of the data-protection keychain (IOS-PLAN §6.1): `ThisDeviceOnly`, never synchronizable,
/// so never in iCloud Keychain or a backup. Nothing read or written here is logged.
public struct KeychainItem: Sendable {
    /// Every VettID item's service: the first-run cleanup and a wipe find them by it, and by everything else.
    public static let service = "com.vettid.keys"

    public let account: String
    /// `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` or `kSecAttrAccessibleWhenUnlockedThisDeviceOnly`.
    public let accessible: Accessible
    /// The keychain access group the item names (`kSecAttrAccessGroup`); nil: the app's default group, its own (the first of its
    /// entitlements). The push-only group (PUSH-GATEWAY §10.4) is named on every item in it, and the app's own group on the
    /// item the migration reads from it, so that neither lookup finds the other's.
    public let accessGroup: String?

    public enum Accessible: Sendable {
        case afterFirstUnlockThisDeviceOnly
        case whenUnlockedThisDeviceOnly

        var value: CFString {
            switch self {
            case .afterFirstUnlockThisDeviceOnly: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            case .whenUnlockedThisDeviceOnly: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            }
        }
    }

    public init(account: String, accessible: Accessible, accessGroup: String? = nil) {
        self.account = account
        self.accessible = accessible
        self.accessGroup = accessGroup
    }

    private var base: [CFString: Any] {
        var q: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: Self.service,
            kSecAttrAccount: account,
            kSecUseDataProtectionKeychain: true,
            kSecAttrSynchronizable: false,
        ]
        if let accessGroup { q[kSecAttrAccessGroup] = accessGroup }
        return q
    }

    /// What the lookup itself answered (`errSecItemNotFound` is "no such item"; every other error is "failed").
    public func read() -> RawLookup<[UInt8]> {
        var query = base
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var out: CFTypeRef?
        switch SecItemCopyMatching(query as CFDictionary, &out) {
        case errSecSuccess:
            guard let data = out as? Data else { return .failed }
            return .found(Array(data))
        case errSecItemNotFound:
            return .noSuchItem
        default:
            return .failed
        }
    }

    /// The item, classified by IOS-PLAN §6.3.
    public func lookup(_ protectedData: any ProtectedData) -> ItemLookup<[UInt8]> {
        ProtectedLookup.run(protectedData) { read() }
    }

    /// Adds the item, or replaces its value.
    public func write(_ value: [UInt8]) throws {
        if try add(value) { return }
        let update: [CFString: Any] = [kSecValueData: Data(value), kSecAttrAccessible: accessible.value]
        guard SecItemUpdate(base as CFDictionary, update as CFDictionary) == errSecSuccess else {
            throw KeysError.unavailable("keychain item \(account)")
        }
    }

    /// Adds the item only if there is none: false when one already exists (its value is left alone).
    public func add(_ value: [UInt8]) throws -> Bool {
        var add = base
        add[kSecValueData] = Data(value)
        add[kSecAttrAccessible] = accessible.value
        switch SecItemAdd(add as CFDictionary, nil) {
        case errSecSuccess: return true
        case errSecDuplicateItem: return false
        default: throw KeysError.unavailable("keychain item \(account)")
        }
    }

    public func delete() throws {
        let status = SecItemDelete(base as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeysError.unavailable("keychain item \(account)")
        }
    }
}

/// One keychain item as the file key's migration uses it (a fake in the tests).
public protocol KeychainSlot: Sendable {
    func lookup(_ protectedData: any ProtectedData) -> ItemLookup<[UInt8]>
    /// Adds the item only if there is none: false when one already exists.
    func add(_ value: [UInt8]) throws -> Bool
    func delete() throws
}

extension KeychainItem: KeychainSlot {}

/// The two keychain access groups the app lists (PUSH-GATEWAY §10.4, IOS-PLAN §6.9, 0.1.98): its own, the default and first in
/// its entitlements, and the push-only group it shares with the notification service extension.
public struct KeychainGroups: Sendable, Equatable {
    public let app: String
    public let push: String

    public init(app: String, push: String) {
        self.app = app
        self.push = push
    }
}

/// Removes every keychain item and key the app can reach, of every class, synchronizable or not (IOS-PLAN §6.1: the
/// first-run cleanup "deletes every VettID keychain item and Secure Enclave key it finds"; a wipe). Keychain items
/// survive removing the app, so this also removes what an earlier installation left.
public struct KeychainEraser: KeyEraser {
    public init() {}

    static var classes: [CFString] {
        [kSecClassGenericPassword, kSecClassInternetPassword, kSecClassKey, kSecClassCertificate, kSecClassIdentity]
    }

    /// Every class is tried, whatever an earlier one answered; the first failure is thrown at the end.
    public func deleteAll() throws {
        var failure: KeysError?
        for itemClass in Self.classes {
            let query: [CFString: Any] = [
                kSecClass: itemClass,
                kSecUseDataProtectionKeychain: true,
                kSecAttrSynchronizable: kSecAttrSynchronizableAny,
            ]
            let status = SecItemDelete(query as CFDictionary)
            if status != errSecSuccess && status != errSecItemNotFound && failure == nil {
                failure = KeysError.unavailable("keychain (\(status))")
            }
        }
        if let failure { throw failure }
    }

    /// Whether any item or key the app can reach is left (a wipe's check that nothing is). Throws when a lookup fails
    /// for another reason than "no such item".
    public func itemsLeft() throws -> Bool {
        for itemClass in Self.classes {
            let query: [CFString: Any] = [
                kSecClass: itemClass,
                kSecUseDataProtectionKeychain: true,
                kSecAttrSynchronizable: kSecAttrSynchronizableAny,
                kSecMatchLimit: kSecMatchLimitOne,
                kSecReturnAttributes: true,
            ]
            var out: CFTypeRef?
            switch SecItemCopyMatching(query as CFDictionary, &out) {
            case errSecSuccess: return true
            case errSecItemNotFound: continue
            case let status: throw KeysError.unavailable("keychain (\(status))")
            }
        }
        return false
    }
}

/// The key of the encrypted files (``EncryptedFileStore``): 32 random bytes in the keychain,
/// `AfterFirstUnlockThisDeviceOnly` (the collector reads files while the phone is locked), made only when the lookup
/// genuinely found none. Mirrors vettid-android `KeystoreFileStore.ALIAS`.
///
/// With [groups] (IOS-PLAN §6.9, 0.1.98) the key lives in the **push-only access group**, shared with the notification service
/// extension, and an install that still has it in the app's own group is migrated, crash-safe at every step: the key is read
/// from the old place, added to the new group, read back from it and compared, and only then is the old item deleted. A crash
/// leaves the old item alone, or both items equal (the next call deletes the old one); the key is never in neither. Idempotent.
/// (chosen; not in the spec) Two items that differ are never both kept in use: the push-only group's wins and the old item is
/// left where it is, so nothing is deleted that was not proven copied.
public final class KeychainFileKeyHolder: FileKeyHolder, @unchecked Sendable {
    public static let account = "vettid.local_files.v1"

    private let item: any KeychainSlot
    /// The item in the app's own group, read to migrate; nil without groups.
    private let legacy: (any KeychainSlot)?
    /// The same account with no access group named: it reaches every group the app lists. Looked at before a fresh key is made, so
    /// that none is made while an old one exists anywhere; nil without groups.
    private let anywhere: (any KeychainSlot)?
    private let protectedData: any ProtectedData
    private let lock = NSLock()
    /// The old item is known to be gone (this process): no more lookups of it.
    private var legacyGone = false

    public init(
        account: String = KeychainFileKeyHolder.account, protectedData: any ProtectedData, groups: KeychainGroups? = nil
    ) {
        item = KeychainItem(account: account, accessible: .afterFirstUnlockThisDeviceOnly, accessGroup: groups?.push)
        legacy = groups.map { KeychainItem(account: account, accessible: .afterFirstUnlockThisDeviceOnly, accessGroup: $0.app) }
        anywhere = groups.map { _ in KeychainItem(account: account, accessible: .afterFirstUnlockThisDeviceOnly) }
        self.protectedData = protectedData
        legacyGone = groups == nil
    }

    /// The two slots, for the tests.
    init(item: any KeychainSlot, legacy: (any KeychainSlot)?, anywhere: (any KeychainSlot)? = nil, protectedData: any ProtectedData) {
        self.item = item
        self.legacy = legacy
        self.anywhere = anywhere
        self.protectedData = protectedData
        legacyGone = legacy == nil
    }

    public func key() throws -> SymmetricKey {
        try lock.withLock {
            switch item.lookup(protectedData) {
            case .found(var bytes):
                defer { Bytes.wipe(&bytes) }
                guard bytes.count == 32 else { throw KeysError.corrupt("file key") }
                finishMigration(proven: bytes)
                return SymmetricKey(data: bytes)
            case .missing:
                return try missing()
            case .unavailable:
                throw KeysError.unavailable("file key")
            }
        }
    }

    /// The key as it stands, never made: nil when it is genuinely missing in both places. For code that must not create one
    /// (an erase).
    public func existingKey() throws -> SymmetricKey? {
        try lock.withLock {
            switch item.lookup(protectedData) {
            case .found(var bytes):
                defer { Bytes.wipe(&bytes) }
                guard bytes.count == 32 else { throw KeysError.corrupt("file key") }
                return SymmetricKey(data: bytes)
            case .unavailable:
                throw KeysError.unavailable("file key")
            case .missing:
                guard let legacy, !legacyGone else { return nil }
                switch legacy.lookup(protectedData) {
                case .found(var bytes):
                    defer { Bytes.wipe(&bytes) }
                    guard bytes.count == 32 else { throw KeysError.corrupt("file key") }
                    return SymmetricKey(data: bytes)
                case .missing: return nil
                case .unavailable: throw KeysError.unavailable("file key")
                }
            }
        }
    }

    /// The new group has no key: migrate the old one, or make a fresh one when neither exists.
    private func missing() throws -> SymmetricKey {
        if let legacy, !legacyGone {
            switch legacy.lookup(protectedData) {
            case .found(var old):
                defer { Bytes.wipe(&old) }
                guard old.count == 32 else { throw KeysError.corrupt("file key") }
                // Add-only, then read back: the old item is deleted only once the new one is read and equal. An add that fails for
                // any reason but "already there" leaves the old item alone and the app on it: it tries again at the next call.
                do { _ = try item.add(old) } catch { return SymmetricKey(data: old) }
                guard case .found(var copied) = item.lookup(protectedData), copied == old else {
                    throw KeysError.unavailable("file key")
                }
                defer { Bytes.wipe(&copied) }
                finishMigration(proven: copied)
                return SymmetricKey(data: copied)
            case .unavailable:
                throw KeysError.unavailable("file key")
            case .missing:
                break
            }
        }
        if let old = try existingElsewhere() { return old }
        // Add-only: a key another caller added meanwhile is read back and used, never overwritten.
        var fresh = Randomness.bytes(32)
        defer { Bytes.wipe(&fresh) }
        if try item.add(fresh) { return SymmetricKey(data: fresh) }
        guard case .found(var bytes) = item.lookup(protectedData), bytes.count == 32 else {
            throw KeysError.unavailable("file key")
        }
        defer { Bytes.wipe(&bytes) }
        return SymmetricKey(data: bytes)
    }

    /// Never a fresh key while an old one exists anywhere the app can reach: that one is used (and copied to the new group); where it
    /// cannot be looked at, no key is made. Nil when there is none.
    private func existingElsewhere() throws -> SymmetricKey? {
        guard let anywhere else { return nil }
        switch anywhere.lookup(protectedData) {
        case .found(var old):
            defer { Bytes.wipe(&old) }
            guard old.count == 32 else { throw KeysError.corrupt("file key") }
            _ = try? item.add(old)
            return SymmetricKey(data: old)
        case .unavailable:
            throw KeysError.unavailable("file key")
        case .missing:
            return nil
        }
    }

    /// The new item holds [proven] (just read): the old item goes if it holds the same bytes. A different old item stays
    /// (see the type's note); one that cannot be deleted now is tried again by the next call.
    private func finishMigration(proven: [UInt8]) {
        guard let legacy, !legacyGone else { return }
        switch legacy.lookup(protectedData) {
        case .found(let old):
            guard old == proven else { return }
            if (try? legacy.delete()) != nil { legacyGone = true }
        case .missing:
            legacyGone = true
        case .unavailable:
            return
        }
    }

    /// Deletes the key in both places (a wipe).
    public func deleteAll() throws {
        try lock.withLock {
            try item.delete()
            try legacy?.delete()
        }
    }
}

/// Wrapped seeds in the keychain (ciphertext only; the wrapping key comes from a hardware key agreement),
/// `AfterFirstUnlockThisDeviceOnly` so that the relay key works in the background. Mirrors vettid-android
/// `SharedPreferencesWrappedKeyStore`.
public final class KeychainWrappedKeyStore: WrappedKeyStore, @unchecked Sendable {
    public static let accountPrefix = "vettid.seed"

    private let protectedData: any ProtectedData
    private let prefix: String

    /// [prefix] names the items (`<prefix>.<slot>.v1`); tests pass their own so they never touch the app's.
    public init(protectedData: any ProtectedData, accountPrefix prefix: String = KeychainWrappedKeyStore.accountPrefix) {
        self.protectedData = protectedData
        self.prefix = prefix
    }

    private func item(_ slot: KeySlot) -> KeychainItem {
        KeychainItem(account: "\(prefix).\(slot.rawValue).v1", accessible: .afterFirstUnlockThisDeviceOnly)
    }

    /// The blob; nil only when it is genuinely missing (IOS-PLAN §6.3).
    public func get(_ slot: KeySlot) throws -> [UInt8]? {
        switch item(slot).lookup(protectedData) {
        case .found(let b): b
        case .missing: nil
        case .unavailable: throw KeysError.unavailable("\(slot.rawValue) key")
        }
    }

    public func put(_ slot: KeySlot, _ blob: [UInt8]) throws { try item(slot).write(blob) }

    public func remove(_ slot: KeySlot) throws { try item(slot).delete() }
}
