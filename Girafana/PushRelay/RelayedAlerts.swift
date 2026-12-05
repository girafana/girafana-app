import Foundation
import UserNotifications

/// What relay pushes told the user: the ones still in Notification Center, and the ones the
/// notification extension noted when it showed them (which outlast clearing the notification).
/// The background alert check reads this so it doesn't announce an alert a push already showed.
struct RelayedAlerts: Sendable {
    struct Push: Sendable, Equatable {
        /// The app's id for the server (`ServerProfile.id`), as the relay echoes it back.
        let serverID: String
        /// "firing" or "resolved".
        let status: String
        let names: Set<String>
        let date: Date
    }

    var pushes: [Push] = []

    /// Reads the relay pushes in Notification Center and the ones the extension noted.
    static func delivered(store: CredentialStore = .shared) async -> RelayedAlerts {
        let inCenter = await withCheckedContinuation { continuation in
            UNUserNotificationCenter.current().getDeliveredNotifications { notifications in
                continuation.resume(returning: notifications.compactMap {
                    Push(userInfo: $0.request.content.userInfo, date: $0.date)
                })
            }
        }
        return RelayedAlerts(pushes: inCenter + store.loadRelayShownPushes().map(Push.init))
    }

    /// True when a relay push showed this alert after it started firing. A push from before that
    /// belongs to an earlier time the alert fired; two minutes of slack cover clock differences
    /// between Grafana and this device.
    func showed(alertNamed name: String, serverID: UUID, startedAt: Date?) -> Bool {
        let since = startedAt.map { $0.addingTimeInterval(-120) } ?? .distantPast
        return pushes.contains {
            $0.serverID == serverID.uuidString && $0.status == "firing" && $0.names.contains(name) && $0.date >= since
        }
    }

    /// True when a relay push reported resolved alerts for this server after `date`.
    func reportedResolved(serverID: String, since date: Date) -> Bool {
        pushes.contains { $0.serverID == serverID && $0.status == "resolved" && $0.date >= date }
    }
}

extension RelayedAlerts.Push {
    init(_ shown: RelayShownPush) {
        self.init(serverID: shown.serverID, status: shown.status, names: Set(shown.names), date: shown.date)
    }

    /// Reads a relay push's payload: `serverID` at the top, and `girafana.status`,
    /// `girafana.alerts` (the alert names) and `girafana.t` (when the relay sent it, which counts
    /// over `date`, when it arrived). Other notifications give nil, and so do sealed pushes: their
    /// names are only in the sealed text, which the extension noted when it opened it.
    init?(userInfo: [AnyHashable: Any], date: Date) {
        guard let info = userInfo["girafana"] as? [String: Any],
              let status = info["status"] as? String,
              let serverID = userInfo["serverID"] as? String,
              info["sealed"] == nil
        else {
            return nil
        }
        self.init(
            serverID: serverID,
            status: status,
            names: Set(info["alerts"] as? [String] ?? []),
            date: RelayPushContent.sentAt(info) ?? date
        )
    }
}
