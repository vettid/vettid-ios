import Foundation

/// Posts and removes ``LocalNotification``s (``SystemNotificationPoster`` on the iPhone; a list in tests).
@MainActor
public protocol NotificationPoster: AnyObject {
    /// Posts [n]; [added] is told once whether the center took it and it still stands (not removed while it was added).
    func post(_ n: LocalNotification, added: @escaping @MainActor (Bool) -> Void)

    /// Removes the notifications [ids], delivered or pending.
    func remove(_ ids: [String])

    /// Removes every feed item notification still showing, whoever posted it (a process that ended with the vault open
    /// leaves them behind). Notifications that are not a feed item's are kept.
    func removeLeftovers()

    /// Removes the extension's delivered notifications of [itemIDs], found by the extension's mark and the item's key (their
    /// identifiers are the system's); the app's own notifications and other items' stay.
    func removeExtensionCopies(ofItems itemIDs: Set<String>)

    /// Removes the extension's delivered summaries of [categories], found by the extension's mark and the summary's category
    /// (``PushPayload/summaryKey``): a summary that is a wake's main content has the system's identifier.
    func removeExtensionSummaries(of categories: Set<NotifyCategory>)
}

extension NotificationPoster {
    func post(_ n: LocalNotification) { post(n, added: { _ in }) }
}
