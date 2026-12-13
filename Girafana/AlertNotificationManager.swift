import Foundation
import UserNotifications

#if os(iOS)
import BackgroundTasks

/// Minimal surface of `BGAppRefreshTask` so background refresh launch and expiration can be
/// exercised off the main thread in tests without instantiating `BGTask` directly.
internal protocol BackgroundRefreshTaskHandling: AnyObject {
    var expirationHandler: (() -> Void)? { get set }
    func setTaskCompleted(success: Bool)
}

extension BGAppRefreshTask: BackgroundRefreshTaskHandling {}

/// Bridges `BGTask.expirationHandler` (which `BGTaskScheduler` invokes on a background queue)
/// with the `@MainActor` refresh `Task`, even if expiration fires before the task is attached.
private final class BackgroundRefreshExpiry: @unchecked Sendable {
    private let lock = NSLock()
    private var expired = false
    private var task: Task<Void, Never>?

    func attach(_ task: Task<Void, Never>) {
        let shouldCancel: Bool = lock.withLock {
            self.task = task
            return expired
        }
        if shouldCancel { task.cancel() }
    }

    func expire() {
        let running: Task<Void, Never>? = lock.withLock {
            expired = true
            return task
        }
        running?.cancel()
    }

    func clear() {
        lock.withLock { task = nil }
    }
}
#endif

enum NotificationEnableResult: Equatable, Sendable {
    case enabled
    case disabled
    case denied
    case notDetermined
    case failed(String)

    var isEnabled: Bool {
        if case .enabled = self { return true }
        return false
    }

    @MainActor
    var userFacingHint: String? {
        switch self {
        case .enabled, .disabled:
            return nil
        case .denied:
            return "Notifications are turned off for Girafana. Enable them in \(GirafanaSystem.notificationSettingsPath)."
        case .notDetermined:
            #if os(macOS)
            return "Permission was not confirmed. Allow the macOS notification prompt or enable Girafana in \(GirafanaSystem.notificationSettingsPath)."
            #else
            return "Permission was not granted. You can enable Girafana notifications in \(GirafanaSystem.notificationSettingsPath)."
            #endif
        case .failed(let message):
            return message
        }
    }
}

@MainActor
final class AlertNotificationManager: NSObject, UNUserNotificationCenterDelegate {
    struct NotificationDeliverySettings: Sendable {
        let authorized: Bool
        let canBadge: Bool
    }

    struct DeliveredNotificationInfo: Sendable, Equatable {
        let identifier: String
        let serverID: String?
    }

    static let shared = AlertNotificationManager()
    nonisolated static let backgroundTaskID = "app.girafana.alertcheck"

    private let store: CredentialStore
    private let fetchSettingsHandler: @MainActor () async -> NotificationDeliverySettings
    private let setBadgeCountHandler: @MainActor (Int) async -> Void
    private let fetchDeliveredNotificationsHandler: @MainActor () async -> [DeliveredNotificationInfo]
    private let removeDeliveredNotificationsHandler: @MainActor ([String]) -> Void
    private let fetchRelayedAlertsHandler: @MainActor () async -> RelayedAlerts
    private let postNotificationHandler: @MainActor (String, String, String, Bool, UUID?, TimeInterval?) async throws -> Void
    private var didConfigure = false
    private var snapshotRunCounter: UInt64 = 0
    private var latestCommittedRunByServer: [UUID: UInt64] = [:]
    // Unannounced alerts still count toward the badge. The value identifies this firing
    // period even if a newer snapshot confirms it while a notification is being posted.
    private var pendingFiringIDs: [String: UInt64] = [:]
    private var postingFiringIDs: Set<String> = []
    // Resolved alerts wait here until an "Alert Resolved" notice for them is posted, so a newer or
    // cancelled poll never loses one. `since` is when the relay may first have reported it.
    private struct PendingResolve {
        let since: Date
        let runID: UInt64
    }
    private var pendingResolvedIDs: [String: PendingResolve] = [:]
    private var postingResolvedIDs: Set<String> = []
    private var activeBadgeSyncTask: Task<Void, Never>?
    private var badgeSyncNeedsRetry = false
    private var badgeSyncForceZeroWhenDisabled = false
    var onOpenAlertsRequested: ((UUID?) -> Void)?
    /// Called when the user taps a message from a message channel, with the page it links to.
    var onOpenMessageRequested: ((URL?) -> Void)?
    /// Called when a relay push arrives while Girafana is open, so the alert list can catch up.
    var onRelayPushPresented: (() -> Void)?

