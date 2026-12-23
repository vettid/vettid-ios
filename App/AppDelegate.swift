import UIKit
import VettIDHistory
import VettIDNotify
import VettIDVotes

/// The app delegate's jobs (IOS-PLAN §6.1, §6.5): refusing third-party keyboards app-wide, keeping the app's data out
/// of backups, the first-run cleanup before anything else touches a key, a vote proof and a History export left by a killed app (§4.16, §4).
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        Self.excludeFromBackup()
        ProofLeftovers.remove()
        HistoryExportLeftovers.remove()
        AppComposition.shared.launch()
        return true
    }

    /// ID11: a keyboard extension with full access could read every field, including visible codes; only Apple's
    /// keyboard is offered.
    func application(_ application: UIApplication, shouldAllowExtensionPointIdentifier id: UIApplication.ExtensionPointIdentifier) -> Bool {
        Self.allows(id)
    }

    // MARK: - Apple push (PUSH-GATEWAY §5, §11.2)

    /// The OS gave the device token: registered with the vault (``PushRegistrar``). Never logged.
    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        AppComposition.shared.push.tokenReceived(Self.hex(deviceToken))
    }

    /// The OS gave none (no network, no entitlement): nothing is registered, and the next open of the vault asks again. Nothing
    /// is logged.
    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {}

    /// A remote notification while the app runs or is woken in the background: the registration's challenge push
    /// (`{"aps":{"content-available":1},"c":"<code>"}`) is answered to the vault, within the time iOS allows (about 30 s; 20 s
    /// here). Nothing else is done with a push: the wake is handled by the app's own collector.
    func application(
        _ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any]
    ) async -> UIBackgroundFetchResult {
        guard case .challenge(let code) = PushPayload.classify(userInfo) else { return .noData }
        let push = AppComposition.shared.push
        let first = FirstOf()
        let taken = Taken()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            first.arm(continuation)
            let timeout = Task {
                try? await Task.sleep(for: .seconds(20))
                first.finish()
            }
            Task { @MainActor in
                taken.value = await push.challenge(code)
                first.finish()
                timeout.cancel()
            }
        }
        return taken.value ? .newData : .noData
    }

    /// An APNs device token as the vault takes it: lowercase hex (VAULT-MESSAGING §14.1).
    nonisolated static func hex(_ token: Data) -> String { token.map { String(format: "%02x", $0) }.joined() }

    nonisolated static func allows(_ id: UIApplication.ExtensionPointIdentifier) -> Bool { id != .keyboard }

    /// §6.1: data excluded from backups (vettid-android `allowBackup=false`): the directories the app writes to are
    /// marked, so that nothing the app keeps reaches iCloud or a computer's backup. Failures are not fatal: the data is
    /// encrypted under keys that are never backed up. Nothing sensitive goes in UserDefaults (Library/Preferences is
    /// backed up); stores live under these directories.
    nonisolated static func excludeFromBackup(_ fm: FileManager = .default) {
        for dir in [FileManager.SearchPathDirectory.applicationSupportDirectory, .documentDirectory] {
            guard var url = try? fm.url(for: dir, in: .userDomainMask, appropriateFor: nil, create: true) else { continue }
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? url.setResourceValues(values)
        }
    }
}

/// What the challenge handler's task hands back.
@MainActor private final class Taken { var value = false }

/// Resumes its continuation once, by whichever of two tasks finishes first.
private final class FirstOf: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?

    func arm(_ c: CheckedContinuation<Void, Never>) { lock.withLock { continuation = c } }

    func finish() {
        let c = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            defer { continuation = nil }
            return continuation
        }
        c?.resume()
    }
}
