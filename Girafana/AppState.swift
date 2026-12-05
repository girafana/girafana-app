import Foundation
import Observation
#if canImport(WidgetKit)
import WidgetKit
#endif

enum AppTab: Hashable {
    case dashboards
    case alerts
    case logs
    case settings
    case pinnedDashboard(String)
}

struct PaywallRequest: Identifiable, Sendable {
    let id = UUID()
    let feature: ProFeature?
}

@MainActor
@Observable
final class AppState {
    var selectedTab: AppTab = .dashboards
    var pendingDashboardUID: String?
    var activeDashboardUID: String?
    var refreshNonce: Int = 0
    var paywallRequest: PaywallRequest?
    /// The scanner for the code an Apple TV shows, open on this iPhone.
    var isSendingToAppleTV = false

    // Multi-server state
    var servers: [ServerProfile] = []
    var activeServerID: UUID?
    var hasToken: Bool = false

    var dashboards: [DashboardSummary] = []
    var datasources: [DatasourceInfo] = []
    var favorites: Set<String> = []
    var pinnedPanels: [PinnedPanelConfig] = []
    var pinnedDashboards: [PinnedDashboardConfig] = []
    var alertsSnapshot: AlertsSnapshot = AlertsSnapshot(activeAlerts: [], rules: [])
    var alertsByServer: [UUID: AlertsSnapshot] = [:]
    var notificationPrefs: NotificationPreferences = NotificationPreferences()
    var rotationPrefs: RotationPreferences = RotationPreferences()
    var displayPrefs: DisplayPreferences = DisplayPreferences()
    var localLayout: LocalLayoutPreferences = LocalLayoutPreferences()
    var isWallboardMode = false

    // Automatic Dashboard Rotation state
    var isRotating = false
    var isRotationPaused = false {
        didSet { rotationHoldChanged() }
    }
    /// Set while the app isn't in front (on Apple TV): rotation holds still without counting as a
    /// pause the person chose.
    var isRotationSuspended = false {
        didSet { rotationHoldChanged() }
    }
    /// What the countdown shows. The turn itself ends at `rotationDeadline`.
    var rotationSecondsRemaining: Int = 30
    /// When this turn ends, on a clock that never jumps: rotation switches then, and whatever
    /// moves with the turn (a scrolling wallboard) times itself against it. nil while nothing
    /// counts down: not rotating, paused or suspended.
    private(set) var rotationDeadline: ContinuousClock.Instant?
    /// What was left of the turn when it was paused or suspended, to the instant.
    private var rotationTimeHeld: Duration?
    /// Counts the turns a rotating wallboard gives its dashboards: one more each time the
    /// countdown starts over, also when the same dashboard stays up or the remote skips ahead.
    private(set) var rotationTurn = 0
    private var rotationTask: Task<Void, Never>?

    var isLoadingDashboards = false
    var isLoadingAlerts = false
    var lastError: String?
    /// True once the active server's dashboard list has been fetched live in this session (false
    /// while displaying a disk-cached list on launch so startup still refreshes in the background).
    var hasLiveDashboards = false
    var dashboardsUpdatedAt: Date?

    // iCloud Sync state
    var isICloudSyncEnabled: Bool = true
    var isSyncingICloud: Bool = false
    @ObservationIgnored private var iCloudSyncTask: Task<Void, Never>?
    var lastICloudSyncDate: Date?
    private var iCloudObserverTask: Task<Void, Never>?
    /// True on the first start on a device while iCloud may still bring in servers set up on the
    /// person's other devices. The app says it's looking instead of asking them to set one up.
    var isLookingInICloud = false
    @ObservationIgnored private var iCloudLookTask: Task<Void, Never>?
    private static let iCloudLookDoneKey = "girafana.icloudFirstLookDone"
    private static let iCloudLookTimeout: Duration = .seconds(20)
    private var previousRealServerIDBeforeDemo: UUID?

    // Request lifecycle, cancellation & caching
    private var activeRefreshTask: Task<Void, Never>?
    private var activeAlertsTask: Task<Void, Never>?
    private var activeRefreshGeneration: Int = 0
    private var alertsRefreshGeneration: Int = 0
    private var lastAlertsRefreshByServer: [UUID: Date] = [:]
    private var cachedPrometheusUIDsByServer: [UUID: [String]] = [:]
    private var layoutSaveTask: Task<Void, Never>?
    /// Observable per-server & global connection revisions. Incremented whenever a server's
    /// endpoint, auth settings, headers, or credentials change, or when caches are cleared, so
    /// open `DashboardDetailView`s re-fetch the dashboard document under the new connection.
    private(set) var serverConnectionRevisions: [UUID: Int] = [:]
    private(set) var globalConnectionRevision: Int = 0
    @ObservationIgnored private var connectionRevisionCounter: Int = 0
    @ObservationIgnored private var cacheSequence: UInt64 = 0
    @ObservationIgnored private var dashboardCache: [String: CachedDashboardState] = [:]
    @ObservationIgnored private var dashboardCacheOrder: [String] = []
    @ObservationIgnored private var serverCatalogCache: [UUID: CachedServerCatalog] = [:]
    @ObservationIgnored private var liveCatalogRevisionByServer: [UUID: Int] = [:]
    @ObservationIgnored private var verifiedCredentialServerIDs: Set<UUID> = []
    @ObservationIgnored private var cacheHydrationTask: Task<Void, Never>?
    private static let maxCachedDashboards = 10

    private let store: CredentialStore
    private let syncEngine = CloudSyncEngine.shared
    private let cacheStore: DashboardCacheStore

    var activeServer: ServerProfile? {
        if let activeServerID, let match = servers.first(where: { $0.id == activeServerID }) {
            return match
        }
        return servers.first
    }

    /// Backwards-compatible view of the active server configuration.
    var config: ServerConfig? {
        activeServer?.legacyConfig
    }

    var isConfigured: Bool {
        guard let active = activeServer else { return false }
        if active.isDemo { return true }
        return active.normalizedBaseURL != nil && hasToken
    }

    var isDemoActive: Bool {
        activeServer?.isDemo == true
    }

    var hasDemoServer: Bool {
        servers.contains(where: \.isDemo)
    }

    var realServers: [ServerProfile] {
        servers.filter { !$0.isDemo }
    }

    var realServerCount: Int {
        realServers.count
    }

    var hasMultipleServers: Bool {
        realServers.count > 1
    }

    func canAddAnotherRealServer(isPro: Bool) -> Bool {
        isPro || realServerCount < 1
    }

    func canUseWallboardRotation(isPro: Bool) -> Bool {
        isPro || isDemoActive
    }

    func canUseLiveTail(isPro: Bool) -> Bool {
        isPro || isDemoActive
    }

    func presentPaywall(for feature: ProFeature? = nil) {
        paywallRequest = PaywallRequest(feature: feature)
    }

    var lokiDatasources: [DatasourceInfo] {
        datasources.filter { $0.type == "loki" }
    }

    var prometheusDatasources: [DatasourceInfo] {
        datasources.filter { $0.type == "prometheus" }
    }

    var activeServerFiringCount: Int {
        alertsSnapshot.firingCount
    }

    func firingCount(for serverID: UUID) -> Int {
        if let snap = alertsByServer[serverID] {
            return snap.firingCount
        }
        if serverID == activeServerID {
            return alertsSnapshot.firingCount
        }
        return 0
    }

    /// Total firing alerts across all servers with alert monitoring enabled (or active server).
    var firingAlertCount: Int {
        let monitored = servers.filter(\.alertsEnabled)
        guard !monitored.isEmpty else { return alertsSnapshot.firingCount }
        var total = 0
        for server in monitored {
            if let snap = alertsByServer[server.id] {
                total += snap.firingCount
            } else if server.id == activeServerID {
                total += alertsSnapshot.firingCount
            }
        }
        return total
    }

    var otherServersWithAlerts: [(server: ServerProfile, firingCount: Int)] {
        servers.compactMap { server in
            guard server.id != activeServerID,
                  let snap = alertsByServer[server.id],
                  snap.firingCount > 0
            else { return nil }
            return (server, snap.firingCount)
        }
    }

    var allActiveAlerts: [(server: ServerProfile, alert: GrafanaActiveAlert)] {
        var list: [(ServerProfile, GrafanaActiveAlert)] = []
        for server in servers {
            let snap = alertsByServer[server.id] ?? (server.id == activeServerID ? alertsSnapshot : nil)
            if let snap {
                for alert in snap.activeAlerts where !alert.isSilenced {
                    list.append((server, alert))
                }
            }
        }
        return list
    }

    /// Dashboards in the order the list shows them: favorites first, then the rest.
    var orderedDashboards: [DashboardSummary] {
        let favs = dashboards.filter { favorites.contains($0.uid) }
        let others = dashboards.filter { !favorites.contains($0.uid) }
        return favs + others
    }

    var rotationPlaylist: [DashboardSummary] {
        if rotationPrefs.scope == .favorites {
            let favs = dashboards.filter { favorites.contains($0.uid) }
            if !favs.isEmpty { return favs }
        }
        return orderedDashboards
    }

    var rotationCurrentPosition: (index: Int, total: Int)? {
        let list = rotationPlaylist
        guard !list.isEmpty else { return nil }
        let idx = list.firstIndex(where: { $0.uid == activeDashboardUID }) ?? 0
        return (idx + 1, list.count)
    }

    var rotationProgress: Double {
        let total = Double(max(1, rotationPrefs.interval.rawValue))
        let elapsed = total - Double(max(0, rotationSecondsRemaining))
        return min(1, max(0, elapsed / total))
    }

    init(store: CredentialStore = .shared, cacheStore: DashboardCacheStore = .shared) {
        self.store = store
        self.cacheStore = cacheStore
        reloadFromStore()
        if let active = activeServer, !active.isDemo, hasToken {
            scheduleCacheHydration(for: active.id)
        }
    }

    func reloadFromStore() {
        servers = store.loadServers()
        activeServerID = store.loadActiveServerID()
        let validIDs = Set(servers.map(\.id))
        verifiedCredentialServerIDs = verifiedCredentialServerIDs.intersection(validIDs)
        if let active = activeServer {
            hasToken = store.hasCredentials(for: active)
            if hasToken {
                verifiedCredentialServerIDs.insert(active.id)
            } else {
                verifiedCredentialServerIDs.remove(active.id)
            }
            favorites = store.loadFavorites(for: active.id)
        } else {
            hasToken = false
            favorites = []
        }
        pinnedPanels = store.loadPinnedPanels()
        pinnedDashboards = store.loadPinnedDashboards()
        validateSelectedTab()
        isICloudSyncEnabled = store.isICloudSyncEnabled
        notificationPrefs = store.loadNotificationPreferences()
        rotationPrefs = store.loadRotationPreferences()
        displayPrefs = store.loadDisplayPreferences()
        localLayout = store.loadLocalLayoutPreferences()
        if !isRotating {
            rotationSecondsRemaining = rotationPrefs.interval.rawValue
        }
    }

