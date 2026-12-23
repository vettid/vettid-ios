import CryptoKit
import Foundation

/// `0x01 || iv (12) || AES-256-GCM(key, iv, aad, plaintext) || tag (16)`: the state files' format (IOS-PLAN §6.1), with
/// `aad = "vettid/file/1" || 0x00 || purpose`, so that one of the snapshot's files cannot be swapped for another.
enum SnapshotBlob {
    static let format: UInt8 = 0x01
    static let ivSize = 12
    static let tagSize = 16
    static let label = "vettid/file/1"

    static func aad(_ purpose: String) -> [UInt8] { Array(label.utf8) + [0] + Array(purpose.utf8) }

    static func seal(_ key: SymmetricKey, purpose: String, _ plaintext: [UInt8]) throws -> [UInt8] {
        let box = try AES.GCM.seal(plaintext, using: key, nonce: AES.GCM.Nonce(), authenticating: aad(purpose))
        return [format] + Array(box.nonce) + Array(box.ciphertext) + Array(box.tag)
    }

    /// The plaintext; a short blob, a failed tag or another format is ``PushSnapshotError/unreadable``.
    static func open(_ key: SymmetricKey, purpose: String, _ blob: [UInt8]) throws -> [UInt8] {
        guard blob.first == format, blob.count >= 1 + ivSize + tagSize else { throw PushSnapshotError.unreadable }
        do {
            let box = try AES.GCM.SealedBox(
                nonce: AES.GCM.Nonce(data: blob[1 ..< 1 + ivSize]),
                ciphertext: blob[(1 + ivSize) ..< (blob.count - tagSize)],
                tag: blob[(blob.count - tagSize)...]
            )
            return Array(try AES.GCM.open(box, using: key, authenticating: aad(purpose)))
        } catch {
            throw PushSnapshotError.unreadable
        }
    }
}

/// Why a snapshot operation did not finish. Never carries key material.
public enum PushSnapshotError: Error, Equatable, Sendable {
    /// A file that exists but does not open (wrong key, damaged, another format, or not in the form).
    case unreadable
    /// The key, the keychain, the Secure Enclave or the file system refused for now.
    case unavailable
    /// The key does not exist (an erase that never makes one found none): nothing can read what it sealed.
    case keyMissing
    /// The coordination was not granted in time.
    case coordinationTimeout
    /// This phone has no Secure Enclave to wrap the mailbox key's copy.
    case noSecureHardware
}
