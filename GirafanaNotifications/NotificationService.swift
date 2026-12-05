import UserNotifications

/// Runs before iOS or macOS shows a relay push: opens sealed alerts from the user's own relay,
/// adds the server's name and notes what the push showed. See `RelayPushContent`.
final class NotificationService: UNNotificationServiceExtension {
    override func didReceive(
        _ request: UNNotificationRequest,
        withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void
    ) {
        guard let content = request.content.mutableCopy() as? UNMutableNotificationContent else {
            contentHandler(request.content)
            return
        }
        // Keychain reads and one AES-GCM open: done well within the extension's time limit, so
        // serviceExtensionTimeWillExpire never needs a fallback.
        RelayPushContent.prepare(content)
        contentHandler(content)
    }
}
