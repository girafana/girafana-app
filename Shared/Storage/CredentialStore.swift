import CryptoKit
import Foundation
import Security

/// Shared credential & settings store backed by a shared Keychain Access Group so both the
/// main Girafana app and WidgetKit extension authenticate with the same Grafana Service Account
/// tokens and share server profiles + pinned widget panels without requiring an App Group capability.
public final class CredentialStore: Sendable {
    public static let shared = CredentialStore()

    private static let stateLock = NSRecursiveLock()

    private let service: String
    private let suiteName: String?
    private let useKeychain: Bool
    private let keychainDataReader: (@Sendable (String) -> KeychainLookupResult<Data>)?

    // Multi-server storage keys
    private let serversAccount = "grafana-servers-v2"
    private let tokenPrefix = "grafana-token-"
    private let headersPrefix = "grafana-headers-"
    private let favoritesPrefix = "girafana.favoriteDashboards."

    // Legacy single-server keys (kept for seamless automatic migration)
    private let legacyTokenAccount = "grafana-service-account"
    private let legacyConfigAccount = "grafana-server-config"
    private let legacyFavoritesKey = "girafana.favoriteDashboards"

    private let pinnedAccount = "grafana-pinned-panels"
    private let pinnedDashboardsKey = "girafana.pinnedDashboards.v1"
    private let proEntitlementAccount = "girafana-pro-entitlement-v1"
    private let iCloudSyncEnabledKey = "girafana.icloudSyncEnabled"
    private let notificationPrefsKey = "girafana.notificationPreferences"
    private let rotationPrefsKey = "girafana.rotationPreferences"
    private let displayPrefsKey = "girafana.displayPreferences"
    private let localLayoutPrefsKey = "girafana.localLayoutPreferences"
    private let relayWebhookPrefix = "girafana-relay-webhook-"
    private let relayDeviceAccount = "girafana-relay-device-v1"
    private let relayShownAccount = "girafana-relay-shown-v1"
    private let relayStateKey = "girafana.pushRelayState"

    public var isICloudSyncEnabled: Bool {
        get {
            if defaults.object(forKey: iCloudSyncEnabledKey) == nil {
                return true
            }
            return defaults.bool(forKey: iCloudSyncEnabledKey)
        }
        set {
            defaults.set(newValue, forKey: iCloudSyncEnabledKey)
        }
    }

    private var defaults: UserDefaults {
        if let suiteName, let suite = UserDefaults(suiteName: suiteName) {
            return suite
        }
        return .standard
    }

    public init(
        service: String = "app.girafana.shared",
        suiteName: String? = nil,
        useKeychain: Bool = true,
        keychainDataReader: (@Sendable (String) -> KeychainLookupResult<Data>)? = nil
    ) {
        self.service = service
        self.suiteName = suiteName
        self.useKeychain = useKeychain
        self.keychainDataReader = keychainDataReader
    }

    private struct ServerRegistry: Codable, Sendable {
        var servers: [ServerProfile]
        var activeServerID: UUID?
    }

    public enum KeychainLookupResult<Value: Sendable>: Sendable {
        case found(Value)
        case notFound
        case transientError(OSStatus)
    }

    // MARK: - Keychain Helpers (Shared across App + WidgetKit + optional iCloud Keychain)

    private func loadKeychainDataStatus(account: String) -> KeychainLookupResult<Data> {
        if let keychainDataReader {
            return keychainDataReader(account)
        }
        guard useKeychain else { return .notFound }

        // On macOS, strictly use the Data Protection Keychain (entitlement-based, like iOS)
        // and never touch the legacy "login" keychain so macOS never prompts for the login
        // keychain password across rebuilds.
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        #if os(macOS)
        query[kSecUseDataProtectionKeychain as String] = true
        #endif
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecSuccess, let data = result as? Data {
            return .found(data)
        }
        if status == errSecItemNotFound {
            return .notFound
        }
        return .transientError(status)
    }

    private func loadKeychainData(account: String) -> Data? {
        if case .found(let data) = loadKeychainDataStatus(account: account) {
            return data
        }
        return nil
    }

    @discardableResult
    private func saveKeychainData(
        _ data: Data,
        account: String,
        synchronizable: Bool = false,
        thisDeviceOnly: Bool = false
    ) -> Bool {
        guard useKeychain else { return false }

        // Remove stale entries before writing. When saving non-synchronizable locally,
        // leave iCloud Keychain items untouched so other devices are not affected.
        deleteKeychainData(account: account, includeSynchronizable: synchronizable)

        if synchronizable {
            var syncedAdd: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
                kSecAttrSynchronizable as String: kCFBooleanTrue as Any,
                kSecValueData as String: data,
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
            ]
            #if os(macOS)
            syncedAdd[kSecUseDataProtectionKeychain as String] = true
            #endif
            if SecItemAdd(syncedAdd as CFDictionary, nil) == errSecSuccess {
                return true
            }
            // Fall back to local Data Protection Keychain if iCloud Keychain sync fails.
        }