    // MARK: - iCloud Sync

    func startICloudSync() {
        isICloudSyncEnabled = store.isICloudSyncEnabled
        if isICloudSyncEnabled {
            beginICloudLookIfFirstStart()
            let storeRef = store
            Task { [weak self] in
                await Task.detached(priority: .utility) {
                    storeRef.migrateSecretsToICloudKeychain()
                }.value
                await self?.syncICloudNow()
            }
        }

        guard iCloudObserverTask == nil else { return }
        iCloudObserverTask = Task { [weak self] in
            for await _ in NotificationCenter.default.notifications(
                named: NSUbiquitousKeyValueStore.didChangeExternallyNotification
            ) {
                guard let self else { break }
                if self.isICloudSyncEnabled {
                    await self.syncICloudNow()
                }
            }
        }
    }

    /// A fresh install has an empty iCloud key-value store until the system downloads it, which can
    /// take a few seconds or more. On the first start with nothing set up, keep checking for a while
    /// so servers from the person's other devices can arrive before setup is offered.
    private func beginICloudLookIfFirstStart() {
        guard iCloudLookTask == nil,
              !isConfigured,
              !UserDefaults.standard.bool(forKey: Self.iCloudLookDoneKey),
              FileManager.default.ubiquityIdentityToken != nil
        else { return }

        isLookingInICloud = true
        iCloudLookTask = Task { [weak self] in
            var deadline = ContinuousClock.now.advanced(by: Self.iCloudLookTimeout)
            while ContinuousClock.now < deadline {
                try? await Task.sleep(for: .seconds(2))
                guard let self, self.isLookingInICloud else { return }
                await self.syncICloudNow()
                // Tokens come through iCloud Keychain, which can arrive after the server list.
                if !self.hasToken, let active = self.activeServer, self.store.hasCredentials(for: active) {
                    self.hasToken = true
                }
                if self.isConfigured { break }
                if self.servers.contains(where: { !$0.isDemo }) {
                    #if os(tvOS)
                    // Apple TV asks for each server's sign-in itself, so the servers arriving is enough.
                    break
                    #else
                    // The servers are here but their sign-in isn't yet. Wait a little for iCloud
                    // Keychain, then let the person sign in themselves.
                    deadline = min(deadline, ContinuousClock.now.advanced(by: .seconds(6)))
                    #endif
                }
            }
            self?.finishICloudLook()
        }
    }

    /// Stops looking in iCloud for servers, for good on this device. Called when the look times out,
    /// finds a server, or the person chooses to set one up themselves.
    func finishICloudLook() {
        iCloudLookTask?.cancel()
        iCloudLookTask = nil
        guard isLookingInICloud else { return }
        isLookingInICloud = false
        UserDefaults.standard.set(true, forKey: Self.iCloudLookDoneKey)
    }

    func setICloudSyncEnabled(_ enabled: Bool) {
        isICloudSyncEnabled = enabled
        let previousActiveID = activeServerID
        let result = syncEngine.setEnabled(enabled)
        if enabled {
            lastICloudSyncDate = Date()
            if result.didChangeLocalState {
                applyICloudSyncResult(previousActiveID: previousActiveID)
            }
        }
    }

    /// Takes in what iCloud has. If a sync is already running, this waits for it instead, so the
    /// caller sees what it brought in.
    func syncICloudNow() async {
        guard isICloudSyncEnabled else { return }
        if let running = iCloudSyncTask {
            await running.value
            return
        }
        let task = Task {
            await runICloudSync()
            iCloudSyncTask = nil
        }
        iCloudSyncTask = task
        await task.value
    }

    private func runICloudSync() async {
        isSyncingICloud = true
        defer { isSyncingICloud = false }

        let previousActiveID = activeServerID
        let engine = syncEngine
        let result = await Task.detached(priority: .utility) {
            engine.syncNow()
        }.value
        lastICloudSyncDate = Date()

        if result.didChangeLocalState {
            applyICloudSyncResult(previousActiveID: previousActiveID)
        }
    }

    private func applyICloudSyncResult(previousActiveID: UUID?) {
        let wasConfigured = isConfigured
        let previousFingerprints = Dictionary(uniqueKeysWithValues: servers.map { ($0.id, $0.connectionFingerprint) })
        reloadFromStore()
        let validServerIDs = Set(servers.map(\.id))
        alertsByServer = alertsByServer.filter { validServerIDs.contains($0.key) }
        cachedPrometheusUIDsByServer = cachedPrometheusUIDsByServer.filter { validServerIDs.contains($0.key) }
        lastAlertsRefreshByServer = lastAlertsRefreshByServer.filter { validServerIDs.contains($0.key) }
        pruneDashboardCache(keepingServerIDs: validServerIDs)

        // Any surviving server whose endpoint, auth method, username, or TLS setting changed
        // through iCloud gets a fresh connection revision and cache invalidation.
        var activeConnectionChanged = false
        for server in servers {
            if let oldFP = previousFingerprints[server.id], oldFP != server.connectionFingerprint {
                clearDashboardCache(for: server.id)
                verifiedCredentialServerIDs.remove(server.id)
                if server.id == activeServerID {
                    activeConnectionChanged = true
                }
            }
        }
        if !wasConfigured && isConfigured, let sid = activeServerID {
            clearDashboardCache(for: sid)
            activeConnectionChanged = true
        }

        reloadWidgets()
        scheduleRelayRefresh()
        Task { await reconcileNotifications() }

        let activeChanged = (previousActiveID != activeServerID)
        if activeChanged || activeConnectionChanged || (!wasConfigured && isConfigured) {
            hasLiveDashboards = false
            if !isConfigured {
                dashboards = []
                datasources = []
                dashboardsUpdatedAt = nil
                alertsSnapshot = AlertsSnapshot(activeAlerts: [], rules: [])
            } else {
                if activeChanged || activeConnectionChanged {
                    alertsSnapshot = activeServerID.flatMap { alertsByServer[$0] } ?? AlertsSnapshot(activeAlerts: [], rules: [])
                    if let sid = activeServerID {
                        if !activeConnectionChanged,
                           let cached = serverCatalogCache[sid],
                           cached.connectionFingerprint == connectionFingerprint(for: sid)
                        {
                            dashboards = cached.dashboards
                            datasources = cached.datasources
                            dashboardsUpdatedAt = cached.updatedAt
                        } else {
                            dashboards = []
                            datasources = []
                            dashboardsUpdatedAt = nil
                            if !activeConnectionChanged {
                                scheduleCacheHydration(for: sid)
                            }
                        }
                    }
                }
                refreshNonce += 1
                Task { await refreshAll() }
            }
        }
    }

    func customHeaders(for serverID: UUID) -> [CustomHTTPHeader] {
        store.loadCustomHeaders(for: serverID)
    }

    func updateDisplayPreferences(_ prefs: DisplayPreferences) {
        displayPrefs = prefs
        store.saveDisplayPreferences(prefs)
    }

    // MARK: - Local Layout Persistence

    private func persistLocalLayout(immediate: Bool = false) {
        let snapshot = localLayout
        let storeRef = store
        layoutSaveTask?.cancel()
        if immediate {
            layoutSaveTask = nil
            storeRef.saveLocalLayoutPreferences(snapshot)
            return
        }
        layoutSaveTask = Task {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            await Task.detached(priority: .utility) {
                storeRef.saveLocalLayoutPreferences(snapshot)
            }.value
        }
    }

    func dashboardLayoutKey(for dashboardUID: String, serverID: UUID? = nil) -> String {
        LocalLayoutPreferences.makeDashboardKey(serverID: serverID ?? activeServerID, dashboardUID: dashboardUID)
    }

    // MARK: - Two-Tier Dashboard & Catalog Cache (L1 RAM + L2 Background Encrypted Disk)

    func connectionRevision(for serverID: UUID?) -> Int {
        let targetID = serverID ?? activeServerID
        let serverRev = targetID.flatMap { serverConnectionRevisions[$0] } ?? 0
        return max(globalConnectionRevision, serverRev)
    }

    func connectionFingerprint(for serverID: UUID?) -> String? {
        let targetID = serverID ?? activeServerID
        guard let targetID else { return nil }
        return servers.first(where: { $0.id == targetID })?.connectionFingerprint
    }

    private func nextCacheSequence() -> UInt64 {
        cacheSequence &+= 1
        return cacheSequence
    }

    private func bumpConnectionRevision(for serverID: UUID?) {
        connectionRevisionCounter += 1
        if let serverID {
            serverConnectionRevisions[serverID] = connectionRevisionCounter
        } else {
            globalConnectionRevision = connectionRevisionCounter
            serverConnectionRevisions.removeAll()
        }
    }

    private func canUseCacheForServer(_ serverID: UUID?) -> Bool {
        guard let serverID else { return true }
        if serverID == activeServerID, let active = activeServer, !active.isDemo, !hasToken {
            return false
        }
        return true
    }

    func cachedDashboard(for dashboardUID: String, serverID: UUID? = nil) -> CachedDashboardState? {
        let targetServerID = serverID ?? activeServerID
        guard canUseCacheForServer(targetServerID) else { return nil }
        let key = dashboardLayoutKey(for: dashboardUID, serverID: targetServerID)
        guard let hit = dashboardCache[key] else { return nil }
        if let expected = connectionFingerprint(for: targetServerID),
           let stored = hit.connectionFingerprint,
           stored != expected
        {
            return nil
        }
        return hit
    }

    /// Reads a cached dashboard snapshot from L1 RAM first, falling back to L2 disk off `@MainActor`.
    /// Checks the connection revision again after awaiting so a disk read that completes across an
    /// invalidation, server edit, or sign-out can never repopulate RAM.
    func loadCachedDashboard(for dashboardUID: String, serverID: UUID? = nil) async -> CachedDashboardState? {
        let targetServerID = serverID ?? activeServerID
        guard canUseCacheForServer(targetServerID) else { return nil }
        if let hit = cachedDashboard(for: dashboardUID, serverID: targetServerID) {
            return hit
        }
        guard targetServerID != ServerProfile.demoServerID else { return nil }
        let revisionBefore = connectionRevision(for: targetServerID)
        let expectedFingerprint = connectionFingerprint(for: targetServerID)
        let storeRef = cacheStore
        let diskHit = await storeRef.loadDashboard(
            uid: dashboardUID,
            serverID: targetServerID,
            expectedFingerprint: expectedFingerprint
        )
        guard let diskHit else { return nil }
        // Reject if cache was invalidated or credentials became unverified while awaiting disk I/O.
        guard connectionRevision(for: targetServerID) == revisionBefore,
              canUseCacheForServer(targetServerID)
        else {
            return nil
        }
        // Promote disk hit into L1 without clobbering a fresher snapshot that arrived meanwhile.
        if let existing = cachedDashboard(for: dashboardUID, serverID: targetServerID),
           existing.updatedAt >= diskHit.updatedAt
        {
            return existing
        }
        storeInMemoryDashboardCache(diskHit)
        return diskHit
    }

