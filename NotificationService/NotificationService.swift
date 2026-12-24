import UserNotifications
import VettIDPushWake

/// The notification service extension (PUSH-GATEWAY §11.2, IOS-PLAN §6.7, §6.9). It forwards the wake to ``WakeExtensionHost``:
/// the push snapshot is read, the relay is collected without acking, what was collected is opened in memory, and one notification
/// is built by the Content rules and handed over. When it cannot finish (a timeout, no network, before the first unlock, any
/// error) the wake's own content shows: the payload's fallback, "New activity in VettID" (the key `WAKE_FALLBACK`, which this
/// extension's own strings resolve as the app's do).
final class NotificationService: UNNotificationServiceExtension {
    private let host = WakeExtensionHost()

    override func didReceive(
        _ request: UNNotificationRequest, withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void
    ) {
        host.didReceive(request, handler: contentHandler)
    }

    override func serviceExtensionTimeWillExpire() {
        host.timeWillExpire()
    }
}