        var localAdd: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
            kSecValueData as String: data,
            kSecAttrAccessible as String: thisDeviceOnly
                ? kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
                : kSecAttrAccessibleAfterFirstUnlock,
        ]
        #if os(macOS)
        localAdd[kSecUseDataProtectionKeychain as String] = true
        #endif
        return SecItemAdd(localAdd as CFDictionary, nil) == errSecSuccess
    }

    private func deleteKeychainData(account: String, includeSynchronizable: Bool = true) {
        guard useKeychain else { return }
        let syncValue: Any = includeSynchronizable ? (kSecAttrSynchronizableAny as Any) : (kCFBooleanFalse as Any)

        var base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: syncValue,
        ]
        #if os(macOS)
        base[kSecUseDataProtectionKeychain as String] = true
        #endif
        SecItemDelete(base as CFDictionary)
    }

    // MARK: - Multi-Server Registry & Migration

    /// Serializes multi-server registry read-modify-writes (and notification state commits) under a
    /// single recursive lock so concurrent MainActor edits and detached iCloud syncs never clobber
    /// each other or deadlock on lock ordering.
    public func withRegistryState<T>(_ body: () -> T) -> T {
        Self.stateLock.withLock(body)
    }

    private func loadRegistry() -> ServerRegistry {
        withRegistryState {
            if let data = loadKeychainData(account: serversAccount),
               let registry = try? JSONDecoder().decode(ServerRegistry.self, from: data)
            {
                return registry
            }
            if let data = defaults.data(forKey: serversAccount),
               let registry = try? JSONDecoder().decode(ServerRegistry.self, from: data)
            {
                return registry
            }

            // Seamless one-time migration from legacy single-server config + token
            if let legacy = loadLegacyConfig() {
                let migrated = ServerProfile(
                    name: legacy.normalizedBaseURL?.host ?? "Grafana",
                    baseURL: legacy.baseURL,
                    defaultLokiUID: legacy.defaultLokiUID
                )
                let registry = ServerRegistry(servers: [migrated], activeServerID: migrated.id)
                saveRegistry(registry)

                if let legacyToken = loadLegacyToken(), !legacyToken.isEmpty {
                    saveToken(legacyToken, for: migrated.id)
                }

                // Migrate legacy favorites to the migrated server scope
                if let legacyFavs = defaults.stringArray(forKey: legacyFavoritesKey), !legacyFavs.isEmpty {
                    defaults.set(legacyFavs, forKey: favoritesKey(for: migrated.id))
                }

                // Backfill legacy pinned panels with migrated serverID so widgets stay bound cleanly
                let legacyPins = loadPinnedPanels()
                if legacyPins.contains(where: { $0.serverID == nil }) {
                    let updatedPins = legacyPins.map { pin -> PinnedPanelConfig in
                        guard pin.serverID == nil else { return pin }
                        return PinnedPanelConfig(
                            serverID: migrated.id,
                            serverName: migrated.displayName,
                            dashboardUID: pin.dashboardUID,
                            dashboardTitle: pin.dashboardTitle,
                            panelID: pin.panelID,
                            panelTitle: pin.panelTitle,
                            timeRange: pin.timeRange
                        )
                    }
                    savePinnedPanels(updatedPins)
                }

                return registry
            }

            return ServerRegistry(servers: [], activeServerID: nil)
        }
    }

    private func saveRegistry(_ registry: ServerRegistry) {
        withRegistryState {
            if let data = try? JSONEncoder().encode(registry) {
                saveKeychainData(data, account: serversAccount)
                defaults.set(data, forKey: serversAccount)
            }
        }
    }

    public func loadServers() -> [ServerProfile] {
        loadRegistry().servers
    }

    public func loadActiveServerID() -> UUID? {
        let registry = loadRegistry()
        if let activeID = registry.activeServerID,
           registry.servers.contains(where: { $0.id == activeID })
        {
            return activeID
        }
        return registry.servers.first?.id
    }

    public func activeServer() -> ServerProfile? {
        let registry = loadRegistry()
        if let activeID = registry.activeServerID,
           let match = registry.servers.first(where: { $0.id == activeID })
        {
            return match
        }
        return registry.servers.first
    }

    public func server(id: UUID) -> ServerProfile? {
        loadRegistry().servers.first(where: { $0.id == id })
    }

    public func upsertServer(
        _ profile: ServerProfile,
        token: String? = nil,
        customHeaders: [CustomHTTPHeader]? = nil,
        makeActive: Bool = false
    ) {
        withRegistryState {
            var registry = loadRegistry()
            if let idx = registry.servers.firstIndex(where: { $0.id == profile.id }) {
                registry.servers[idx] = profile
            } else {
                registry.servers.append(profile)
            }
            if makeActive || registry.activeServerID == nil {
                registry.activeServerID = profile.id
            }
            saveRegistry(registry)
        }

        if profile.authMethod == .anonymous {
            deleteToken(for: profile.id)
        } else if let token, !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            saveToken(token, for: profile.id)
        }

        if let customHeaders {
            saveCustomHeaders(customHeaders, for: profile.id)
        }

        // Keep pinned panel server display names fresh if the server was renamed
        let pins = loadPinnedPanels()
        if pins.contains(where: { $0.serverID == profile.id && $0.serverName != profile.displayName }) {
            let updated = pins.map { pin -> PinnedPanelConfig in
                guard pin.serverID == profile.id else { return pin }
                return PinnedPanelConfig(
                    serverID: pin.serverID,
                    serverName: profile.displayName,
                    dashboardUID: pin.dashboardUID,
                    dashboardTitle: pin.dashboardTitle,
                    panelID: pin.panelID,
                    panelTitle: pin.panelTitle,
                    timeRange: pin.timeRange
                )
            }
            savePinnedPanels(updated)
        }

        // Keep pinned sidebar dashboard server display names fresh if the server was renamed
        let dashPins = loadPinnedDashboards()
        if dashPins.contains(where: { $0.serverID == profile.id && $0.serverName != profile.displayName }) {
            let updated = dashPins.map { pin -> PinnedDashboardConfig in
                guard pin.serverID == profile.id else { return pin }
                return PinnedDashboardConfig(
                    serverID: pin.serverID,
                    serverName: profile.displayName,
                    dashboardUID: pin.dashboardUID,
                    dashboardTitle: pin.dashboardTitle,
                    tags: pin.tags
                )
            }
            savePinnedDashboards(updated)
        }
    }

    public func setActiveServer(id: UUID) {
        withRegistryState {
            var registry = loadRegistry()
            guard registry.servers.contains(where: { $0.id == id }) else { return }
            registry.activeServerID = id
            saveRegistry(registry)
        }
    }

    /// Updates only `defaultLokiUID` on an existing server profile if it is still unset.
    /// Never resurrects a deleted server, never overwrites edited fields, and never changes `activeServerID`.
    @discardableResult
    public func updateDefaultLokiUIDIfUnset(_ lokiUID: String, for serverID: UUID) -> Bool {
        withRegistryState {
            var registry = loadRegistry()
            guard let idx = registry.servers.firstIndex(where: { $0.id == serverID }),
                  registry.servers[idx].defaultLokiUID == nil
            else {
                return false
            }
            registry.servers[idx].defaultLokiUID = lokiUID
            saveRegistry(registry)
            return true
        }
    }

    public func removeServer(id: UUID) {
        withRegistryState {
            var registry = loadRegistry()
            registry.servers.removeAll { $0.id == id }
            if registry.activeServerID == id {
                registry.activeServerID = registry.servers.first?.id
            }
            if registry.servers.isEmpty {
                deleteKeychainData(account: serversAccount)
                defaults.removeObject(forKey: serversAccount)
                deleteKeychainData(account: legacyConfigAccount)
                defaults.removeObject(forKey: legacyConfigAccount)
                deleteKeychainData(account: legacyTokenAccount)
                defaults.removeObject(forKey: legacyTokenAccount)
            } else {
                saveRegistry(registry)
            }
        }

        deleteToken(for: id)
        deleteCustomHeaders(for: id)
        deleteRelayWebhook(for: id)
        defaults.removeObject(forKey: favoritesKey(for: id))

        let remainingPins = loadPinnedPanels().filter { $0.serverID != id }
        savePinnedPanels(remainingPins)

        let remainingDashPins = loadPinnedDashboards().filter { $0.serverID != id }
        savePinnedDashboards(remainingDashPins)

        var layout = loadLocalLayoutPreferences()
        let prefix = "\(id.uuidString):"
        let hadEntries = layout.lastDashboardUIDByServer.removeValue(forKey: id.uuidString) != nil
            || layout.dashboards.keys.contains(where: { $0.hasPrefix(prefix) })
        if hadEntries {
            layout.dashboards = layout.dashboards.filter { !$0.key.hasPrefix(prefix) }
            saveLocalLayoutPreferences(layout)
        }

        pruneNotificationState()
    }

    // MARK: - Legacy Server Config Compatibility

    private func loadLegacyConfig() -> ServerConfig? {
        if let data = loadKeychainData(account: legacyConfigAccount),
           let config = try? JSONDecoder().decode(ServerConfig.self, from: data)
        {
            return config
        }
        guard let data = defaults.data(forKey: legacyConfigAccount) else { return nil }
        return try? JSONDecoder().decode(ServerConfig.self, from: data)
    }

    private func loadLegacyToken() -> String? {
        if let data = loadKeychainData(account: legacyTokenAccount),
           let token = String(data: data, encoding: .utf8),
           !token.isEmpty
        {
            return token
        }
        #if targetEnvironment(simulator) || os(macOS)
        if let fallback = defaults.string(forKey: legacyTokenAccount), !fallback.isEmpty {
            return fallback
        }
        #endif
        return nil
    }

    public func loadConfig() -> ServerConfig? {
        activeServer()?.legacyConfig
    }

    public func saveConfig(_ config: ServerConfig) {
        withRegistryState {
            if var active = activeServer() {
                active.baseURL = config.baseURL
                active.defaultLokiUID = config.defaultLokiUID
                upsertServer(active, makeActive: true)
            } else {
                let profile = ServerProfile(
                    name: config.normalizedBaseURL?.host ?? "Grafana",
                    baseURL: config.baseURL,
                    defaultLokiUID: config.defaultLokiUID
                )
                upsertServer(profile, makeActive: true)
            }
        }
    }

    // MARK: - Tokens (Per Server)

    private func tokenAccount(for serverID: UUID) -> String {
        "\(tokenPrefix)\(serverID.uuidString)"
    }

    public func loadTokenStatus(for serverID: UUID) -> KeychainLookupResult<String> {
        let account = tokenAccount(for: serverID)
        switch loadKeychainDataStatus(account: account) {
        case .found(let data):
            if let token = String(data: data, encoding: .utf8), !token.isEmpty {
                return .found(token)
            }
            return .notFound
        case .transientError(let status):
            #if targetEnvironment(simulator) || os(macOS)
            if let fallback = defaults.string(forKey: account), !fallback.isEmpty {
                return .found(fallback)
            }
            #endif
            return .transientError(status)
        case .notFound:
            if !useKeychain {
                if let fallback = defaults.string(forKey: account), !fallback.isEmpty {
                    return .found(fallback)
                }
            }
            #if targetEnvironment(simulator) || os(macOS)
            if let fallback = defaults.string(forKey: account), !fallback.isEmpty {
                return .found(fallback)
            }
            #endif
            return .notFound
        }
    }

    public func loadToken(for serverID: UUID) -> String? {
        if case .found(let token) = loadTokenStatus(for: serverID) {
            return token
        }
        return nil
    }

    public func saveToken(_ token: String, for serverID: UUID) {
        let account = tokenAccount(for: serverID)
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let data = Data(trimmed.utf8)
        let saved = saveKeychainData(data, account: account, synchronizable: isICloudSyncEnabled)
        if !useKeychain {
            defaults.set(trimmed, forKey: account)
            return
        }
        #if targetEnvironment(simulator) || os(macOS)
        if !saved {
            defaults.set(trimmed, forKey: account)
        } else {
            defaults.removeObject(forKey: account)
        }
        #else
        _ = saved
        #endif
    }

    public func deleteToken(for serverID: UUID, includeICloud: Bool? = nil) {
        let account = tokenAccount(for: serverID)
        deleteKeychainData(account: account, includeSynchronizable: includeICloud ?? isICloudSyncEnabled)
        defaults.removeObject(forKey: account)
    }

    public func loadToken() -> String? {
        if let activeID = loadActiveServerID(),
           let token = loadToken(for: activeID)
        {
            return token
        }
        return loadLegacyToken()
    }

    public func saveToken(_ token: String) {
        if let activeID = loadActiveServerID() {
            saveToken(token, for: activeID)
        } else {
            let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
            let saved = saveKeychainData(Data(trimmed.utf8), account: legacyTokenAccount)
            if !useKeychain || !saved {
                defaults.set(trimmed, forKey: legacyTokenAccount)
            }
        }
    }

    // MARK: - Custom HTTP Headers (Per Server, Keychain-backed)

    private func headersAccount(for serverID: UUID) -> String {
        "\(headersPrefix)\(serverID.uuidString)"
    }

    public func loadCustomHeadersStatus(for serverID: UUID) -> KeychainLookupResult<[CustomHTTPHeader]> {
        let account = headersAccount(for: serverID)
        switch loadKeychainDataStatus(account: account) {
        case .found(let data):
            if let headers = try? JSONDecoder().decode([CustomHTTPHeader].self, from: data) {
                return .found(headers)
            }
            return .notFound
        case .transientError(let status):
            #if targetEnvironment(simulator) || os(macOS)
            if let data = defaults.data(forKey: account),
               let headers = try? JSONDecoder().decode([CustomHTTPHeader].self, from: data)
            {
                return .found(headers)
            }
            #endif
            return .transientError(status)
        case .notFound:
            if !useKeychain {
                if let data = defaults.data(forKey: account),
                   let headers = try? JSONDecoder().decode([CustomHTTPHeader].self, from: data)
                {
                    return .found(headers)
                }
            }
            #if targetEnvironment(simulator) || os(macOS)
            if let data = defaults.data(forKey: account),
               let headers = try? JSONDecoder().decode([CustomHTTPHeader].self, from: data)
            {
                return .found(headers)
            }
            #endif
            return .notFound
        }
    }

    public func loadCustomHeaders(for serverID: UUID) -> [CustomHTTPHeader] {
        if case .found(let headers) = loadCustomHeadersStatus(for: serverID) {
            return headers
        }
        return []
    }

    public func saveCustomHeaders(_ headers: [CustomHTTPHeader], for serverID: UUID) {
        let cleaned = headers.filter(\.isValid).map {
            CustomHTTPHeader(id: $0.id, name: $0.trimmedName, value: $0.trimmedValue)
        }
        if cleaned.isEmpty {
            deleteCustomHeaders(for: serverID)
            return
        }
        let account = headersAccount(for: serverID)
        guard let data = try? JSONEncoder().encode(cleaned) else { return }
        let saved = saveKeychainData(data, account: account, synchronizable: isICloudSyncEnabled)
        if !useKeychain {
            defaults.set(data, forKey: account)
            return
        }
        #if targetEnvironment(simulator) || os(macOS)
        if !saved {
            defaults.set(data, forKey: account)
        } else {
            defaults.removeObject(forKey: account)
        }
        #else
        _ = saved
        #endif
    }

    public func deleteCustomHeaders(for serverID: UUID, includeICloud: Bool? = nil) {
        let account = headersAccount(for: serverID)
        deleteKeychainData(account: account, includeSynchronizable: includeICloud ?? isICloudSyncEnabled)
        defaults.removeObject(forKey: account)
    }

    /// Re-saves existing real-server tokens and custom headers into iCloud Keychain when sync is enabled.
    public func migrateSecretsToICloudKeychain() {
        guard isICloudSyncEnabled else { return }
        for server in loadServers() where !server.isDemo {
            if server.authMethod != .anonymous, let token = loadToken(for: server.id), !token.isEmpty {
                saveToken(token, for: server.id)
            }
            let headers = loadCustomHeaders(for: server.id)
            if !headers.isEmpty {
                saveCustomHeaders(headers, for: server.id)
            }
        }
    }

    public func hasCredentials(for profile: ServerProfile) -> Bool {
        if profile.isDemo || profile.authMethod == .anonymous { return true }
        let secret = loadToken(for: profile.id)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !secret.isEmpty else { return false }
        switch profile.authMethod {
        case .anonymous:
            return true
        case .bearerToken:
            return true
        case .basicAuth:
            let user = profile.username?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return !user.isEmpty
        }
    }

    public func clearAll(includeICloudSecrets: Bool = false) {
        let existingServers = withRegistryState { () -> [ServerProfile] in
            let existing = loadRegistry().servers
            pruneRelayShownPushes(keepingServerIDs: [])
            deleteKeychainData(account: serversAccount, includeSynchronizable: false)
            deleteKeychainData(account: legacyTokenAccount, includeSynchronizable: false)
            deleteKeychainData(account: legacyConfigAccount, includeSynchronizable: false)
            defaults.removeObject(forKey: serversAccount)
            defaults.removeObject(forKey: legacyTokenAccount)
            defaults.removeObject(forKey: legacyConfigAccount)
            updateNotificationPreferences {
                $0.seenFiringIDs = []
                $0.lastCheckedAt = nil
            }
            return existing
        }
        for server in existingServers {
            deleteToken(for: server.id, includeICloud: includeICloudSecrets)
            deleteCustomHeaders(for: server.id, includeICloud: includeICloudSecrets)
            deleteRelayWebhook(for: server.id, includeICloud: includeICloudSecrets)
            defaults.removeObject(forKey: favoritesKey(for: server.id))
        }
        for channel in loadMessageChannels() {
            deleteRelayWebhook(for: channel.id, includeICloud: includeICloudSecrets)
        }
        defaults.removeObject(forKey: relayStateKey)
        deleteKeychainData(account: pinnedAccount, includeSynchronizable: false)
        defaults.removeObject(forKey: legacyFavoritesKey)
        defaults.removeObject(forKey: pinnedAccount)
        defaults.removeObject(forKey: pinnedDashboardsKey)
        defaults.removeObject(forKey: localLayoutPrefsKey)
    }

    // MARK: - Pinned Panels (for WidgetKit)

    public func loadPinnedPanels() -> [PinnedPanelConfig] {
        if let data = loadKeychainData(account: pinnedAccount),
           let panels = try? JSONDecoder().decode([PinnedPanelConfig].self, from: data)
        {
            return panels
        }
        guard let data = defaults.data(forKey: pinnedAccount) else { return [] }
        return (try? JSONDecoder().decode([PinnedPanelConfig].self, from: data)) ?? []
    }

    public func savePinnedPanels(_ panels: [PinnedPanelConfig]) {
        if let data = try? JSONEncoder().encode(panels) {
            saveKeychainData(data, account: pinnedAccount)
            defaults.set(data, forKey: pinnedAccount)
        }
    }

    public func togglePin(_ panel: PinnedPanelConfig) -> Bool {
        var current = loadPinnedPanels()
        let fallbackServerID = loadActiveServerID()
        if let idx = current.firstIndex(where: {
            $0.id == panel.id
                || $0.matches(
                    serverID: panel.serverID,
                    dashboardUID: panel.dashboardUID,
                    panelID: panel.panelID,
                    fallbackServerID: fallbackServerID
                )
        }) {
            current.remove(at: idx)
            savePinnedPanels(current)
            return false
        } else {
            current.insert(panel, at: 0)
            savePinnedPanels(current)
            return true
        }
    }

    public func isPinned(serverID: UUID? = nil, dashboardUID: String, panelID: Int) -> Bool {
        let fallbackServerID = loadActiveServerID()
        let effectiveServerID = serverID ?? fallbackServerID
        return loadPinnedPanels().contains(where: {
            $0.matches(
                serverID: effectiveServerID,
                dashboardUID: dashboardUID,
                panelID: panelID,
                fallbackServerID: fallbackServerID
            )
        })
    }

    // MARK: - Pinned Dashboards (Sidebar)

    public func loadPinnedDashboards() -> [PinnedDashboardConfig] {
        guard let data = defaults.data(forKey: pinnedDashboardsKey) else { return [] }
        return (try? JSONDecoder().decode([PinnedDashboardConfig].self, from: data)) ?? []
    }

    public func savePinnedDashboards(_ dashboards: [PinnedDashboardConfig]) {
        if let data = try? JSONEncoder().encode(dashboards) {
            defaults.set(data, forKey: pinnedDashboardsKey)
        }
    }

    public func togglePinnedDashboard(_ dashboard: PinnedDashboardConfig) -> Bool {
        var current = loadPinnedDashboards()
        let fallbackServerID = loadActiveServerID()
        if let idx = current.firstIndex(where: {
            $0.id == dashboard.id
                || $0.matches(
                    serverID: dashboard.serverID,
                    dashboardUID: dashboard.dashboardUID,
                    fallbackServerID: fallbackServerID
                )
        }) {
            current.remove(at: idx)
            savePinnedDashboards(current)
            return false
        } else {
            current.append(dashboard)
            savePinnedDashboards(current)
            return true
        }
    }

    public func isDashboardPinned(serverID: UUID? = nil, dashboardUID: String) -> Bool {
        let fallbackServerID = loadActiveServerID()
        let effectiveServerID = serverID ?? fallbackServerID
        return loadPinnedDashboards().contains(where: {
            $0.matches(
                serverID: effectiveServerID,
                dashboardUID: dashboardUID,
                fallbackServerID: fallbackServerID
            )
        })
    }

    // MARK: - Favorite Dashboards (Per Server)

    private func favoritesKey(for serverID: UUID) -> String {
        "\(favoritesPrefix)\(serverID.uuidString)"
    }

    public func loadFavorites(for serverID: UUID? = nil) -> Set<String> {
        if let targetID = serverID ?? loadActiveServerID() {
            return Set(defaults.stringArray(forKey: favoritesKey(for: targetID)) ?? [])
        }
        return Set(defaults.stringArray(forKey: legacyFavoritesKey) ?? [])
    }

    public func saveFavorites(_ favs: Set<String>, for serverID: UUID) {
        defaults.set(Array(favs).sorted(), forKey: favoritesKey(for: serverID))
    }

    public func toggleFavorite(uid: String, for serverID: UUID? = nil) -> Set<String> {
        let targetID = serverID ?? loadActiveServerID()
        var favs = loadFavorites(for: targetID)
        if favs.contains(uid) { favs.remove(uid) } else { favs.insert(uid) }
        if let targetID {
            saveFavorites(favs, for: targetID)
        } else {
            defaults.set(Array(favs), forKey: legacyFavoritesKey)
        }
        return favs
    }

    /// Replaces the non-demo servers in the local registry with a cloud-merged server list
    /// while preserving the device-local active server selection and any local Demo server.
    public func applySyncedServers(_ mergedRealServers: [ServerProfile], removedIDs: Set<UUID>) {
        withRegistryState {
            var registry = loadRegistry()
            let localDemo = registry.servers.first(where: \.isDemo)
            var combined = mergedRealServers
            if let localDemo {
                combined.append(localDemo)
            }

            let currentActive = registry.activeServerID
            let nextActive: UUID?
            if let currentActive, combined.contains(where: { $0.id == currentActive }) {
                nextActive = currentActive
            } else {
                nextActive = combined.first?.id
            }

            registry.servers = combined
            registry.activeServerID = nextActive

            if combined.isEmpty {
                deleteKeychainData(account: serversAccount, includeSynchronizable: false)
                defaults.removeObject(forKey: serversAccount)
            } else {
                saveRegistry(registry)
            }
        }

        for id in removedIDs {
            defaults.removeObject(forKey: favoritesKey(for: id))
            deleteToken(for: id, includeICloud: false)
            deleteCustomHeaders(for: id, includeICloud: false)
        }

        if !removedIDs.isEmpty {
            let remainingPins = loadPinnedPanels().filter { pin in
                guard let serverID = pin.serverID else { return true }
                return !removedIDs.contains(serverID)
            }
            savePinnedPanels(remainingPins)

            let remainingDashPins = loadPinnedDashboards().filter { pin in
                guard let serverID = pin.serverID else { return true }
                return !removedIDs.contains(serverID)
            }
            savePinnedDashboards(remainingDashPins)
        }

        pruneNotificationState()
    }

    /// Reads/writes small local metadata blobs in this store's UserDefaults domain (used by CloudSyncEngine).
    public func loadSyncMetadataData(forKey key: String) -> Data? {
        defaults.data(forKey: key)
    }

    public func saveSyncMetadataData(_ data: Data?, forKey key: String) {
        if let data {
            defaults.set(data, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
    }

    // MARK: - Notification Preferences

    public func loadNotificationPreferences() -> NotificationPreferences {
        guard let data = defaults.data(forKey: notificationPrefsKey),
              let prefs = try? JSONDecoder().decode(NotificationPreferences.self, from: data)
        else {
            return NotificationPreferences()
        }
        return prefs
    }

    public func saveNotificationPreferences(_ prefs: NotificationPreferences) {
        withNotificationState {
            if let data = try? JSONEncoder().encode(prefs) {
                defaults.set(data, forKey: notificationPrefsKey)
            }
        }
    }

    /// The app's poll commits, registry read-modify-writes, and detached iCloud syncs share this lock.
    func withNotificationState<T>(_ body: () -> T) -> T {
        Self.stateLock.withLock(body)
    }

    @discardableResult
    func updateNotificationPreferences(_ update: (inout NotificationPreferences) -> Void) -> NotificationPreferences {
        withNotificationState {
            let previous = loadNotificationPreferences()
            var prefs = previous
            update(&prefs)
            if prefs != previous {
                saveNotificationPreferences(prefs)
            }
            return prefs
        }
    }

    /// Keeps firing history for configured servers, including muted ones.
    private func pruneNotificationState() {
        withNotificationState {
            let configuredIDs = Set(loadServers().map { $0.id.uuidString })
            updateNotificationPreferences { $0.pruneSeenFiringIDs(keepingServerIDs: configuredIDs) }
            pruneRelayShownPushes(keepingServerIDs: configuredIDs)
        }
    }

    // MARK: - Rotation Preferences

    public func loadRotationPreferences() -> RotationPreferences {
        guard let data = defaults.data(forKey: rotationPrefsKey),
              let prefs = try? JSONDecoder().decode(RotationPreferences.self, from: data)
        else {
            return RotationPreferences()
        }
        return prefs
    }

    public func saveRotationPreferences(_ prefs: RotationPreferences) {
        if let data = try? JSONEncoder().encode(prefs) {
            defaults.set(data, forKey: rotationPrefsKey)
        }
    }

    // MARK: - Display Preferences

    public func loadDisplayPreferences() -> DisplayPreferences {
        guard let data = defaults.data(forKey: displayPrefsKey),
              let prefs = try? JSONDecoder().decode(DisplayPreferences.self, from: data)
        else {
            return DisplayPreferences()
        }
        return prefs
    }

    public func saveDisplayPreferences(_ prefs: DisplayPreferences) {
        if let data = try? JSONEncoder().encode(prefs) {
            defaults.set(data, forKey: displayPrefsKey)
        }
    }

    // MARK: - Local Layout Preferences

    public func loadLocalLayoutPreferences() -> LocalLayoutPreferences {
        guard let data = defaults.data(forKey: localLayoutPrefsKey),
              let prefs = try? JSONDecoder().decode(LocalLayoutPreferences.self, from: data)
        else {
            return LocalLayoutPreferences()
        }
        return prefs
    }

    public func saveLocalLayoutPreferences(_ prefs: LocalLayoutPreferences) {
        if let data = try? JSONEncoder().encode(prefs) {
            defaults.set(data, forKey: localLayoutPrefsKey)
        }
    }

    // MARK: - Push Relay

    /// A server's relay webhook. Its tokens are secrets, so it lives in the Keychain, and it syncs
    /// through iCloud Keychain so every device of the user joins the same webhook.
    public func loadRelayWebhook(for serverID: UUID) -> PushRelayWebhook? {
        let account = relayWebhookPrefix + serverID.uuidString
        // The defaults copy is for tests, and unsigned simulator or Mac builds where the Keychain
        // refuses writes.
        guard let data = loadKeychainData(account: account) ?? defaults.data(forKey: account) else {
            return nil
        }
        return try? JSONDecoder().decode(PushRelayWebhook.self, from: data)
    }

    public func saveRelayWebhook(_ webhook: PushRelayWebhook, for serverID: UUID) {
        let account = relayWebhookPrefix + serverID.uuidString
        guard let data = try? JSONEncoder().encode(webhook) else { return }
        if !useKeychain {
            defaults.set(data, forKey: account)
            return
        }
        // Remove every copy first, the iCloud one included: a stale synced copy would otherwise
        // shadow a local one written while iCloud sync is off.
        deleteKeychainData(account: account, includeSynchronizable: true)
        let saved = saveKeychainData(data, account: account, synchronizable: isICloudSyncEnabled)
        #if targetEnvironment(simulator) || os(macOS)
        if saved {
            defaults.removeObject(forKey: account)
        } else {
            defaults.set(data, forKey: account)
        }
        #else
        _ = saved
        #endif
    }

    /// Removes a server's relay webhook. By default the iCloud copy goes too, so the user's other
    /// devices stop listening on their next refresh.
    public func deleteRelayWebhook(for serverID: UUID, includeICloud: Bool = true) {
        let account = relayWebhookPrefix + serverID.uuidString
        deleteKeychainData(account: account, includeSynchronizable: includeICloud)
        defaults.removeObject(forKey: account)
    }

    /// The user's message channels, sorted by name. Each is a relay webhook record with a channel
    /// name, so this lists those records: in the Keychain, and in the defaults copy that tests and
    /// unsigned builds use.
    public func loadMessageChannels() -> [MessageChannel] {
        var accounts = Set(defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix(relayWebhookPrefix) })
        if useKeychain, keychainDataReader == nil {
            var query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
                kSecReturnAttributes as String: true,
                kSecMatchLimit as String: kSecMatchLimitAll,
            ]
            #if os(macOS)
            query[kSecUseDataProtectionKeychain as String] = true
            #endif
            var result: AnyObject?
            if SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
               let items = result as? [[String: Any]]
            {
                for item in items {
                    if let account = item[kSecAttrAccount as String] as? String, account.hasPrefix(relayWebhookPrefix) {
                        accounts.insert(account)
                    }
                }
            }
        }
        return accounts.compactMap { account -> MessageChannel? in
            guard let id = UUID(uuidString: String(account.dropFirst(relayWebhookPrefix.count))),
                  let webhook = loadRelayWebhook(for: id),
                  webhook.channelName != nil
            else {
                return nil
            }
            return MessageChannel(id: id, webhook: webhook)
        }
        .sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id.uuidString < $1.id.uuidString : order == .orderedAscending
        }
    }

    private var relayShownItemQuery: [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrGeneric as String: Data(relayShownAccount.utf8),
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
        ]
        #if os(macOS)
        query[kSecUseDataProtectionKeychain as String] = true
        #endif
        return query
    }

    /// With `deletingUndecodable`, items that cannot be read (left by another build, or damaged)
    /// are deleted, so they do not pile up in the Keychain.
    private func loadRelayShownItems(deletingUndecodable: Bool = false) -> [(account: String, push: RelayShownPush)] {
        guard useKeychain else { return [] }
        var query = relayShownItemQuery
        query[kSecReturnAttributes as String] = true
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitAll
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let items = result as? [[String: Any]]
        else { return [] }

        return items.compactMap { item in
            guard let account = item[kSecAttrAccount as String] as? String else { return nil }
            guard let data = item[kSecValueData as String] as? Data,
                  let push = try? JSONDecoder().decode(RelayShownPush.self, from: data)
            else {
                if deletingUndecodable {
                    deleteKeychainData(account: account, includeSynchronizable: false)
                }
                return nil
            }
            return (account, push)
        }.sorted { $0.push.date < $1.push.date }
    }

    private func decodeRelayShownPushes(_ data: Data?) -> [RelayShownPush] {
        guard let data else { return [] }
        return (try? JSONDecoder().decode([RelayShownPush].self, from: data)) ?? []
    }

    /// Nothing writes the pre-upgrade Keychain array any more. Its entries move to one item each,
    /// which the usual pruning ages out, and then the array goes. Deleting it by age instead could
    /// drop a relay resolve that a poll after a long gap still needs to see. An array that cannot
    /// be read is deleted as is. Each entry's item is named after its content, so a retry after a
    /// partial copy, or the app and the extension migrating at once, never adds it twice.
    /// Returns what is left of the array: nothing once it has moved.
    private func migrateLegacyRelayShownPushes() -> [RelayShownPush] {
        guard useKeychain, let legacyData = loadKeychainData(account: relayShownAccount) else { return [] }
        let legacy = decodeRelayShownPushes(legacyData)
        // Sorted keys, so the app and the extension name the same entry the same way.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        for push in legacy {
            guard let data = try? encoder.encode(push) else { return legacy }
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            var item = relayShownItemQuery
            item[kSecAttrAccount as String] = "\(relayShownAccount).legacy.\(digest)"
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            item[kSecValueData as String] = data
            // Keep the array if an entry could not be copied, so nothing is lost; try again next time.
            let status = SecItemAdd(item as CFDictionary, nil)
            guard status == errSecSuccess || status == errSecDuplicateItem else { return legacy }
        }
        deleteKeychainData(account: relayShownAccount, includeSynchronizable: false)
        return []
    }

    /// Recent pushes shown by the notification extension, ordered by send time.
    public func loadRelayShownPushes() -> [RelayShownPush] {
        let legacy = migrateLegacyRelayShownPushes()
        let local = decodeRelayShownPushes(defaults.data(forKey: relayShownAccount))
        var pushes: [RelayShownPush] = []
        // After a partial migration an entry is both in the array and in its own item.
        for push in (legacy + local + loadRelayShownItems().map(\.push)).sorted(by: { $0.date < $1.date })
        where !pushes.contains(push) {
            pushes.append(push)
        }
        guard let newest = pushes.last else { return [] }
        let cutoff = newest.date.addingTimeInterval(-2 * 24 * 3600)
        return Array(pushes.filter { $0.date >= cutoff }.suffix(100))
    }

    public func recordRelayShownPush(_ push: RelayShownPush) {
        let cutoff = push.date.addingTimeInterval(-2 * 24 * 3600)
        if useKeychain, let data = try? JSONEncoder().encode(push) {
            var item = relayShownItemQuery
            item[kSecAttrAccount as String] = "\(relayShownAccount).\(UUID().uuidString)"
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            item[kSecValueData as String] = data
            if SecItemAdd(item as CFDictionary, nil) == errSecSuccess {
                let items = loadRelayShownItems(deletingUndecodable: true)
                let retainedAccounts = Set(items.filter { $0.push.date >= cutoff }.suffix(100).map(\.account))
                for item in items where !retainedAccounts.contains(item.account) {
                    deleteKeychainData(account: item.account, includeSynchronizable: false)
                }
                return
            }
        }

        withNotificationState {
            var local = decodeRelayShownPushes(defaults.data(forKey: relayShownAccount)).filter { $0.date >= cutoff }
            local.append(push)
            if let data = try? JSONEncoder().encode(Array(local.suffix(100))) {
                defaults.set(data, forKey: relayShownAccount)
            }
        }
    }

    /// Deletes only the observed items for removed servers. A push recorded by the extension
    /// under a different account during this lookup is unaffected.
    public func pruneRelayShownPushes(keepingServerIDs allowedServerIDs: Set<String>) {
        withNotificationState {
            for item in loadRelayShownItems(deletingUndecodable: true) where !allowedServerIDs.contains(item.push.serverID) {
                deleteKeychainData(account: item.account, includeSynchronizable: false)
            }

            // The pre-upgrade Keychain array and the local fallback have no cross-process writer.
            let legacyData = loadKeychainData(account: relayShownAccount)
            let localData = defaults.data(forKey: relayShownAccount)
            for (data, inKeychain) in [(legacyData, true), (localData, false)] {
                let existing = decodeRelayShownPushes(data)
                let kept = existing.filter { allowedServerIDs.contains($0.serverID) }
                if kept.isEmpty {
                    if inKeychain {
                        if data != nil { deleteKeychainData(account: relayShownAccount, includeSynchronizable: false) }
                    } else {
                        defaults.removeObject(forKey: relayShownAccount)
                    }
                } else if kept.count != existing.count, let data = try? JSONEncoder().encode(kept) {
                    if inKeychain {
                        var query = relayShownItemQuery
                        query.removeValue(forKey: kSecAttrGeneric as String)
                        query[kSecAttrAccount as String] = relayShownAccount
                        SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
                    } else {
                        defaults.set(data, forKey: relayShownAccount)
                    }
                }
            }
        }
    }

    /// This install's relay registration. Kept on this device only: it survives a reinstall,
    /// so the relay keeps its webhooks, but never moves to another device through a backup.
    public func loadRelayDevice() -> PushRelayDevice? {
        guard let data = loadKeychainData(account: relayDeviceAccount)
            ?? defaults.data(forKey: relayDeviceAccount)
        else {
            return nil
        }
        return try? JSONDecoder().decode(PushRelayDevice.self, from: data)
    }

    public func saveRelayDevice(_ device: PushRelayDevice) {
        guard let data = try? JSONEncoder().encode(device) else { return }
        if !useKeychain {
            defaults.set(data, forKey: relayDeviceAccount)
            return
        }
        let saved = saveKeychainData(data, account: relayDeviceAccount, synchronizable: false, thisDeviceOnly: true)
        #if targetEnvironment(simulator) || os(macOS)
        if saved {
            defaults.removeObject(forKey: relayDeviceAccount)
        } else {
            defaults.set(data, forKey: relayDeviceAccount)
        }
        #else
        _ = saved
        #endif
    }

    public func deleteRelayDevice() {
        deleteKeychainData(account: relayDeviceAccount, includeSynchronizable: false)
        defaults.removeObject(forKey: relayDeviceAccount)
    }

    public func loadPushRelayState() -> PushRelayState {
        guard let data = defaults.data(forKey: relayStateKey),
              let state = try? JSONDecoder().decode(PushRelayState.self, from: data)
        else {
            return PushRelayState()
        }
        return state
    }

    public func savePushRelayState(_ state: PushRelayState) {
        if let data = try? JSONEncoder().encode(state) {
            defaults.set(data, forKey: relayStateKey)
        }
    }

    // MARK: - Pro Entitlement Cache (Shared with WidgetKit via Keychain Access Group)

    public func loadProEntitlement() -> ProEntitlementStatus {
        if let data = loadKeychainData(account: proEntitlementAccount),
           let status = try? JSONDecoder().decode(ProEntitlementStatus.self, from: data)
        {
            return status
        }
        if let data = defaults.data(forKey: proEntitlementAccount),
           let status = try? JSONDecoder().decode(ProEntitlementStatus.self, from: data)
        {
            return status
        }
        return .free
    }

    public func saveProEntitlement(_ status: ProEntitlementStatus) {
        guard let data = try? JSONEncoder().encode(status) else { return }
        saveKeychainData(data, account: proEntitlementAccount)
        defaults.set(data, forKey: proEntitlementAccount)
    }
}
