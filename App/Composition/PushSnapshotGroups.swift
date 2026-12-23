import CryptoKit
import Foundation
import VettIDKeys
import VettIDPushSnapshot

/// The access groups of the push snapshot (PUSH-GATEWAY §10.4, IOS-PLAN §6.9, 0.1.98), named from the build: the App Group
/// `group.<bundle id>` and the keychain groups `<team prefix><bundle id>` (the app's own) and `….push` (shared with the
/// notification service extension). The team prefix comes from the Info.plist's `VettIDKeychainPrefix`, which the build fills
/// with `$(AppIdentifierPrefix)`, so that the team ID is in no source file. A build without the key (the dev stack app, which has
/// no such entitlements) has no groups, and so no snapshot.
struct PushSnapshotGroups: Equatable {
    let keychain: KeychainGroups
    let appGroup: String

    static func current(bundle: Bundle = .main) -> PushSnapshotGroups? {
        from(prefix: bundle.object(forInfoDictionaryKey: "VettIDKeychainPrefix") as? String, bundleID: bundle.bundleIdentifier)
    }

    /// nil for a prefix that is empty or was not expanded by the build.
    static func from(prefix: String?, bundleID: String?) -> PushSnapshotGroups? {
        guard let prefix, !prefix.isEmpty, !prefix.contains("$"), let bundleID, !bundleID.isEmpty else { return nil }
        return PushSnapshotGroups(
            keychain: KeychainGroups(app: prefix + bundleID, push: prefix + bundleID + ".push"), appGroup: "group." + bundleID
        )
    }
}

/// The state files' key as the snapshot's files use it. [creating] false never makes one (an erase): a key that is not there
/// counts as erased (``PushSnapshotError/keyMissing``) and the files are removed all the same; "unavailable" means the keychain is
/// locked or busy.
struct SnapshotFileKey: SnapshotKeyProvider {
    let holder: KeychainFileKeyHolder
    let creating: Bool

    func key() throws -> SymmetricKey {
        do {
            if creating { return try holder.key() }
            guard let key = try holder.existingKey() else { throw PushSnapshotError.keyMissing }
            return key
        } catch is KeysError {
            throw PushSnapshotError.unavailable
        }
    }
}

/// The snapshot's files and its Secure Enclave key, for the first-run cleanup and a wipe (``KeyEraser``): first, while the state
/// files' key still exists, so that the generation is raised; the keychain is erased after it.
struct PushSnapshotEraser: KeyEraser {
    let store: PushSnapshotStore?

    func deleteAll() throws { try store?.eraseDirectory() }
}