    func cacheDashboard(_ snapshot: CachedDashboardState, expectedRevision: Int? = nil) {
        let targetServerID = snapshot.serverID ?? activeServerID
        if let expectedRevision, connectionRevision(for: targetServerID) != expectedRevision {
            return
        }
        var stamped = snapshot
        if stamped.connectionFingerprint == nil {
            stamped.connectionFingerprint = connectionFingerprint(for: targetServerID)
        }
        storeInMemoryDashboardCache(stamped)
        guard stamped.serverID != ServerProfile.demoServerID else { return }
        let seq = nextCacheSequence()
        let storeRef = cacheStore
        let payload = stamped
        Task.detached(priority: .utility) {
            await storeRef.saveDashboard(payload, sequence: seq)
        }
    }

    private func storeInMemoryDashboardCache(_ snapshot: CachedDashboardState) {
        let key = dashboardLayoutKey(for: snapshot.dashboardUID, serverID: snapshot.serverID)
        dashboardCache[key] = snapshot
        dashboardCacheOrder.removeAll { $0 == key }
        dashboardCacheOrder.append(key)
        while dashboardCacheOrder.count > Self.maxCachedDashboards {
            let evicted = dashboardCacheOrder.removeFirst()
            dashboardCache.removeValue(forKey: evicted)
        }
    }

    private func cacheServerCatalog(
        serverID: UUID,
        dashboards: [DashboardSummary],
        datasources: [DatasourceInfo],
        updatedAt: Date = Date()
    ) {
        let revision = connectionRevision(for: serverID)
        liveCatalogRevisionByServer[serverID] = revision
        let catalog = CachedServerCatalog(
            serverID: serverID,
            dashboards: dashboards,
            datasources: datasources,
            updatedAt: updatedAt,
            connectionFingerprint: connectionFingerprint(for: serverID)
        )
        serverCatalogCache[serverID] = catalog
        guard serverID != ServerProfile.demoServerID else { return }
        let seq = nextCacheSequence()
        let storeRef = cacheStore
        Task.detached(priority: .utility) {
            await storeRef.saveCatalog(catalog, sequence: seq)
        }
    }

    /// Warms the dashboard list and most recent dashboard snapshots for `serverID` from disk on a
    /// background thread so launch and server switches render immediately with zero main-thread I/O.
    func scheduleCacheHydration(for serverID: UUID) {
        guard serverID != ServerProfile.demoServerID else { return }
        guard canUseCacheForServer(serverID) else { return }
        let revisionBefore = connectionRevision(for: serverID)
        guard liveCatalogRevisionByServer[serverID] != revisionBefore else { return }
        let expectedFingerprint = connectionFingerprint(for: serverID)

        cacheHydrationTask?.cancel()
        let storeRef = cacheStore
        let maxRecent = Self.maxCachedDashboards
        cacheHydrationTask = Task { [weak self] in
            async let diskCatalog = storeRef.loadCatalog(for: serverID, expectedFingerprint: expectedFingerprint)
            async let diskDashboards = storeRef.loadRecentDashboards(
                for: serverID,
                limit: maxRecent,
                expectedFingerprint: expectedFingerprint
            )
            let (catalog, recent) = await (diskCatalog, diskDashboards)
            guard !Task.isCancelled, let self else { return }
            // Drop results if the server was invalidated, removed, or lost credentials in flight.
            guard self.connectionRevision(for: serverID) == revisionBefore,
                  self.canUseCacheForServer(serverID)
            else { return }

            if let catalog, self.liveCatalogRevisionByServer[serverID] != revisionBefore {
                if self.serverCatalogCache[serverID] == nil {
                    self.serverCatalogCache[serverID] = catalog
                }
                if self.activeServerID == serverID,
                   self.hasToken,
                   !self.hasLiveDashboards,
                   self.dashboards.isEmpty
                {
                    self.dashboards = catalog.dashboards
                    self.datasources = catalog.datasources
                    self.dashboardsUpdatedAt = catalog.updatedAt
                    self.cachedPrometheusUIDsByServer[serverID] = catalog.datasources
                        .filter { $0.type == "prometheus" }
                        .map(\.uid)
                }
            }

            // Insert oldest-first so the most recently used snapshot ends up at the MRU tail.
            for snapshot in recent.reversed() {
                let key = self.dashboardLayoutKey(for: snapshot.dashboardUID, serverID: snapshot.serverID)
                if let existing = self.dashboardCache[key], existing.updatedAt >= snapshot.updatedAt {
                    continue
                }
                self.storeInMemoryDashboardCache(snapshot)
            }
        }
    }

    func clearDashboardCache(for serverID: UUID? = nil) {
        bumpConnectionRevision(for: serverID)
        if let serverID {
            let removedKeys = Set(dashboardCache.compactMap { $0.value.serverID == serverID ? $0.key : nil })
            for key in removedKeys {
                dashboardCache.removeValue(forKey: key)
            }
            dashboardCacheOrder.removeAll { removedKeys.contains($0) }
            serverCatalogCache.removeValue(forKey: serverID)
            liveCatalogRevisionByServer.removeValue(forKey: serverID)
        } else {
            dashboardCache.removeAll()
            dashboardCacheOrder.removeAll()
            serverCatalogCache.removeAll()
            liveCatalogRevisionByServer.removeAll()
        }
        let seq = nextCacheSequence()
        let storeRef = cacheStore
        Task.detached(priority: .utility) {
            await storeRef.clear(for: serverID, sequence: seq)
        }
    }

    private func pruneDashboardCache(keepingServerIDs validServerIDs: Set<UUID>) {
        let removedServerIDs = Set(
            dashboardCache.values.compactMap(\.serverID)
                + Array(serverCatalogCache.keys)
                + Array(liveCatalogRevisionByServer.keys)
        ).subtracting(validServerIDs)
        for removedID in removedServerIDs {
            bumpConnectionRevision(for: removedID)
        }
        let removedKeys = Set(dashboardCache.compactMap { key, snapshot in
            if let sid = snapshot.serverID, !validServerIDs.contains(sid) { return key }
            return nil
        })
        for key in removedKeys {
            dashboardCache.removeValue(forKey: key)
        }
        dashboardCacheOrder.removeAll { removedKeys.contains($0) }
        serverCatalogCache = serverCatalogCache.filter { validServerIDs.contains($0.key) }
        liveCatalogRevisionByServer = liveCatalogRevisionByServer.filter { validServerIDs.contains($0.key) }
        let seq = nextCacheSequence()
        let storeRef = cacheStore
        Task.detached(priority: .utility) {
            await storeRef.prune(keepingServerIDs: validServerIDs, sequence: seq)
        }
    }

    func dashboardLayout(for dashboardUID: String, serverID: UUID? = nil) -> DashboardLayoutState {
        localLayout.dashboards[dashboardLayoutKey(for: dashboardUID, serverID: serverID)] ?? DashboardLayoutState()
    }

    func tableLayout(dashboardUID: String, panelID: Int, serverID: UUID? = nil) -> TablePanelLayout {
        dashboardLayout(for: dashboardUID, serverID: serverID).tableLayouts[panelID] ?? TablePanelLayout()
    }

    private func mutateDashboardLayout(
        for dashboardUID: String,
        serverID: UUID? = nil,
        _ mutate: (inout DashboardLayoutState) -> Void
    ) {
        let key = dashboardLayoutKey(for: dashboardUID, serverID: serverID)
        var state = localLayout.dashboards[key] ?? DashboardLayoutState()
        mutate(&state)
        state.tableLayouts = state.tableLayouts.filter { !$0.value.isDefault }
        if state.isDefault {
            localLayout.dashboards.removeValue(forKey: key)
        } else {
            localLayout.dashboards[key] = state
        }
        persistLocalLayout()
    }

    func updateTableLayout(
        dashboardUID: String,
        panelID: Int,
        serverID: UUID? = nil,
        _ mutate: (inout TablePanelLayout) -> Void
    ) {
        mutateDashboardLayout(for: dashboardUID, serverID: serverID) { dash in
            var table = dash.tableLayouts[panelID] ?? TablePanelLayout()
            mutate(&table)
            if table.isDefault {
                dash.tableLayouts.removeValue(forKey: panelID)
            } else {
                dash.tableLayouts[panelID] = table
            }
        }
    }

    func resetTableLayout(dashboardUID: String, panelID: Int, serverID: UUID? = nil) {
        mutateDashboardLayout(for: dashboardUID, serverID: serverID) { dash in
            dash.tableLayouts.removeValue(forKey: panelID)
        }
    }

    func toggleSectionCollapsed(dashboardUID: String, sectionTitle: String, serverID: UUID? = nil) {
        mutateDashboardLayout(for: dashboardUID, serverID: serverID) { dash in
            if dash.collapsedSections.contains(sectionTitle) {
                dash.collapsedSections.remove(sectionTitle)
            } else {
                dash.collapsedSections.insert(sectionTitle)
            }
        }
    }

    func setDashboardTimeRange(dashboardUID: String, timeRange: TimeRangePreset, serverID: UUID? = nil) {
        mutateDashboardLayout(for: dashboardUID, serverID: serverID) { dash in
            dash.timeRange = timeRange
        }
    }

    func togglePanelFullWidth(dashboardUID: String, panelID: Int, serverID: UUID? = nil) {
        mutateDashboardLayout(for: dashboardUID, serverID: serverID) { dash in
            if dash.fullWidthPanelIDs.contains(panelID) {
                dash.fullWidthPanelIDs.remove(panelID)
            } else {
                dash.fullWidthPanelIDs.insert(panelID)
            }
        }
    }

    func setPanelHeight(dashboardUID: String, panelID: Int, height: Double?, serverID: UUID? = nil) {
        mutateDashboardLayout(for: dashboardUID, serverID: serverID) { dash in
            if let height {
                dash.panelHeights[panelID] = DashboardLayoutState.clampPanelHeight(height)
            } else {
                dash.panelHeights.removeValue(forKey: panelID)
            }
        }
    }

    func setDashboardSidebarWidth(_ width: Double?) {
        localLayout.dashboardSidebarWidth = width.map(LocalLayoutPreferences.clampSidebarWidth)
        persistLocalLayout()
    }

