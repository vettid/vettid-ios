import UserNotifications

/// The notification service extension (PUSH-GATEWAY §11.2, IOS-PLAN §6.7, §6.9).
///
/// So far it does nothing of the collection: it hands the wake's own content back unchanged, so that a wake still shows the
/// payload's fallback, "New activity in VettID" (the key `WAKE_FALLBACK`, which this extension's own strings resolve as the app's
/// do). The collection, the Content rules and the removal of notifications that carry names come with the next row.
/// Built extension-API-only; it links nothing but UserNotifications.
final class NotificationService: UNNotificationServiceExtension {
    override func didReceive(
        _ request: UNNotificationRequest, withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void
    ) {
        contentHandler(request.content)
    }

    override func serviceExtensionTimeWillExpire() {
        // Nothing is under way: the system shows the content as it came.
    }
}
