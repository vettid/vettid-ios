import CryptoKit
import Foundation
import Security

/// Wraps the copy of the mailbox relay key's seed that the keys part holds (IOS-PLAN §6.9, 0.1.98): AES-GCM under a key
/// derived from a Secure Enclave key agreement of its own, in the push-only keychain access group (not the seed-wrap key of
/// §6.1).
public protocol SeedCopyWrapper: Sendable {
    func wrap(_ seed: [UInt8]) throws -> [UInt8]
    func unwrap(_ blob: [UInt8]) throws -> [UInt8]
    /// Removes the key (every erase of the keys part). A key already gone is not an error.
    func deleteKey() throws
}

enum SeedCopyBlob {
    static let purpose = "push-snapshot.relay-seed"
    static let keyInfo = "vettid/ios/push-seed-wrap/1"

    /// The AES key derived from the key agreement's shared secret.
    static func wrapKey(shared: [UInt8]) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: shared), salt: Data(), info: Data(keyInfo.utf8), outputByteCount: 32
        )
    }

    static func seal(_ key: SymmetricKey, _ seed: [UInt8]) throws -> [UInt8] {
        try SnapshotBlob.seal(key, purpose: purpose, seed)
    }

    static func open(_ key: SymmetricKey, _ blob: [UInt8]) throws -> [UInt8] {
        try SnapshotBlob.open(key, purpose: purpose, blob)
    }
}

/// The copy's wrapping key in the Secure Enclave: a P-256 key-agreement key, `.privateKeyUsage` only (never bound to
/// biometry or the passcode), `AfterFirstUnlockThisDeviceOnly` (the extension signs while the phone is locked), in the
/// push-only access group [group]. Where there is no Secure Enclave (the simulator) it refuses with
/// ``PushSnapshotError/noSecureHardware``.
public final class SecureEnclaveSeedCopyWrapper: SeedCopyWrapper, @unchecked Sendable {
    public static let tag = "com.vettid.pushwrap.v1"

    private let tag: String
    private let group: String?
    private let lock = NSLock()

    public init(tag: String = SecureEnclaveSeedCopyWrapper.tag, group: String?) {
        self.tag = tag
        self.group = group
    }

    private var query: [CFString: Any] {
        var q: [CFString: Any] = [
            kSecClass: kSecClassKey,
            kSecAttrKeyClass: kSecAttrKeyClassPrivate,
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrApplicationTag: Data(tag.utf8),
            kSecUseDataProtectionKeychain: true,
        ]
        if let group { q[kSecAttrAccessGroup] = group }
        return q
    }

    public func wrap(_ seed: [UInt8]) throws -> [UInt8] {
        try lock.withLock {
            let key = try keyForWrapping()
            return try SeedCopyBlob.seal(try derive(key), seed)
        }
    }

    public func unwrap(_ blob: [UInt8]) throws -> [UInt8] {
        try lock.withLock {
            guard let key = try existingKey() else { throw PushSnapshotError.unreadable }
            return try SeedCopyBlob.open(try derive(key), blob)
        }
    }

    public func deleteKey() throws {
        try lock.withLock {
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw PushSnapshotError.unavailable }
        }
    }

    private func existingKey() throws -> SecKey? {
        var q = query
        q[kSecReturnRef] = true
        q[kSecMatchLimit] = kSecMatchLimitOne
        var out: CFTypeRef?
        switch SecItemCopyMatching(q as CFDictionary, &out) {
        case errSecSuccess:
            guard let ref = out, CFGetTypeID(ref) == SecKeyGetTypeID() else { throw PushSnapshotError.unavailable }
            // The type was checked just above.
            return (ref as! SecKey) // swiftlint:disable:this force_cast
        case errSecItemNotFound:
            return nil
        default:
            throw PushSnapshotError.unavailable
        }
    }

    private func keyForWrapping() throws -> SecKey {
        if let key = try existingKey() { return key }
        guard SecureEnclave.isAvailable else { throw PushSnapshotError.noSecureHardware }
        guard let access = SecAccessControlCreateWithFlags(
            nil, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly, .privateKeyUsage, nil
        ) else { throw PushSnapshotError.unavailable }
        var privateAttributes: [CFString: Any] = [
            kSecAttrIsPermanent: true,
            kSecAttrApplicationTag: Data(tag.utf8),
            kSecAttrAccessControl: access,
        ]
        if let group { privateAttributes[kSecAttrAccessGroup] = group }
        let attributes: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits: 256,
            kSecAttrTokenID: kSecAttrTokenIDSecureEnclave,
            kSecUseDataProtectionKeychain: true,
            kSecPrivateKeyAttrs: privateAttributes,
        ]
        var error: Unmanaged<CFError>?
        guard let made = SecKeyCreateRandomKey(attributes as CFDictionary, &error) else {
            error?.release()
            throw PushSnapshotError.unavailable
        }
        return made
    }

    /// `ECDH(priv, pub)` of the key with itself, through the hardware, then HKDF.
    private func derive(_ key: SecKey) throws -> SymmetricKey {
        guard let pub = SecKeyCopyPublicKey(key) else { throw PushSnapshotError.unavailable }
        var error: Unmanaged<CFError>?
        guard let shared = SecKeyCopyKeyExchangeResult(key, .ecdhKeyExchangeStandard, pub, [:] as CFDictionary, &error) as Data? else {
            error?.release()
            throw PushSnapshotError.unavailable
        }
        var bytes = Array(shared)
        defer { for i in bytes.indices { bytes[i] = 0 } }
        guard bytes.count == 32 else { throw PushSnapshotError.unavailable }
        return SeedCopyBlob.wrapKey(shared: bytes)
    }
}