    func setLogsInspectorWidth(_ width: Double?) {
        localLayout.logsInspectorWidth = width.map(LocalLayoutPreferences.clampLogsInspectorWidth)
        persistLocalLayout()
    }

    func setLogsLiveTailEnabled(_ enabled: Bool) {
        guard localLayout.logsLiveTailEnabled != enabled else { return }
        localLayout.logsLiveTailEnabled = enabled
        persistLocalLayout(immediate: true)
    }

    func lastSelectedDashboardUID(for serverID: UUID? = nil) -> String? {
        let key = (serverID ?? activeServerID)?.uuidString ?? "default"
        return localLayout.lastDashboardUIDByServer[key]
    }

    func setLastSelectedDashboardUID(_ uid: String?, for serverID: UUID? = nil) {
        let key = (serverID ?? activeServerID)?.uuidString ?? "default"
        if let uid, !uid.isEmpty {
            guard localLayout.lastDashboardUIDByServer[key] != uid else { return }
            localLayout.lastDashboardUIDByServer[key] = uid
        } else {
            guard localLayout.lastDashboardUIDByServer[key] != nil else { return }
            localLayout.lastDashboardUIDByServer.removeValue(forKey: key)
        }
        persistLocalLayout()
    }

    func hasCustomizedDashboardLayout(for dashboardUID: String, serverID: UUID? = nil) -> Bool {
        dashboardLayout(for: dashboardUID, serverID: serverID).hasVisualCustomizations
    }

    func resetDashboardLayout(for dashboardUID: String, serverID: UUID? = nil) {
        let key = dashboardLayoutKey(for: dashboardUID, serverID: serverID)
        var state = localLayout.dashboards[key] ?? DashboardLayoutState()
        state.collapsedSections.removeAll()
        state.fullWidthPanelIDs.removeAll()
        state.panelHeights.removeAll()
        state.tableLayouts.removeAll()
        if state.isDefault {
            localLayout.dashboards.removeValue(forKey: key)
        } else {
            localLayout.dashboards[key] = state
        }
        persistLocalLayout()
    }

    func resetAllLocalLayouts() {
        localLayout.dashboardSidebarWidth = nil
        localLayout.logsInspectorWidth = nil
        for key in Array(localLayout.dashboards.keys) {
            var state = localLayout.dashboards[key] ?? DashboardLayoutState()
            state.collapsedSections.removeAll()
            state.fullWidthPanelIDs.removeAll()
            state.panelHeights.removeAll()
            state.tableLayouts.removeAll()
            if state.isDefault {
                localLayout.dashboards.removeValue(forKey: key)
            } else {
                localLayout.dashboards[key] = state
            }
        }
        persistLocalLayout()
    }

    func makeClient(for serverID: UUID? = nil) throws -> GrafanaClient {
        let targetID = serverID ?? activeServerID
        if let targetID, let profile = servers.first(where: { $0.id == targetID }) {
            return try GrafanaClient.fromProfile(profile, store: store)
        }
        return try GrafanaClient.fromStore(store, serverID: targetID)
    }

    func makeClientAsync(for serverID: UUID? = nil) async throws -> GrafanaClient {
        let targetID = serverID ?? activeServerID
        let profile = targetID.flatMap { id in servers.first(where: { $0.id == id }) }
        let storeRef = store
        return try await Task.detached(priority: .userInitiated) {
            if let profile {
                return try GrafanaClient.fromProfile(profile, store: storeRef)
            }
            return try GrafanaClient.fromStore(storeRef, serverID: targetID)
        }.value
    }

    func serverName(for serverID: UUID?) -> String? {
        guard let serverID else { return activeServer?.displayName }
        return servers.first(where: { $0.id == serverID })?.displayName
    }

    // MARK: - Server Management

    func activateDemoServer() async {
        if let active = activeServer, !active.isDemo {
            previousRealServerIDBeforeDemo = active.id
        }
        let demoProfile = ServerProfile.makeDemoProfile()
        store.upsertServer(demoProfile, token: nil, customHeaders: [], makeActive: true)
        servers = store.loadServers()
        pinnedPanels = store.loadPinnedPanels()
        pinnedDashboards = store.loadPinnedDashboards()
        validateSelectedTab()

        // Seed Orbit Cloud · Production as a default favorite on first activation
        if store.loadFavorites(for: demoProfile.id).isEmpty {
            _ = store.toggleFavorite(uid: DemoDataProvider.productionDashboardUID, for: demoProfile.id)
        }

        if activeServerID != demoProfile.id {
            stopRotation()
            activeDashboardUID = nil
            pendingDashboardUID = nil
        }

        activeServerID = demoProfile.id
        hasToken = true
        favorites = store.loadFavorites(for: demoProfile.id)
        selectedTab = .dashboards
        lastError = nil

        let client = GrafanaClient.demo()
        let dashes = (try? await client.listDashboards()) ?? DemoDataProvider.dashboards
        let sources = (try? await client.listDatasources()) ?? DemoDataProvider.datasources
        let snapshot = await client.fetchAlertsSnapshot()

        dashboards = dashes.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
        refreshPinnedDashboardMetadata(for: demoProfile.id, dashboards: dashboards)
        datasources = sources
        hasLiveDashboards = true
        dashboardsUpdatedAt = Date()
        alertsByServer[demoProfile.id] = snapshot
        alertsSnapshot = snapshot
        refreshNonce += 1
        reloadWidgets()
    }

    func exitDemoMode() async {
        let wasDemoActive = isDemoActive
        store.removeServer(id: ServerProfile.demoServerID)
        alertsByServer.removeValue(forKey: ServerProfile.demoServerID)
        cachedPrometheusUIDsByServer.removeValue(forKey: ServerProfile.demoServerID)
        lastAlertsRefreshByServer.removeValue(forKey: ServerProfile.demoServerID)
        clearDashboardCache(for: ServerProfile.demoServerID)
        activeAlertsTask?.cancel()
        activeAlertsTask = nil
        alertsRefreshGeneration += 1
        isLoadingAlerts = false
        servers = store.loadServers()
        pinnedPanels = store.loadPinnedPanels()
        pinnedDashboards = store.loadPinnedDashboards()
        notificationPrefs = store.loadNotificationPreferences()
        validateSelectedTab()

        guard !realServers.isEmpty else {
            signOut(disableICloudSync: false)
            await reconcileNotifications()
            return
        }

        await reconcileNotifications()

        if wasDemoActive {
            let targetID = previousRealServerIDBeforeDemo.flatMap { prevID in
                realServers.first(where: { $0.id == prevID })?.id
            } ?? realServers.first!.id
            previousRealServerIDBeforeDemo = nil
            await switchServer(to: targetID)
        } else {
            reloadWidgets()
        }
    }

    func connect(
        baseURL: String,
        token: String,
        name: String = "",
        color: ServerBadgeColor = .blue,
        authMethod: ServerAuthMethod = .bearerToken,
        username: String? = nil,
        customHeaders: [CustomHTTPHeader] = [],
        allowInvalidTLS: Bool = false
    ) async throws -> (dashboards: Int, datasources: Int) {
        // Always a server of its own: reusing the active id would point a profile that came
        // through iCloud, and the token another device keeps for it, at a different server.
        let result = try await connectServer(
            id: nil,
            name: name,
            baseURL: baseURL,
            token: token,
            authMethod: authMethod,
            username: username,
            customHeaders: customHeaders,
            allowInvalidTLS: allowInvalidTLS,
            alertsEnabled: activeServer?.alertsEnabled ?? true,
            color: color,
            makeActive: true
        )
        return (result.dashboards, result.datasources)
    }