    #if os(macOS)
    private var macPollingTask: Task<Void, Never>?
    #endif

    internal init(
        store: CredentialStore = .shared,
        fetchSettings: (@MainActor () async -> NotificationDeliverySettings)? = nil,
        setBadgeCount: (@MainActor (Int) async -> Void)? = nil,
        fetchDeliveredNotifications: (@MainActor () async -> [DeliveredNotificationInfo])? = nil,
        removeDeliveredNotifications: (@MainActor ([String]) -> Void)? = nil,
        fetchRelayedAlerts: (@MainActor () async -> RelayedAlerts)? = nil,
        postNotification: (@MainActor (String, String, String, Bool, UUID?, TimeInterval?) async throws -> Void)? = nil
    ) {
        self.store = store
        self.fetchSettingsHandler = fetchSettings ?? {
            let settings = await UNUserNotificationCenter.current().notificationSettings()
            let authorized = Self.isAuthorized(settings.authorizationStatus)
            return NotificationDeliverySettings(
                authorized: authorized,
                canBadge: authorized || settings.badgeSetting == .enabled
            )
        }
        self.setBadgeCountHandler = setBadgeCount ?? { count in
            try? await UNUserNotificationCenter.current().setBadgeCount(count)
        }
        self.fetchDeliveredNotificationsHandler = fetchDeliveredNotifications ?? {
            await Self.loadDeliveredNotificationInfos()
        }
        self.removeDeliveredNotificationsHandler = removeDeliveredNotifications ?? { ids in
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ids)
        }
        self.fetchRelayedAlertsHandler = fetchRelayedAlerts ?? {
            await RelayedAlerts.delivered(store: store)
        }
        self.postNotificationHandler = postNotification ?? { id, title, body, critical, serverID, delaySeconds in
            try await Self.addLocalNotification(
                id: id,
                title: title,
                body: body,
                critical: critical,
                serverID: serverID,
                delaySeconds: delaySeconds
            )
        }
        super.init()
    }

    func configure() {
        UNUserNotificationCenter.current().delegate = self
        guard !didConfigure else { return }
        didConfigure = true

        #if os(iOS)
        Self.registerBackgroundRefreshTask()
        #elseif os(macOS)
        startMacBackgroundPollingIfNeeded()
        #endif
    }

    func authorizationStatus() async -> UNAuthorizationStatus {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        return settings.authorizationStatus
    }

    func requestPermissionAndEnable() async -> NotificationEnableResult {
        configure()

        let currentStatus = await authorizationStatus()
        if currentStatus == .authorized {
            store.updateNotificationPreferences { $0.enabled = true }
            scheduleBackgroundCheck()
            return .enabled
        }

        if currentStatus == .denied {
            store.updateNotificationPreferences { $0.enabled = false }
            return .denied
        }

        do {
            let granted = try await UNUserNotificationCenter.current().requestAuthorization(
                options: [.alert, .badge, .sound]
            )
            let updatedStatus = await authorizationStatus()
            let effectiveGranted = granted || isAuthorizedStatus(updatedStatus)

            store.updateNotificationPreferences { $0.enabled = effectiveGranted }
            if effectiveGranted {
                scheduleBackgroundCheck()
                return .enabled
            }
            return updatedStatus == .denied ? .denied : .notDetermined
        } catch {
            let updatedStatus = await authorizationStatus()
            store.updateNotificationPreferences { $0.enabled = false }

            if updatedStatus == .denied {
                return .denied
            }

            let nsError = error as NSError
            #if os(macOS)
            if nsError.domain == UNErrorDomain,
               nsError.code == UNError.Code.notificationsNotAllowed.rawValue
            {
                return .failed(
                    "macOS blocked notifications for this build (\(error.localizedDescription)). Enable Girafana in \(GirafanaSystem.notificationSettingsPath), or run a code-signed build."
                )
            }
            #endif

            return .failed(
                "Could not enable notifications: \(error.localizedDescription) You can enable Girafana in \(GirafanaSystem.notificationSettingsPath)."
            )
        }
    }

    func setEnabledResult(_ enabled: Bool) async -> NotificationEnableResult {
        if enabled {
            return await requestPermissionAndEnable()
        } else {
            store.updateNotificationPreferences { $0.enabled = false }
            discardPendingResolvedNotices()
            #if os(iOS)
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.backgroundTaskID)
            #elseif os(macOS)
            macPollingTask?.cancel()
            macPollingTask = nil
            #endif
            await syncBadgeToCurrentState(forceZeroWhenDisabled: true)
            return .disabled
        }
    }

    /// Drops resolved notices still waiting to be posted, so turning resolved notices (or all
    /// notifications) off and on again between polls doesn't announce an old resolve.
    private func discardPendingResolvedNotices() {
        pendingResolvedIDs.removeAll()
    }

    @discardableResult
    func setNotifyOnResolved(_ enabled: Bool) -> NotificationPreferences {
        let prefs = store.updateNotificationPreferences { $0.notifyOnResolved = enabled }
        if !enabled { discardPendingResolvedNotices() }
        return prefs
    }

    func setEnabled(_ enabled: Bool) async -> Bool {
        await setEnabledResult(enabled).isEnabled
    }

    func scheduleBackgroundCheck() {
        let prefs = store.loadNotificationPreferences()
        guard prefs.enabled else { return }
        #if os(iOS)
        let request = BGAppRefreshTaskRequest(identifier: Self.backgroundTaskID)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        try? BGTaskScheduler.shared.submit(request)
        #elseif os(macOS)
        startMacBackgroundPollingIfNeeded()
        #endif
    }

    /// Prunes history and delivered notifications for servers that are no longer configured.
    func reconcileMonitoredServers() async {
        let delivered = await fetchDeliveredNotificationsHandler()
        guard !Task.isCancelled else { return }
        await syncBadgeToCurrentState()
        guard !Task.isCancelled else { return }

        // Check the registry after the last suspension and hold it steady through removal.
        store.withNotificationState {
            let configuredIDs = Set(store.loadServers().map { $0.id.uuidString })
            let staleIDs = delivered.compactMap { item -> String? in
                if configuredIDs.isEmpty {
                    return item.identifier
                }
                guard let serverID = item.serverID else { return nil }
                return configuredIDs.contains(serverID) ? nil : item.identifier
            }
            if !staleIDs.isEmpty {
                removeDeliveredNotificationsHandler(staleIDs)
            }
            store.pruneRelayShownPushes(keepingServerIDs: configuredIDs)
        }
    }

    func processServerSnapshots(
        _ entries: [(server: ServerProfile, snapshot: AlertsSnapshot)],
        runID: UInt64,
        announceNew: Bool = true
    ) async {
        guard !Task.isCancelled else { return }

        let settings = await fetchSettingsHandler()
        guard !Task.isCancelled else { return }

        let preRelayedPrefs = store.loadNotificationPreferences()
        let relayed: RelayedAlerts?
        if settings.authorized && announceNew && preRelayedPrefs.enabled && preRelayedPrefs.lastCheckedAt != nil {
            relayed = await fetchRelayedAlertsHandler()
            guard !Task.isCancelled else { return }
        } else {
            relayed = nil
        }

        var itemsToAnnounce: [(key: String, server: ServerProfile, alert: GrafanaActiveAlert)] = []
        var announcing = false
        var showServerPrefix = false

        store.withNotificationState {
            let servers = store.loadServers()
            let configuredIDs = Set(servers.map { $0.id.uuidString })
            let monitoredIDs = Set(servers.filter(\.alertsEnabled).map(\.id))
            prunePendingNotices(keepingServerIDs: configuredIDs)
            showServerPrefix = servers.count > 1

            store.updateNotificationPreferences { prefs in
                prefs.pruneSeenFiringIDs(keepingServerIDs: configuredIDs)
                let previousLastCheckedAt = prefs.lastCheckedAt
                let shouldAnnounce = prefs.enabled && settings.authorized && announceNew && previousLastCheckedAt != nil
                announcing = shouldAnnounce
                if !prefs.enabled || !prefs.notifyOnResolved {
                    pendingResolvedIDs.removeAll()
                }
                // Allow slack for Grafana's API lagging behind Alertmanager.
                let resolvedSince = (previousLastCheckedAt ?? .distantPast).addingTimeInterval(-600)
                var seen = Set(prefs.seenFiringIDs)

                for (server, snapshot) in entries where monitoredIDs.contains(server.id) {
                    guard (latestCommittedRunByServer[server.id] ?? 0) < runID else { continue }
                    latestCommittedRunByServer[server.id] = runID
                    prefs.lastCheckedAt = max(prefs.lastCheckedAt ?? .distantPast, snapshot.fetchedAt)

                    let prefix = "\(server.id.uuidString)::"
                    let firing = snapshot.activeAlerts.filter { !$0.isSilenced }
                    let current = Set(firing.map { prefix + $0.id })
                    if snapshot.isComplete {
                        let resolved = seen.filter { $0.hasPrefix(prefix) && !current.contains($0) }
                        seen.subtract(resolved)
                        if shouldAnnounce && prefs.notifyOnResolved {
                            for key in resolved {
                                pendingResolvedIDs[key] = PendingResolve(since: resolvedSince, runID: runID)
                            }
                        }
                        pendingFiringIDs = pendingFiringIDs.filter { key, _ in
                            !key.hasPrefix(prefix) || current.contains(key)
                        }
                    }
                    // An alert that fires again is no longer waiting for its resolved notice.
                    pendingResolvedIDs = pendingResolvedIDs.filter { !current.contains($0.key) }

                    for alert in firing {
                        let key = prefix + alert.id
                        guard !seen.contains(key) else { continue }
                        if relayed?.showed(alertNamed: alert.name, serverID: server.id, startedAt: alert.startsAt) == true {
                            pendingFiringIDs.removeValue(forKey: key)
                            seen.insert(key)
                        } else if shouldAnnounce {
                            if pendingFiringIDs[key] == nil {
                                pendingFiringIDs[key] = runID
                            }
                            itemsToAnnounce.append((key, server, alert))
                        } else if pendingFiringIDs[key] == nil || !prefs.enabled {
                            // A quiet refresh must leave any previously queued post available for retry.
                            pendingFiringIDs.removeValue(forKey: key)
                            seen.insert(key)
                        }
                    }
                }
                if seen != Set(prefs.seenFiringIDs) {
                    prefs.seenFiringIDs = Array(seen)
                }
                // Drop notices for alerts that fire again or servers no longer monitored.
                pendingResolvedIDs = pendingResolvedIDs.filter { key, _ in
                    guard let serverID = NotificationPreferences.serverIDString(fromFiringKey: key)
                        .flatMap(UUID.init(uuidString:)),
                        monitoredIDs.contains(serverID)
                    else { return false }
                    return !seen.contains(key) && pendingFiringIDs[key] == nil
                }
            }
        }

        for item in itemsToAnnounce {
            guard !Task.isCancelled else { break }
            let serverID = item.server.id
            guard latestCommittedRunByServer[serverID] == runID,
                  store.loadNotificationPreferences().enabled,
                  store.server(id: serverID)?.alertsEnabled == true,
                  let firingID = pendingFiringIDs[item.key],
                  // An older poll may still be posting this alert. Should that post fail, the
                  // alert stays pending and is only retried on the next poll, not by this one.
                  postingFiringIDs.insert(item.key).inserted
            else { continue }

            defer { postingFiringIDs.remove(item.key) }
            let prefix = showServerPrefix ? "[\(item.server.displayName)] " : ""
            let severityLabel = item.alert.severity == .critical ? "Critical Alert" : "Alert Firing"
            do {
                try await postLocalNotification(
                    id: "alert-fire-\(item.key)",
                    title: "\(prefix)\(severityLabel): \(item.alert.name)",
                    body: item.alert.summary.isEmpty ? item.alert.description : item.alert.summary,
                    critical: item.alert.severity == .critical,
                    serverID: serverID,
                    delaySeconds: nil
                )
            } catch {
                // Leave the alert pending so a later poll can retry it.
                continue
            }
            let withdraw = store.withNotificationState { () -> Bool in
                if pendingFiringIDs[item.key] == firingID, store.server(id: serverID) != nil {
                    pendingFiringIDs.removeValue(forKey: item.key)
                    store.updateNotificationPreferences { $0.seenFiringIDs.append(item.key) }
                    return false
                }
                // A newer poll saw this alert resolve (or its server was removed) while the banner
                // was on its way, so it must not stay on screen.
                return pendingFiringIDs[item.key] == nil
                    && !store.loadNotificationPreferences().seenFiringIDs.contains(item.key)
            }
            if withdraw {
                removeDeliveredNotificationsHandler(["alert-fire-\(item.key)"])
            }
        }

        // A cancelled poll leaves its resolved notices pending for the next one.
        guard !Task.isCancelled else { return }
        if announcing {
            await postPendingResolvedNotices(runID: runID, relayed: relayed)
        }

        await syncBadgeToCurrentState()
    }

    /// Posts one notice for the pending resolved alerts of the servers this poll is the latest for.
    /// They stay pending until that post succeeds, so a newer poll retries them.
    private func postPendingResolvedNotices(runID: UInt64, relayed: RelayedAlerts?) async {
        let currentPrefs = store.loadNotificationPreferences()
        guard currentPrefs.enabled, currentPrefs.notifyOnResolved else { return }
        let liveMonitoredIDs = Set(store.loadServers().filter(\.alertsEnabled).map { $0.id.uuidString })
        let seen = Set(currentPrefs.seenFiringIDs)

        var claimed: [String: UInt64] = [:]
        for (key, pending) in pendingResolvedIDs where !postingResolvedIDs.contains(key) {
            guard let serverID = NotificationPreferences.serverIDString(fromFiringKey: key),
                  liveMonitoredIDs.contains(serverID),
                  let uuid = UUID(uuidString: serverID),
                  latestCommittedRunByServer[uuid] == runID
            else { continue }
            if seen.contains(key) || pendingFiringIDs[key] != nil
                || relayed?.reportedResolved(serverID: serverID, since: pending.since) == true
            {
                // It fired again, or the relay already told the user it resolved.
                pendingResolvedIDs.removeValue(forKey: key)
                continue
            }
            claimed[key] = pending.runID
        }
        guard !claimed.isEmpty else { return }

        postingResolvedIDs.formUnion(claimed.keys)
        defer { postingResolvedIDs.subtract(claimed.keys) }
        let activeCount = badgeCount(for: currentPrefs, monitoredServerIDs: liveMonitoredIDs)
        do {
            try await postLocalNotification(
                id: "alert-resolved-\(Int(Date().timeIntervalSince1970))",
                title: claimed.count == 1 ? "Alert Resolved" : "\(claimed.count) Alerts Resolved",
                body: activeCount == 0
                    ? "All monitored alerts are now clear."
                    : "\(activeCount) alert(s) still active.",
                critical: false,
                serverID: nil,
                delaySeconds: nil
            )
        } catch {
            return
        }
        for (key, claimedRunID) in claimed where pendingResolvedIDs[key]?.runID == claimedRunID {
            pendingResolvedIDs.removeValue(forKey: key)
        }
    }

    /// Take a generation before starting any network requests for the poll.
    func beginPoll() -> UInt64 {
        snapshotRunCounter += 1
        return snapshotRunCounter
    }

    private func prunePendingNotices(keepingServerIDs configuredIDs: Set<String>) {
        func isConfigured(_ key: String) -> Bool {
            guard let serverID = NotificationPreferences.serverIDString(fromFiringKey: key) else { return false }
            return configuredIDs.contains(serverID)
        }
        pendingFiringIDs = pendingFiringIDs.filter { isConfigured($0.key) }
        pendingResolvedIDs = pendingResolvedIDs.filter { isConfigured($0.key) }
    }

    private func badgeCount(for prefs: NotificationPreferences, monitoredServerIDs: Set<String>) -> Int {
        Set(prefs.seenFiringIDs).union(pendingFiringIDs.keys).reduce(into: 0) { count, key in
            if let serverID = NotificationPreferences.serverIDString(fromFiringKey: key),
               monitoredServerIDs.contains(serverID)
            {
                count += 1
            }
        }
    }

    /// Serializes badge updates and always computes the target count from live store state after
    /// awaiting settings or OS badge calls, so an earlier reconcile/poll never overwrites a newer count.
    private func syncBadgeToCurrentState(forceZeroWhenDisabled: Bool = false) async {
        if forceZeroWhenDisabled {
            badgeSyncForceZeroWhenDisabled = true
        }
        if let inFlight = activeBadgeSyncTask {
            badgeSyncNeedsRetry = true
            await inFlight.value
            return
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.activeBadgeSyncTask = nil }
            repeat {
                self.badgeSyncNeedsRetry = false
                let forceZero = self.badgeSyncForceZeroWhenDisabled
                self.badgeSyncForceZeroWhenDisabled = false

                let settings = await self.fetchSettingsHandler()
                let (prefs, targetBadge) = self.store.withNotificationState {
                    let servers = self.store.loadServers()
                    let configuredIDs = Set(servers.map { $0.id.uuidString })
                    let monitoredIDs = Set(servers.filter(\.alertsEnabled).map { $0.id.uuidString })

                    self.prunePendingNotices(keepingServerIDs: configuredIDs)
                    let prefs = self.store.updateNotificationPreferences { $0.pruneSeenFiringIDs(keepingServerIDs: configuredIDs) }
                    return (prefs, prefs.enabled ? self.badgeCount(for: prefs, monitoredServerIDs: monitoredIDs) : 0)
                }
                if settings.canBadge || (forceZero && !prefs.enabled) {
                    await self.setBadgeCountHandler(targetBadge)
                }

                let freshServers = self.store.loadServers()
                let freshMonitoredIDs = Set(freshServers.filter(\.alertsEnabled).map { $0.id.uuidString })
                let freshPrefs = self.store.loadNotificationPreferences()
                let freshTarget = freshPrefs.enabled
                    ? self.badgeCount(for: freshPrefs, monitoredServerIDs: freshMonitoredIDs)
                    : 0
                if freshTarget != targetBadge {
                    self.badgeSyncNeedsRetry = true
                }
            } while self.badgeSyncNeedsRetry
        }
        activeBadgeSyncTask = task
        await task.value
    }

    func sendTestNotification(activeAlerts: [GrafanaActiveAlert] = [], serverName: String? = nil) async throws {
        try await ensureAuthorized()

        let prefix = (serverName != nil && store.loadServers().count > 1) ? "[\(serverName!)] " : ""
        let title: String
        let body: String
        if let first = activeAlerts.first(where: { !$0.isSilenced }) {
            let extra = activeAlerts.count > 1 ? " (+\(activeAlerts.count - 1) more)" : ""
            title = "\(prefix)Girafana Alert: \(first.name)\(extra)"
            body = first.summary.isEmpty ? first.description : first.summary
        } else {
            title = "Girafana Alerts Ready"
            body = "You'll be notified when Grafana or Prometheus alerts fire or resolve."
        }

        try await postLocalNotification(
            id: "girafana-test-\(UUID().uuidString)",
            title: title,
            body: body,
            critical: false,
            serverID: store.loadActiveServerID(),
            delaySeconds: nil
        )
    }

    func isAuthorizedStatus(_ status: UNAuthorizationStatus) -> Bool {
        Self.isAuthorized(status)
    }

    private static func isAuthorized(_ status: UNAuthorizationStatus) -> Bool {
        #if os(iOS)
        return status == .authorized || status == .provisional || status == .ephemeral
        #else
        return status == .authorized || status == .provisional
        #endif
    }

    private func ensureAuthorized() async throws {
        let status = await authorizationStatus()
        if isAuthorizedStatus(status) {
            if !store.loadNotificationPreferences().enabled {
                store.updateNotificationPreferences { $0.enabled = true }
                scheduleBackgroundCheck()
            }
            return
        }
        switch status {
        case .notDetermined:
            let result = await requestPermissionAndEnable()
            if !result.isEnabled {
                throw NSError(domain: "Girafana", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: result.userFacingHint
                        ?? "Notification permission was denied. Enable it in \(GirafanaSystem.notificationSettingsPath).",
                ])
            }
        case .denied:
            throw NSError(domain: "Girafana", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "Notifications are disabled for Girafana in \(GirafanaSystem.notificationSettingsPath).",
            ])
        default:
            break
        }
    }

    #if os(iOS)
    /// Registers the background refresh handler outside `@MainActor`. When `using: nil` is passed,
    /// `BGTaskScheduler` invokes both the launch handler and `expirationHandler` on a private
    /// background queue; a closure created inside a `@MainActor` method inherits `@MainActor`
    /// isolation in Swift 6 and traps at runtime when called off the main queue.
    private nonisolated static func registerBackgroundRefreshTask() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: backgroundTaskID, using: nil) { task in
            guard let refreshTask = task as? BGAppRefreshTask else {
                task.setTaskCompleted(success: false)
                return
            }
            startBackgroundRefresh(refreshTask)
        }
    }

    internal nonisolated static func startBackgroundRefresh(
        _ task: any BackgroundRefreshTaskHandling,
        performRefresh: @escaping @MainActor () async -> Bool = {
            await AlertNotificationManager.shared.runBackgroundRefreshWork()
        }
    ) {
        nonisolated(unsafe) let refreshTask = task
        let expiry = BackgroundRefreshExpiry()
        task.expirationHandler = {
            expiry.expire()
        }
        let work = Task { @MainActor in
            defer { expiry.clear() }
            let ok = await performRefresh()
            refreshTask.setTaskCompleted(success: ok && !Task.isCancelled)
        }
        expiry.attach(work)
    }

    private func runBackgroundRefreshWork() async -> Bool {
        scheduleBackgroundCheck()
        guard !Task.isCancelled else { return false }
        let ok = await pollAlertsOnce()
        guard !Task.isCancelled else { return false }
        // Also keeps this device on the relay without the app being opened, for example after
        // the relay lost its data and needs this device to put its webhooks back.
        await PushRelayManager.shared.refresh()
        return ok
    }
    #endif

    #if os(macOS)
    private func startMacBackgroundPollingIfNeeded() {
        guard macPollingTask == nil else { return }
        let prefs = store.loadNotificationPreferences()
        guard prefs.enabled else { return }
        macPollingTask = Task {
            var round = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(300))
                if Task.isCancelled { break }
                _ = await self.pollAlertsOnce()
                // Hourly, the Mac also checks in with the relay, as iOS does in the background.
                round += 1
                if round % 12 == 0 { PushRelayManager.shared.scheduleRefresh() }
            }
        }
    }
    #endif

    private func pollAlertsOnce() async -> Bool {
        let runID = beginPoll()
        let monitored = store.loadServers().filter(\.alertsEnabled)
        guard !monitored.isEmpty else {
            await reconcileMonitoredServers()
            return false
        }

        let storeRef = store
        var results: [(server: ServerProfile, snapshot: AlertsSnapshot)] = []
        await withTaskGroup(of: (ServerProfile, AlertsSnapshot)?.self) { group in
            for server in monitored {
                group.addTask {
                    guard let client = try? GrafanaClient.fromProfile(server, store: storeRef) else {
                        return nil
                    }
                    let sources = try? await client.listDatasources()
                    let promUIDs = (sources ?? []).filter { $0.type == "prometheus" }.map(\.uid)
                    let snapshot = await client.fetchAlertsSnapshot(prometheusUIDs: promUIDs)
                    // Without the datasource list we never asked Prometheus, so its alerts are unknown.
                    return (server, sources == nil ? snapshot.markingFailed("Prometheus") : snapshot)
                }
            }
            for await item in group {
                if let item {
                    results.append((server: item.0, snapshot: item.1))
                }
            }
        }

        guard !results.isEmpty else { return false }
        await processServerSnapshots(results, runID: runID)
        return true
    }

    private func postLocalNotification(
        id: String,
        title: String,
        body: String,
        critical: Bool,
        serverID: UUID?,
        delaySeconds: TimeInterval?
    ) async throws {
        try await postNotificationHandler(id, title, body, critical, serverID, delaySeconds)
    }

    private static func addLocalNotification(
        id: String,
        title: String,
        body: String,
        critical: Bool,
        serverID: UUID?,
        delaySeconds: TimeInterval?
    ) async throws {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.interruptionLevel = critical ? .timeSensitive : .active
        if let serverID {
            content.userInfo = ["serverID": serverID.uuidString]
        }

        let trigger: UNNotificationTrigger? = delaySeconds.map {
            UNTimeIntervalNotificationTrigger(timeInterval: max(0.5, $0), repeats: false)
        }
        let request = UNNotificationRequest(identifier: id, content: content, trigger: trigger)
        try await UNUserNotificationCenter.current().add(request)
    }

    private static func loadDeliveredNotificationInfos() async -> [DeliveredNotificationInfo] {
        let center = UNUserNotificationCenter.current()
        return await withCheckedContinuation { continuation in
            center.getDeliveredNotifications { notifications in
                let infos = notifications.map { notification in
                    DeliveredNotificationInfo(
                        identifier: notification.request.identifier,
                        serverID: notification.request.content.userInfo["serverID"] as? String
                    )
                }
                continuation.resume(returning: infos)
            }
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        // A message to a channel says nothing about alerts, so there's nothing to refresh.
        if notification.request.trigger is UNPushNotificationTrigger,
           !RelayPushContent.isMessage(notification.request.content.userInfo)
        {
            Task { @MainActor in
                AlertNotificationManager.shared.onRelayPushPresented?()
            }
        }
        completionHandler([.banner, .list, .sound, .badge])
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let userInfo = response.notification.request.content.userInfo
        if RelayPushContent.isMessage(userInfo) {
            // A message to a channel opens the page it links to, if any, and otherwise just the app.
            let url = RelayPushContent.clickURL(userInfo)
            Task { @MainActor in
                AlertNotificationManager.shared.onOpenMessageRequested?(url)
            }
            completionHandler()
            return
        }
        let rawServerID = userInfo["serverID"] as? String
        let serverID = rawServerID.flatMap(UUID.init(uuidString:))
        Task { @MainActor in
            AlertNotificationManager.shared.onOpenAlertsRequested?(serverID)
        }
        completionHandler()
    }
}
