#if canImport(UserNotifications)
import CryptoKit
import Foundation
import UserNotifications
import VettIDKeys
import VettIDNotify
import VettIDPushSnapshot

/// The access groups the extension names, from its own bundle: the App Group `group.<app bundle id>` and the push-only keychain
/// access group `<team prefix><app bundle id>.push` (PUSH-GATEWAY §10.4, IOS-PLAN §6.9). The extension's bundle id is the app's
/// plus `.NotificationService`; the team prefix comes from the Info.plist's `VettIDKeychainPrefix`, which the build fills in, so
/// that the team ID is in no source file.
public struct WakeGroups: Equatable, Sendable {
    public let appGroup: String
    public let pushKeychain: String

    static let extensionSuffix = ".NotificationService"

    public static func current(bundle: Bundle = .main) -> WakeGroups? {
        from(prefix: bundle.object(forInfoDictionaryKey: "VettIDKeychainPrefix") as? String, extensionBundleID: bundle.bundleIdentifier)
    }

    /// nil for a prefix that is empty or was not expanded by the build, or a bundle id that is not an extension's.
    public static func from(prefix: String?, extensionBundleID: String?) -> WakeGroups? {
        guard let prefix, !prefix.isEmpty, !prefix.contains("$"), let id = extensionBundleID, id.hasSuffix(extensionSuffix) else {
            return nil
        }
        let app = String(id.dropLast(extensionSuffix.count))
        guard !app.isEmpty else { return nil }
        return WakeGroups(appGroup: "group." + app, pushKeychain: prefix + app + ".push")
    }
}

/// The state files' key, read from the push-only keychain access group; never made, never migrated (the app owns it). A key that is
/// not there or cannot be read is "unavailable": the extension then shows the wake's own fallback.
public struct KeychainSnapshotKey: SnapshotKeyProvider {
    private let item: KeychainItem

    public init(group: String) {
        item = KeychainItem(account: KeychainFileKeyHolder.account, accessible: .afterFirstUnlockThisDeviceOnly, accessGroup: group)
    }

    public func key() throws -> SymmetricKey {
        guard case .found(var bytes) = item.read(), bytes.count == 32 else { throw PushSnapshotError.unavailable }
        defer { for i in bytes.indices { bytes[i] = 0 } }
        return SymmetricKey(data: bytes)
    }
}

/// The notification center of the extension.
struct SystemWakeCenter: WakeNotificationCenter {
    func deliveredWithNames() async -> [String] {
        await withCheckedContinuation { c in
            UNUserNotificationCenter.current().getDeliveredNotifications { delivered in
                c.resume(returning: delivered.filter { PushPayload.carriesNames($0.request.content.userInfo) }.map(\.request.identifier))
            }
        }
    }

    func removeDelivered(_ identifiers: [String]) {
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: identifiers)
    }

    func submit(_ notification: WakeNotification, completion: @escaping @Sendable (Bool) -> Void) {
        let request = UNNotificationRequest(identifier: notification.identifier, content: notification.content(), trigger: nil)
        // The completion-handler form returns at once: the add is submitted to the system inside the caller's section.
        UNUserNotificationCenter.current().add(request, withCompletionHandler: { @Sendable error in completion(error == nil) })
    }
}

/// Hands the content to the system once: the first caller wins.
final class SystemHandOver: WakeHandOver, @unchecked Sendable {
    private let original: UNNotificationContent
    private let handler: (UNNotificationContent) -> Void
    private let lock = NSLock()
    private var done = false

    init(original: UNNotificationContent, handler: @escaping (UNNotificationContent) -> Void) {
        self.original = original
        self.handler = handler
    }

    var isDone: Bool { lock.withLock { done } }

    func handOver(_ notification: WakeNotification?) -> Bool {
        let first: Bool = lock.withLock {
            defer { done = true }
            return !done
        }
        guard first else { return false }
        handler(notification?.content() ?? original)
        return true
    }
}

/// What a `UNNotificationServiceExtension` does with a wake (PUSH-GATEWAY §11.2): hands the notification over when the work is
/// done, and the wake's own content when it is not done in time, cannot be done, or fails. The extension class only forwards.
public final class WakeExtensionHost: @unchecked Sendable {
    /// Of the extension's about 30 seconds, how long the work gets before the wake's own content is handed over.
    public static let budget: TimeInterval = 24
    /// A coordinated section that is not entered in this time is given up (the wake's own content shows).
    static let coordinationTimeout: TimeInterval = 5

    private let lock = NSLock()
    private var out: SystemHandOver?
    private var run: WakeRun?

    public init() {}

    public func didReceive(_ request: UNNotificationRequest, handler: @escaping (UNNotificationContent) -> Void) {
        let out = SystemHandOver(original: request.content, handler: handler)
        lock.withLock { self.out = out }
        // Only the gateway's wake is worked on; anything else is shown as it came.
        guard PushPayload.classify(request.content.userInfo) == .wake else {
            _ = out.handOver(nil)
            return
        }
        guard let groups = WakeGroups.current(),
              let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groups.appGroup) else {
            _ = out.handOver(nil)
            return
        }
        let directory = PushSnapshotStore.directory(in: container)
        let wrapper = SecureEnclaveSeedCopyWrapper(group: groups.pushKeychain)
        let store = PushSnapshotStore(
            directory: directory, keys: KeychainSnapshotKey(group: groups.pushKeychain), wrapper: wrapper,
            coordination: FileCoordination(directory: directory, timeout: Self.coordinationTimeout)
        )
        let processor = WakeProcessor(store: store, wrapper: wrapper, relay: RelayWakeSource(), center: SystemWakeCenter())
        let run = WakeRun(out: out, budget: Self.budget)
        lock.withLock { self.run = run }
        run.start { await processor.run(out) }
    }

    /// The system is about to end the extension: the wake's own content is handed over now.
    public func timeWillExpire() {
        let (out, run) = lock.withLock { (self.out, self.run) }
        // At once, without a lock of the snapshot, the keychain or the network.
        if let run { run.expire() } else { _ = out?.handOver(nil) }
    }
}
#endif