    func connectServer(
        id: UUID? = nil,
        name: String,
        baseURL: String,
        token: String?,
        authMethod: ServerAuthMethod = .bearerToken,
        username: String? = nil,
        customHeaders: [CustomHTTPHeader] = [],
        allowInvalidTLS: Bool = false,
        alertsEnabled: Bool = true,
        color: ServerBadgeColor = .blue,
        iconName: String? = nil,
        customIconData: Data? = nil,
        makeActive: Bool = true,
        mayAdd: (() -> Bool)? = nil,
        insertOnly: Bool = false
    ) async throws -> (profile: ServerProfile, dashboards: Int, datasources: Int) {
        let targetID = id ?? UUID()
        let trimmedUser = username?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanedHeaders = customHeaders.filter(\.isValid).map {
            CustomHTTPHeader(id: $0.id, name: $0.trimmedName, value: $0.trimmedValue)
        }
        let candidate = ServerProfile(
            id: targetID,
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            baseURL: baseURL,
            alertsEnabled: alertsEnabled,
            color: color,
            iconName: iconName,
            customIconData: customIconData,
            authMethod: authMethod,
            username: authMethod == .basicAuth ? trimmedUser : nil,
            allowInvalidTLS: allowInvalidTLS,
            isDemo: false
        )
        guard let url = candidate.normalizedBaseURL else {
            throw GrafanaError.invalidURL
        }

        let cleanSecret: String?
        let auth: GrafanaAuth
        switch authMethod {
        case .anonymous:
            cleanSecret = nil
            auth = .anonymous
        case .bearerToken:
            let resolved: String
            if let token, !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                resolved = token.trimmingCharacters(in: .whitespacesAndNewlines)
            } else if !insertOnly, let existingID = id, let storedToken = store.loadToken(for: existingID), !storedToken.isEmpty {
                resolved = storedToken
            } else {
                throw GrafanaError.missingCredentials
            }
            cleanSecret = resolved
            auth = .bearer(resolved)
        case .basicAuth:
            let resolved: String
            if let token, !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                resolved = token.trimmingCharacters(in: .whitespacesAndNewlines)
            } else if !insertOnly, let existingID = id, let storedToken = store.loadToken(for: existingID), !storedToken.isEmpty {
                resolved = storedToken
            } else {
                throw GrafanaError.missingCredentials
            }
            guard let user = trimmedUser, !user.isEmpty else {
                throw GrafanaError.missingCredentials
            }
            cleanSecret = resolved
            auth = .basic(username: user, password: resolved)
        }

        let client = GrafanaClient(
            baseURL: url,
            auth: auth,
            customHeaders: cleanedHeaders,
            allowInvalidTLS: allowInvalidTLS
        )
        async let fetchedDashboards = client.listDashboards()
        async let fetchedDatasources = client.listDatasources()
        let (dashes, sources) = try await (fetchedDashboards, fetchedDatasources)

        let savedProfile = ServerProfile(
            id: targetID,
            name: candidate.name.isEmpty ? (url.host ?? "Grafana") : candidate.name,
            baseURL: url.absoluteString,
            defaultLokiUID: sources.first(where: { $0.type == "loki" })?.uid,
            alertsEnabled: alertsEnabled,
            color: color,
            iconName: iconName,
            customIconData: customIconData,
            authMethod: authMethod,
            username: authMethod == .basicAuth ? trimmedUser : nil,
            allowInvalidTLS: allowInvalidTLS,
            isDemo: false
        )
        // A server from iCloud may have taken the free place while Grafana was being asked.
        if let mayAdd, !servers.contains(where: { $0.id == targetID }), !mayAdd() {
            throw ServerLimitError.freeLimitReached
        }
        // Adding a server sent from another device never writes over one with the same id, such
        // as one iCloud brought in while Grafana was being asked.
        if insertOnly, store.loadServers().contains(where: { $0.id == targetID }) {
            reloadFromStore()
            throw ServerSignInError.serverChanged
        }
        // A sign-in that was given up on (a deadline, a closed form) saves nothing.
        try Task.checkCancellation()
        store.upsertServer(savedProfile, token: cleanSecret, customHeaders: cleanedHeaders, makeActive: makeActive)
        verifiedCredentialServerIDs.insert(savedProfile.id)
        clearDashboardCache(for: savedProfile.id)
        // Connecting a real server cleanly exits temporary Demo Mode so Demo never lingers in the server list
        if hasDemoServer {
            store.removeServer(id: ServerProfile.demoServerID)
            alertsByServer.removeValue(forKey: ServerProfile.demoServerID)
            cachedPrometheusUIDsByServer.removeValue(forKey: ServerProfile.demoServerID)
            lastAlertsRefreshByServer.removeValue(forKey: ServerProfile.demoServerID)
            previousRealServerIDBeforeDemo = nil
            Task { await reconcileNotifications() }
        }
        syncEngine.recordServerUpsert(savedProfile)
        if isICloudSyncEnabled { lastICloudSyncDate = Date() }
        servers = store.loadServers()
        pinnedPanels = store.loadPinnedPanels()
        pinnedDashboards = store.loadPinnedDashboards()
        notificationPrefs = store.loadNotificationPreferences()
        validateSelectedTab()
        // A renamed server shows its new name above relay pushes.
        scheduleRelayRefresh()

        let shouldActivate = makeActive || activeServerID == nil || activeServerID == savedProfile.id
        if shouldActivate {
            if activeServerID != savedProfile.id {
                stopRotation()
                activeDashboardUID = nil
                pendingDashboardUID = nil
            }
            activeServerID = savedProfile.id
            hasToken = true
            favorites = store.loadFavorites(for: savedProfile.id)
            dashboards = dashes.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
            refreshPinnedDashboardMetadata(for: savedProfile.id, dashboards: dashboards)
            datasources = sources
            hasLiveDashboards = true
            let now = Date()
            dashboardsUpdatedAt = now
            cacheServerCatalog(serverID: savedProfile.id, dashboards: dashboards, datasources: sources, updatedAt: now)
            lastError = nil
            refreshNonce += 1
        } else {
            refreshPinnedDashboardMetadata(for: savedProfile.id, dashboards: dashes)
        }
        reloadWidgets()

        cachedPrometheusUIDsByServer[savedProfile.id] = sources
            .filter { $0.type == "prometheus" }
            .map(\.uid)
        scheduleAlertsRefresh(announceNew: false, force: true)

        return (savedProfile, dashes.count, sources.count)
    }

    /// Signs in to a server that came through iCloud without its token or password, at the
    /// address the form showed (`target`), never at one iCloud brought in while it was open. Only
    /// the credentials are saved, on this device: the profile stays as iCloud has it, so a newer
    /// change from another device is never published over. A token or header is only written
    /// when this device's copy is still the one the form started from (`startedFrom`), so a newer
    /// one from another device stays.
    func signInToSyncedServer(
        target: SignInTarget,
        startedFrom: StoredCredentials,
        secret: String,
        username: String?,
        customHeaders: [CustomHTTPHeader],
        activate: Bool = true
    ) async throws {
        let id = target.id
        guard let profile = store.loadServers().first(where: { $0.id == id }), SignInTarget(profile) == target else {
            reloadFromStore()
            throw ServerSignInError.serverChanged
        }
        guard let url = target.normalizedBaseURL else { throw GrafanaError.invalidURL }
        let cleanSecret = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        let profileUser = target.username?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let typedUser = username?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let auth: GrafanaAuth
        switch target.authMethod {
        case .anonymous:
            auth = .anonymous
        case .bearerToken:
            guard !cleanSecret.isEmpty else { throw GrafanaError.missingCredentials }
            auth = .bearer(cleanSecret)
        case .basicAuth:
            let user = profileUser.isEmpty ? typedUser : profileUser
            guard !cleanSecret.isEmpty, !user.isEmpty else { throw GrafanaError.missingCredentials }
            #if os(tvOS)
            // Adding the username would publish the whole profile from here; that's done on an
            // iPhone or Mac.
            guard !profileUser.isEmpty else { throw GrafanaError.missingCredentials }
            #endif
            auth = .basic(username: user, password: cleanSecret)
        }
        let headers = customHeaders.filter(\.isValid).map {
            CustomHTTPHeader(id: $0.id, name: $0.trimmedName, value: $0.trimmedValue)
        }

        let client = GrafanaClient(
            baseURL: url,
            auth: auth,
            customHeaders: headers,
            allowInvalidTLS: target.allowInvalidTLS
        )
        async let fetchedDashboards = client.listDashboards()
        async let fetchedDatasources = client.listDatasources()
        let (dashes, sources) = try await (fetchedDashboards, fetchedDatasources)

        // iCloud may have changed or removed the server while this sign-in was on its way.
        guard var current = store.loadServers().first(where: { $0.id == id }), SignInTarget(current) == target else {
            reloadFromStore()
            throw ServerSignInError.serverChanged
        }

        if target.authMethod == .basicAuth, profileUser.isEmpty {
            // Adding the missing username publishes the profile, as an edit in Settings does, so
            // take in what iCloud has first: a change made elsewhere isn't published over.
            await syncICloudNow()
            guard var latest = store.loadServers().first(where: { $0.id == id }), SignInTarget(latest) == target else {
                reloadFromStore()
                throw ServerSignInError.serverChanged
            }
            latest.username = typedUser
            updateServerMetadata(latest)
            current = latest
        }

        // A sign-in that was given up on (a deadline, a closed form) saves nothing.
        try Task.checkCancellation()
        let now = storedCredentials(for: id)
        if target.authMethod != .anonymous, now.token == startedFrom.token, now.token != cleanSecret {
            store.saveToken(cleanSecret, for: id)
        }
        // Headers are written only when they were changed in the form: saving none would delete
        // the ones that came along on every device, and saving the ones the form started with
        // could put back a value another device has since replaced.
        let typedHeaders = headers.map { StoredCredentials.Header(name: $0.name, value: $0.value) }
        if !headers.isEmpty, typedHeaders != startedFrom.headers, now.headers == startedFrom.headers {
            store.saveCustomHeaders(headers, for: id)
        }
        // New credentials or proxy headers invalidate any cached snapshots under this server ID.
        clearDashboardCache(for: id)
        if store.hasCredentials(for: current) {
            verifiedCredentialServerIDs.insert(id)
        }

        cachedPrometheusUIDsByServer[id] = sources.filter { $0.type == "prometheus" }.map(\.uid)
        if activeServerID == id {
            hasToken = store.hasCredentials(for: current)
            dashboards = dashes.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
            refreshPinnedDashboardMetadata(for: id, dashboards: dashboards)
            datasources = sources
            hasLiveDashboards = true
            let now = Date()
            dashboardsUpdatedAt = now
            cacheServerCatalog(serverID: id, dashboards: dashboards, datasources: sources, updatedAt: now)
            lastError = nil
            refreshNonce += 1
            reloadWidgets()
            scheduleAlertsRefresh(announceNew: false, force: true)
        } else if activate {
            await switchServer(to: id)
        } else {
            scheduleAlertsRefresh(announceNew: false, force: true)
        }
    }

    /// The token and proxy headers this device has stored for a server right now.
    func storedCredentials(for serverID: UUID) -> StoredCredentials {
        StoredCredentials(
            token: store.loadToken(for: serverID),
            headers: store.loadCustomHeaders(for: serverID).map {
                StoredCredentials.Header(name: $0.trimmedName, value: $0.trimmedValue)
            }
        )
    }

    private struct PendingServerSwitch {
        let target: ServerProfile
        let removingDemo: Bool
    }

    func selectServerAndTab(serverID: UUID, tab: AppTab) {
        selectedTab = tab
        guard let pending = beginServerSwitch(to: serverID, pendingDashboardUID: nil) else { return }
        Task {
            await finishServerSwitch(pending)
        }
    }

    private func beginServerSwitch(to serverID: UUID, pendingDashboardUID: String?) -> PendingServerSwitch? {
        guard let target = servers.first(where: { $0.id == serverID }) else { return nil }
        if activeServerID == serverID {
            if let pendingDashboardUID {
                self.pendingDashboardUID = pendingDashboardUID
            }
            return nil
        }

        // Immediately cancel any in-flight fetches or alert polls from the previous server
        // so slow servers never keep hogging sockets or delaying the new server.
        activeRefreshTask?.cancel()
        activeRefreshTask = nil
        activeAlertsTask?.cancel()
        activeAlertsTask = nil
        isLoadingDashboards = false
        isLoadingAlerts = false

        stopRotation()
        let removingDemo = !target.isDemo && hasDemoServer
        if removingDemo {
            servers.removeAll { $0.id == ServerProfile.demoServerID }
            alertsByServer.removeValue(forKey: ServerProfile.demoServerID)
            cachedPrometheusUIDsByServer.removeValue(forKey: ServerProfile.demoServerID)
            lastAlertsRefreshByServer.removeValue(forKey: ServerProfile.demoServerID)
            previousRealServerIDBeforeDemo = nil
        }

        activeServerID = serverID
        let credentialsAlreadyVerified = target.isDemo
            || target.authMethod == .anonymous
            || verifiedCredentialServerIDs.contains(serverID)
        hasToken = credentialsAlreadyVerified
        favorites = store.loadFavorites(for: serverID)
        hasLiveDashboards = false
        if credentialsAlreadyVerified,
           let cachedCatalog = serverCatalogCache[serverID],
           cachedCatalog.connectionFingerprint == target.connectionFingerprint
        {
            dashboards = cachedCatalog.dashboards
            datasources = cachedCatalog.datasources
            dashboardsUpdatedAt = cachedCatalog.updatedAt
        } else {
            dashboards = []
            datasources = []
            dashboardsUpdatedAt = nil
            if credentialsAlreadyVerified, !target.isDemo {
                scheduleCacheHydration(for: serverID)
            }
        }
        activeDashboardUID = nil
        self.pendingDashboardUID = pendingDashboardUID
        lastError = nil
        alertsSnapshot = alertsByServer[serverID] ?? AlertsSnapshot(activeAlerts: [], rules: [])
        refreshNonce += 1

        return PendingServerSwitch(target: target, removingDemo: removingDemo)
    }

    private func finishServerSwitch(_ pending: PendingServerSwitch) async {
        let serverID = pending.target.id
        let target = pending.target
        let removingDemo = pending.removingDemo
        let storeRef = store
        let needsCredentialCheck = !target.isDemo && target.authMethod != .anonymous
        let verifiedCredentials = await Task.detached(priority: .userInitiated) { () -> Bool in
            if removingDemo {
                storeRef.removeServer(id: ServerProfile.demoServerID)
            }
            storeRef.setActiveServer(id: serverID)
            return needsCredentialCheck ? storeRef.hasCredentials(for: target) : true
        }.value

        guard activeServerID == serverID else { return }
        if verifiedCredentials {
            verifiedCredentialServerIDs.insert(serverID)
        } else {
            verifiedCredentialServerIDs.remove(serverID)
        }
        hasToken = verifiedCredentials
        if verifiedCredentials && !hasLiveDashboards && dashboards.isEmpty {
            if let cachedCatalog = serverCatalogCache[serverID],
               cachedCatalog.connectionFingerprint == target.connectionFingerprint
            {
                dashboards = cachedCatalog.dashboards
                datasources = cachedCatalog.datasources
                dashboardsUpdatedAt = cachedCatalog.updatedAt
            } else if !target.isDemo {
                scheduleCacheHydration(for: serverID)
            }
        } else if !verifiedCredentials {
            dashboards = []
            datasources = []
            dashboardsUpdatedAt = nil
        }
        if removingDemo {
            notificationPrefs = store.loadNotificationPreferences()
            await reconcileNotifications()
        }
        reloadWidgets()

        await refreshAll()
    }

    func switchServer(to serverID: UUID, pendingDashboardUID: String? = nil) async {
        guard let pending = beginServerSwitch(to: serverID, pendingDashboardUID: pendingDashboardUID) else { return }
        await finishServerSwitch(pending)
    }

    func updateServerMetadata(_ profile: ServerProfile, customHeaders: [CustomHTTPHeader]? = nil) {
        let previous = servers.first(where: { $0.id == profile.id })
        let connectionChanged = previous?.connectionFingerprint != profile.connectionFingerprint || customHeaders != nil
        store.upsertServer(profile, token: nil, customHeaders: customHeaders, makeActive: false)
        syncEngine.recordServerUpsert(profile)
        if isICloudSyncEnabled { lastICloudSyncDate = Date() }
        servers = store.loadServers()
        pinnedPanels = store.loadPinnedPanels()
        pinnedDashboards = store.loadPinnedDashboards()
        notificationPrefs = store.loadNotificationPreferences()
        if connectionChanged {
            clearDashboardCache(for: profile.id)
            if profile.id == activeServerID {
                hasLiveDashboards = false
                dashboards = []
                datasources = []
                dashboardsUpdatedAt = nil
                hasToken = store.hasCredentials(for: profile)
                if hasToken {
                    verifiedCredentialServerIDs.insert(profile.id)
                } else {
                    verifiedCredentialServerIDs.remove(profile.id)
                }
                refreshNonce += 1
                Task { await refreshAll() }
            }
        }
        validateSelectedTab()
        reloadWidgets()
        Task { await reconcileNotifications() }
    }

    func deleteServer(id: UUID) async {
        let wasActive = (activeServerID == id)
        store.removeServer(id: id)
        syncEngine.recordServerRemoval(id: id)
        if isICloudSyncEnabled { lastICloudSyncDate = Date() }
        alertsByServer.removeValue(forKey: id)
        cachedPrometheusUIDsByServer.removeValue(forKey: id)
        lastAlertsRefreshByServer.removeValue(forKey: id)
        verifiedCredentialServerIDs.remove(id)
        clearDashboardCache(for: id)
        if wasActive {
            activeRefreshTask?.cancel()
            activeRefreshTask = nil
        }
        activeAlertsTask?.cancel()
        activeAlertsTask = nil
        alertsRefreshGeneration += 1
        isLoadingAlerts = false
        servers = store.loadServers()
        pinnedPanels = store.loadPinnedPanels()
        pinnedDashboards = store.loadPinnedDashboards()
        notificationPrefs = store.loadNotificationPreferences()
        validateSelectedTab()
        localLayout = store.loadLocalLayoutPreferences()
        // Removing the server removed its webhook URL; this device leaves the webhook.
        scheduleRelayRefresh()

        if servers.isEmpty {
            signOut(disableICloudSync: false)
            await reconcileNotifications()
            return
        }

        await reconcileNotifications()

        if wasActive {
            stopRotation()
            activeServerID = store.loadActiveServerID()
            hasLiveDashboards = false
            if let next = activeServer {
                hasToken = store.hasCredentials(for: next)
                if hasToken {
                    verifiedCredentialServerIDs.insert(next.id)
                } else {
                    verifiedCredentialServerIDs.remove(next.id)
                }
                favorites = store.loadFavorites(for: next.id)
                alertsSnapshot = alertsByServer[next.id] ?? AlertsSnapshot(activeAlerts: [], rules: [])
                if hasToken,
                   let cached = serverCatalogCache[next.id],
                   cached.connectionFingerprint == next.connectionFingerprint
                {
                    dashboards = cached.dashboards
                    datasources = cached.datasources
                    dashboardsUpdatedAt = cached.updatedAt
                } else {
                    dashboards = []
                    datasources = []
                    dashboardsUpdatedAt = nil
                    if hasToken {
                        scheduleCacheHydration(for: next.id)
                    }
                }
            } else {
                hasToken = false
                favorites = []
                alertsSnapshot = AlertsSnapshot(activeAlerts: [], rules: [])
                dashboards = []
                datasources = []
                dashboardsUpdatedAt = nil
            }
            activeDashboardUID = nil
            pendingDashboardUID = nil
            lastError = nil
            refreshNonce += 1
            reloadWidgets()
            await refreshAll()
        } else {
            reloadWidgets()
        }
    }

    func refreshAll() async {
        guard isConfigured, let targetServerID = activeServerID else { return }
        activeRefreshTask?.cancel()
        activeRefreshGeneration += 1
        let generation = activeRefreshGeneration
        let expectedRevision = connectionRevision(for: targetServerID)

        let task = Task { [weak self] in
            guard let self else { return }
            self.isLoadingDashboards = true
            defer {
                if self.activeRefreshGeneration == generation {
                    self.isLoadingDashboards = false
                }
            }
            do {
                let client = try await self.makeClientAsync(for: targetServerID)
                guard !Task.isCancelled,
                      self.activeServerID == targetServerID,
                      self.connectionRevision(for: targetServerID) == expectedRevision
                else { return }

                // Fetch, sort, and derive datasource indices entirely off `@MainActor`.
                let fetched = try await Task.detached(priority: .userInitiated) { () async throws -> (
                    dashboards: [DashboardSummary],
                    datasources: [DatasourceInfo],
                    prometheusUIDs: [String],
                    defaultLokiUID: String?
                ) in
                    async let fetchedDashboards = client.listDashboards()
                    async let fetchedDatasources = client.listDatasources()
                    let (dashes, sources) = try await (fetchedDashboards, fetchedDatasources)
                    let sorted = dashes.sorted {
                        $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending
                    }
                    let promUIDs = sources.filter { $0.type == "prometheus" }.map(\.uid)
                    let lokiUID = sources.first(where: { $0.type == "loki" })?.uid
                    return (sorted, sources, promUIDs, lokiUID)
                }.value

                // Guard against server switch, connection change, or newer refresh while in flight
                guard !Task.isCancelled,
                      self.activeServerID == targetServerID,
                      self.activeRefreshGeneration == generation,
                      self.connectionRevision(for: targetServerID) == expectedRevision
                else { return }

                let now = Date()
                if self.dashboards != fetched.dashboards {
                    self.dashboards = fetched.dashboards
                }
                self.refreshPinnedDashboardMetadata(for: targetServerID, dashboards: self.dashboards)
                if self.datasources != fetched.datasources {
                    self.datasources = fetched.datasources
                }
                self.hasLiveDashboards = true
                self.dashboardsUpdatedAt = now
                self.cacheServerCatalog(
                    serverID: targetServerID,
                    dashboards: fetched.dashboards,
                    datasources: fetched.datasources,
                    updatedAt: now
                )
                self.cachedPrometheusUIDsByServer[targetServerID] = fetched.prometheusUIDs
                if var current = self.activeServer, current.defaultLokiUID == nil,
                   let loki = fetched.defaultLokiUID
                {
                    current.defaultLokiUID = loki
                    let updated = current
                    let storeRef = self.store
                    Task.detached(priority: .utility) {
                        storeRef.upsertServer(updated, makeActive: false)
                    }
                    if let idx = self.servers.firstIndex(where: { $0.id == updated.id }) {
                        self.servers[idx] = updated
                    }
                }
                self.lastError = nil

                // Refresh alerts asynchronously in the background so slow alert endpoints
                // never keep dashboards loading or block user interaction.
                self.scheduleAlertsRefresh(announceNew: false, force: true)
            } catch {
                if !Task.isCancelled,
                   self.activeServerID == targetServerID,
                   self.activeRefreshGeneration == generation
                {
                    #if os(tvOS)
                    self.lastError = TVServerError.message(for: error)
                    #else
                    self.lastError = error.localizedDescription
                    #endif
                }
            }
        }
        activeRefreshTask = task
        await task.value
    }

    func scheduleAlertsRefresh(announceNew: Bool = true, force: Bool = false) {
        Task { [weak self] in
            await self?.refreshAlerts(announceNew: announceNew, force: force)
        }
    }

    func refreshAlerts(announceNew: Bool = true, force: Bool = true) async {
        guard isConfigured, let currentActiveID = activeServerID else { return }

        if !force {
            if activeAlertsTask != nil { return }
            if let last = lastAlertsRefreshByServer[currentActiveID],
               Date().timeIntervalSince(last) < 30
            {
                return
            }
        }

        activeAlertsTask?.cancel()
        alertsRefreshGeneration += 1
        let generation = alertsRefreshGeneration
        #if !os(tvOS)
        let notificationRunID = AlertNotificationManager.shared.beginPoll()
        #endif

        // Poll the active server plus any other servers with alert monitoring enabled
        var targets: [ServerProfile] = []
        var seen: Set<UUID> = []
        if let active = activeServer {
            targets.append(active)
            seen.insert(active.id)
        }
        for server in servers where server.alertsEnabled && !seen.contains(server.id) {
            targets.append(server)
            seen.insert(server.id)
        }

        let storeRef = store
        let knownActivePromUIDs = prometheusDatasources.map(\.uid)
        let cachedPromMap = cachedPrometheusUIDsByServer

        let task = Task { [weak self] in
            guard let self else { return }
            self.isLoadingAlerts = true
            defer {
                if self.alertsRefreshGeneration == generation {
                    self.isLoadingAlerts = false
                    self.activeAlertsTask = nil
                }
            }

            var fetched: [(server: ServerProfile, snapshot: AlertsSnapshot)] = []

            await withTaskGroup(of: (ServerProfile, AlertsSnapshot, [String])?.self) { group in
                for server in targets {
                    group.addTask {
                        guard !Task.isCancelled else { return nil }
                        guard let client = try? GrafanaClient.fromProfile(server, store: storeRef) else {
                            // No sign-in on this device: its alerts go unchecked, which must not
                            // read as all clear.
                            let unchecked = AlertsSnapshot(activeAlerts: [], rules: [])
                                .markingFailed(AlertsSnapshot.needsSignInSource)
                            return (server, unchecked, [])
                        }
                        let promUIDs: [String]
                        var datasourcesFailed = false
                        if server.id == currentActiveID && !knownActivePromUIDs.isEmpty {
                            promUIDs = knownActivePromUIDs
                        } else if let cached = cachedPromMap[server.id] {
                            promUIDs = cached
                        } else {
                            let sources = try? await client.listDatasources(useBackgroundSession: true)
                            datasourcesFailed = sources == nil
                            promUIDs = (sources ?? []).filter { $0.type == "prometheus" }.map(\.uid)
                        }
                        guard !Task.isCancelled else { return nil }
                        var snap = await client.fetchAlertsSnapshot(prometheusUIDs: promUIDs)
                        guard !Task.isCancelled else { return nil }
                        if datasourcesFailed { snap = snap.markingFailed("Prometheus") }
                        return (server, snap, promUIDs)
                    }
                }

                // Stream each server's snapshot to the UI as soon as it arrives so a slow
                // background server (like play.grafana.org) never holds up the active server.
                for await item in group {
                    guard !Task.isCancelled, self.alertsRefreshGeneration == generation else {
                        group.cancelAll()
                        return
                    }
                    guard let (server, fresh, promUIDs) = item else { continue }
                    guard self.servers.contains(where: { $0.id == server.id }) else { continue }
                    // Keep showing what a failed source last reported instead of an empty list.
                    let snap = fresh.carryingForward(from: self.alertsByServer[server.id])
                    if !fresh.failedSources.contains(AlertsSnapshot.needsSignInSource),
                       !(fresh.failedSources.contains("Prometheus") && promUIDs.isEmpty)
                    {
                        self.cachedPrometheusUIDsByServer[server.id] = promUIDs
                    }
                    self.alertsByServer[server.id] = snap
                    self.lastAlertsRefreshByServer[server.id] = Date()
                    if server.id == self.activeServerID {
                        self.alertsSnapshot = snap
                        self.isLoadingAlerts = false
                    }
                    fetched.append((server: server, snapshot: snap))
                }
            }

            guard !Task.isCancelled, self.alertsRefreshGeneration == generation else { return }
            #if !os(tvOS)
            let monitoredEntries = fetched.filter { entry in
                self.servers.first(where: { $0.id == entry.server.id })?.alertsEnabled == true
            }
            if !monitoredEntries.isEmpty {
                await AlertNotificationManager.shared.processServerSnapshots(
                    monitoredEntries, runID: notificationRunID, announceNew: announceNew
                )
            } else {
                await AlertNotificationManager.shared.reconcileMonitoredServers()
            }
            #endif
            self.notificationPrefs = storeRef.loadNotificationPreferences()
        }
        activeAlertsTask = task
        await task.value
    }

    private func monitoredAlertEntries() -> [(server: ServerProfile, snapshot: AlertsSnapshot)] {
        servers.compactMap { server in
            guard server.alertsEnabled, let snap = alertsByServer[server.id] else { return nil }
            return (server: server, snapshot: snap)
        }
    }

    func triggerActiveRefresh() {
        refreshNonce += 1
        Task { await refreshAlerts(announceNew: false) }
    }

    // MARK: - Automatic Dashboard Rotation

    func updateRotationPreferences(_ prefs: RotationPreferences) {
        rotationPrefs = prefs
        store.saveRotationPreferences(prefs)
        if isRotating {
            // A shorter interval shortens the turn that's on; a longer one starts with the next.
            let whole = Duration.seconds(prefs.interval.rawValue)
            if let deadline = rotationDeadline {
                rotationDeadline = min(deadline, ContinuousClock.now.advanced(by: whole))
            }
            if let held = rotationTimeHeld {
                rotationTimeHeld = min(held, whole)
            }
            rotationSecondsRemaining = min(rotationSecondsRemaining, prefs.interval.rawValue)
            GirafanaSystem.setKeepAwake(prefs.keepScreenAwake)
        } else {
            rotationSecondsRemaining = prefs.interval.rawValue
        }
    }

    func setRotationInterval(_ interval: RotationInterval) {
        var updated = rotationPrefs
        updated.interval = interval
        rotationPrefs = updated
        store.saveRotationPreferences(updated)
        beginRotationTurn()
    }

    func startRotation() {
        let playlist = rotationPlaylist
        guard !playlist.isEmpty else { return }

        selectedTab = .dashboards
        isRotating = true
        isRotationPaused = false
        beginRotationTurn()

        if activeDashboardUID == nil || !playlist.contains(where: { $0.uid == activeDashboardUID }) {
            let firstUID = playlist[0].uid
            activeDashboardUID = firstUID
            pendingDashboardUID = firstUID
        } else if let current = activeDashboardUID {
            pendingDashboardUID = current
        }

        GirafanaSystem.setKeepAwake(rotationPrefs.keepScreenAwake)
        restartRotationLoop()
    }

    func stopRotation() {
        rotationTask?.cancel()
        rotationTask = nil
        isRotating = false
        isRotationPaused = false
        rotationDeadline = nil
        rotationTimeHeld = nil
        rotationSecondsRemaining = rotationPrefs.interval.rawValue
        GirafanaSystem.setKeepAwake(false)
    }

    func toggleRotation() {
        if isRotating {
            stopRotation()
        } else {
            startRotation()
        }
    }

    func togglePauseRotation() {
        guard isRotating else { return }
        isRotationPaused.toggle()
        GirafanaSystem.setKeepAwake(!isRotationPaused && rotationPrefs.keepScreenAwake)
    }

    func advanceRotation(step: Int = 1) {
        let playlist = rotationPlaylist
        guard !playlist.isEmpty else { return }

        let currentIdx = playlist.firstIndex(where: { $0.uid == activeDashboardUID }) ?? 0
        let count = playlist.count
        let nextIdx = ((currentIdx + step) % count + count) % count
        let nextUID = playlist[nextIdx].uid

        let previousUID = activeDashboardUID
        selectedTab = .dashboards
        activeDashboardUID = nextUID
        pendingDashboardUID = nextUID
        beginRotationTurn()
        if nextUID == previousUID {
            refreshNonce += 1
        }
    }

    private var rotationHolds: Bool {
        isRotationPaused || isRotationSuspended
    }

    /// A whole new turn: for the next dashboard, the same one again, or a new interval.
    private func beginRotationTurn() {
        rotationTurn += 1
        rotationSecondsRemaining = rotationPrefs.interval.rawValue
        let whole = Duration.seconds(rotationPrefs.interval.rawValue)
        if isRotating, !rotationHolds {
            rotationDeadline = ContinuousClock.now.advanced(by: whole)
            rotationTimeHeld = nil
        } else {
            rotationDeadline = nil
            rotationTimeHeld = isRotating ? whole : nil
        }
    }

    /// Paused or suspended: the turn keeps exactly what it had left, and gets it back after.
    private func rotationHoldChanged() {
        guard isRotating else { return }
        let now = ContinuousClock.now
        if rotationHolds {
            if let deadline = rotationDeadline {
                rotationTimeHeld = max(.zero, now.duration(to: deadline))
                rotationDeadline = nil
            }
        } else if rotationDeadline == nil {
            rotationDeadline = now.advanced(by: rotationTimeHeld ?? .seconds(rotationPrefs.interval.rawValue))
            rotationTimeHeld = nil
        }
    }

    /// Switches when the turn's deadline has come and keeps the countdown's seconds in step
    /// with it. Returns how long until it's worth looking again, or nil once rotation is off.
    private func rotationTick() -> Duration? {
        guard isRotating else { return nil }
        let look = Duration.milliseconds(250)
        guard let deadline = rotationDeadline else { return look }
        let left = ContinuousClock.now.duration(to: deadline)
        guard left > .zero else {
            advanceRotation(step: 1)
            return look
        }
        let seconds = Int((Double(left.components.seconds) + Double(left.components.attoseconds) / 1e18).rounded(.up))
        if rotationSecondsRemaining != seconds {
            rotationSecondsRemaining = seconds
        }
        return min(look, left)
    }

    private func restartRotationLoop() {
        rotationTask?.cancel()
        rotationTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let nap = self?.rotationTick() else { break }
                try? await Task.sleep(for: nap)
            }
        }
    }

    // MARK: - Notifications, Favorites, Pins

    #if !os(tvOS)
    func updateNotificationsEnabled(_ enabled: Bool) async -> NotificationEnableResult {
        let result = await AlertNotificationManager.shared.setEnabledResult(enabled)
        notificationPrefs = store.loadNotificationPreferences()
        // While notifications are off, this device stops listening to its relay webhooks.
        scheduleRelayRefresh()
        if result.isEnabled {
            await refreshAlerts(announceNew: false)
        }
        return result
    }

    func setNotificationsEnabled(_ enabled: Bool) async -> Bool {
        await updateNotificationsEnabled(enabled).isEnabled
    }

    func setNotifyOnResolved(_ enabled: Bool) {
        notificationPrefs = AlertNotificationManager.shared.setNotifyOnResolved(enabled)
        scheduleRelayRefresh()
    }
    #endif

    func toggleFavorite(uid: String) {
        favorites = store.toggleFavorite(uid: uid, for: activeServerID)
        if let activeServerID {
            syncEngine.recordFavoritesChange(for: activeServerID)
            if isICloudSyncEnabled { lastICloudSyncDate = Date() }
        }
    }

    func togglePin(_ panel: PinnedPanelConfig) {
        _ = store.togglePin(panel)
        pinnedPanels = store.loadPinnedPanels()
        syncEngine.recordPinnedPanelsChange()
        if isICloudSyncEnabled { lastICloudSyncDate = Date() }
        reloadWidgets()
    }

    func removePinned(id: String) {
        var current = store.loadPinnedPanels()
        current.removeAll { $0.id == id }
        store.savePinnedPanels(current)
        pinnedPanels = current
        syncEngine.recordPinnedPanelsChange()
        if isICloudSyncEnabled { lastICloudSyncDate = Date() }
        reloadWidgets()
    }

    func isPinned(dashboardUID: String, panelID: Int, serverID: UUID? = nil) -> Bool {
        let targetServerID = serverID ?? activeServerID
        return pinnedPanels.contains {
            $0.matches(
                serverID: targetServerID,
                dashboardUID: dashboardUID,
                panelID: panelID,
                fallbackServerID: activeServerID
            )
        }
    }

    // MARK: - Sidebar Pinned Dashboards

    func pinnedDashboard(id: String) -> PinnedDashboardConfig? {
        pinnedDashboards.first(where: { $0.id == id })
    }

    func pinnedDashboards(for serverID: UUID) -> [PinnedDashboardConfig] {
        let fallbackID = servers.first?.id ?? activeServerID
        return pinnedDashboards.filter { ($0.serverID ?? fallbackID) == serverID }
    }

    func resolvedDashboardSummary(for pinned: PinnedDashboardConfig) -> DashboardSummary {
        let effectiveServerID = pinned.serverID ?? activeServerID
        if effectiveServerID == activeServerID,
           let live = dashboards.first(where: { $0.uid == pinned.dashboardUID })
        {
            return live
        }
        return pinned.summary
    }

    var pinnedDashboardUIDsForActiveServer: Set<String> {
        let targetServerID = activeServerID
        return Set(pinnedDashboards.compactMap { pin in
            pin.matches(serverID: targetServerID, dashboardUID: pin.dashboardUID, fallbackServerID: activeServerID)
                ? pin.dashboardUID
                : nil
        })
    }

    func isDashboardPinned(uid: String, serverID: UUID? = nil) -> Bool {
        let targetServerID = serverID ?? activeServerID
        return pinnedDashboards.contains {
            $0.matches(
                serverID: targetServerID,
                dashboardUID: uid,
                fallbackServerID: activeServerID
            )
        }
    }

    @discardableResult
    func togglePinDashboard(_ summary: DashboardSummary, serverID: UUID? = nil) -> Bool {
        let targetServerID = serverID ?? activeServerID
        let config = PinnedDashboardConfig(
            serverID: targetServerID,
            serverName: serverName(for: targetServerID),
            dashboardUID: summary.uid,
            dashboardTitle: summary.title,
            tags: summary.tags
        )
        let previouslySelected = selectedTab
        let isNowPinned = store.togglePinnedDashboard(config)
        pinnedDashboards = store.loadPinnedDashboards()

        if !isNowPinned, case .pinnedDashboard(let selectedID) = previouslySelected,
           !pinnedDashboards.contains(where: { $0.id == selectedID })
        {
            selectedTab = .dashboards
            if targetServerID == activeServerID {
                pendingDashboardUID = summary.uid
            }
        }

        if targetServerID != ServerProfile.demoServerID {
            syncEngine.recordPinnedDashboardsChange()
            if isICloudSyncEnabled { lastICloudSyncDate = Date() }
        }
        return isNowPinned
    }

    func removePinnedDashboard(id: String) {
        let removed = pinnedDashboards.first(where: { $0.id == id })
        var current = store.loadPinnedDashboards()
        current.removeAll { $0.id == id }
        store.savePinnedDashboards(current)
        pinnedDashboards = current

        if case .pinnedDashboard(let selectedID) = selectedTab, selectedID == id {
            selectedTab = .dashboards
            if let removed, (removed.serverID ?? activeServerID) == activeServerID {
                pendingDashboardUID = removed.dashboardUID
            }
        }

        if removed?.serverID != ServerProfile.demoServerID {
            syncEngine.recordPinnedDashboardsChange()
            if isICloudSyncEnabled { lastICloudSyncDate = Date() }
        }
    }

    func movePinnedDashboards(from offsets: IndexSet, to destination: Int) {
        var current = pinnedDashboards
        let movingItems = offsets.sorted().map { current[$0] }
        let removedBeforeDestination = offsets.filter { $0 < destination }.count
        for index in offsets.sorted(by: >) {
            current.remove(at: index)
        }
        let insertIndex = max(0, min(current.count, destination - removedBeforeDestination))
        current.insert(contentsOf: movingItems, at: insertIndex)
        guard current != pinnedDashboards else { return }
        store.savePinnedDashboards(current)
        pinnedDashboards = current
        syncEngine.recordPinnedDashboardsChange()
        if isICloudSyncEnabled { lastICloudSyncDate = Date() }
    }

    func movePinnedDashboard(id: String, by delta: Int) {
        guard let idx = pinnedDashboards.firstIndex(where: { $0.id == id }) else { return }
        let target = idx + delta
        guard target >= 0 && target < pinnedDashboards.count else { return }
        var current = pinnedDashboards
        let item = current.remove(at: idx)
        current.insert(item, at: target)
        store.savePinnedDashboards(current)
        pinnedDashboards = current
        syncEngine.recordPinnedDashboardsChange()
        if isICloudSyncEnabled { lastICloudSyncDate = Date() }
    }

    func openPinnedDashboardInList(_ pinned: PinnedDashboardConfig) {
        selectedTab = .dashboards
        if let sid = pinned.serverID, sid != activeServerID {
            Task {
                await switchServer(to: sid, pendingDashboardUID: pinned.dashboardUID)
            }
        } else {
            pendingDashboardUID = pinned.dashboardUID
        }
    }

    private func refreshPinnedDashboardMetadata(for serverID: UUID, dashboards: [DashboardSummary]) {
        guard !dashboards.isEmpty, !pinnedDashboards.isEmpty else { return }
        let byUID = Dictionary(uniqueKeysWithValues: dashboards.map { ($0.uid, $0) })
        let resolvedServerName = serverName(for: serverID)
        var changed = false
        let updated = pinnedDashboards.map { pin -> PinnedDashboardConfig in
            guard pin.serverID == serverID, let live = byUID[pin.dashboardUID] else { return pin }
            if pin.dashboardTitle != live.title || pin.tags != live.tags || pin.serverName != resolvedServerName {
                changed = true
                return PinnedDashboardConfig(
                    serverID: serverID,
                    serverName: resolvedServerName ?? pin.serverName,
                    dashboardUID: live.uid,
                    dashboardTitle: live.title,
                    tags: live.tags
                )
            }
            return pin
        }
        if changed {
            store.savePinnedDashboards(updated)
            pinnedDashboards = updated
        }
    }

    private func validateSelectedTab() {
        if case .pinnedDashboard(let pinID) = selectedTab,
           !pinnedDashboards.contains(where: { $0.id == pinID })
        {
            selectedTab = .dashboards
        }
    }

    func signOut(disableICloudSync: Bool = true) {
        cacheHydrationTask?.cancel()
        cacheHydrationTask = nil
        activeRefreshTask?.cancel()
        activeRefreshTask = nil
        activeAlertsTask?.cancel()
        activeAlertsTask = nil
        alertsRefreshGeneration += 1
        layoutSaveTask?.cancel()
        layoutSaveTask = nil
        stopRotation()
        // Disable iCloud Sync on this device when explicitly signing out of all servers
        // so clearing one device does not erase synced servers or secrets on other devices.
        if disableICloudSync && isICloudSyncEnabled {
            isICloudSyncEnabled = false
            store.isICloudSyncEnabled = false
        }
        store.clearAll(includeICloudSecrets: false)
        servers = []
        activeServerID = nil
        hasToken = false
        verifiedCredentialServerIDs.removeAll()
        dashboards = []
        datasources = []
        hasLiveDashboards = false
        dashboardsUpdatedAt = nil
        favorites = []
        pinnedPanels = []
        pinnedDashboards = []
        selectedTab = .dashboards
        activeDashboardUID = nil
        pendingDashboardUID = nil
        alertsSnapshot = AlertsSnapshot(activeAlerts: [], rules: [])
        alertsByServer = [:]
        cachedPrometheusUIDsByServer = [:]
        lastAlertsRefreshByServer = [:]
        clearDashboardCache()
        notificationPrefs = store.loadNotificationPreferences()
        localLayout = LocalLayoutPreferences()
        lastError = nil
        reloadWidgets()
        // No servers left on this device: it leaves its relay webhooks. Other devices keep theirs.
        scheduleRelayRefresh()
        Task { await reconcileNotifications() }
    }

    /// The relay and notifications aren't part of the Apple TV app, which only shows alerts.
    private func scheduleRelayRefresh() {
        #if !os(tvOS)
        PushRelayManager.shared.scheduleRefresh()
        #endif
    }

    private func reconcileNotifications() async {
        #if !os(tvOS)
        await AlertNotificationManager.shared.reconcileMonitoredServers()
        #endif
    }

    private func reloadWidgets() {
        #if canImport(WidgetKit)
        WidgetCenter.shared.reloadAllTimelines()
        #endif
    }
}

extension AlertsSnapshot {
    /// The failed "source" of a server whose alerts weren't checked because this device has no
    /// sign-in for it.
    static let needsSignInSource = "Sign-in"
}

/// The server a sign-in form showed when it opened. If iCloud changes any of this while the form
/// is open, the form starts over, so a token or password only goes to the address shown with it.
struct SignInTarget: Hashable, Sendable {
    let id: UUID
    let baseURL: String
    let authMethod: ServerAuthMethod
    let username: String?
    let allowInvalidTLS: Bool

    init(_ profile: ServerProfile) {
        id = profile.id
        baseURL = profile.baseURL
        authMethod = profile.authMethod
        username = profile.username
        allowInvalidTLS = profile.allowInvalidTLS
    }

    var normalizedBaseURL: URL? {
        ServerProfile(id: id, baseURL: baseURL).normalizedBaseURL
    }
}

/// A device's stored credentials for a server, as a sign-in form found them when it opened.
struct StoredCredentials: Equatable, Sendable {
    struct Header: Equatable, Sendable {
        let name: String
        let value: String
    }

    let token: String?
    let headers: [Header]
}

/// Adding a server would go past the free version's one server.
enum ServerLimitError: Error {
    case freeLimitReached
}

enum ServerSignInError: LocalizedError {
    /// Another device changed or removed the server while this one was signing in to it.
    case serverChanged

    var errorDescription: String? {
        switch self {
        case .serverChanged:
            "This server’s details changed on another device. Check them and try again."
        }
    }
}
