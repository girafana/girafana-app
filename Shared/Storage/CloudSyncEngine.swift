import Foundation

/// Abstraction over `NSUbiquitousKeyValueStore` so iCloud sync merge logic can be unit-tested deterministically.
public protocol CloudKVStore: AnyObject, Sendable {
    func data(forKey key: String) -> Data?
    func set(_ value: Data?, forKey key: String)
    @discardableResult func synchronize() -> Bool
}

public final class UbiquitousCloudKVStore: CloudKVStore, @unchecked Sendable {
    public static let shared = UbiquitousCloudKVStore()

    private let store: NSUbiquitousKeyValueStore

    public init(store: NSUbiquitousKeyValueStore = .default) {
        self.store = store
    }

    public func data(forKey key: String) -> Data? {
        store.data(forKey: key)
    }

    public func set(_ value: Data?, forKey key: String) {
        if let value {
            store.set(value, forKey: key)
        } else {
            store.removeObject(forKey: key)
        }
    }

    @discardableResult
    public func synchronize() -> Bool {
        store.synchronize()
    }
}

public final class InMemoryCloudKVStore: CloudKVStore, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: Data] = [:]

    public init() {}

    public func data(forKey key: String) -> Data? {
        lock.withLock { storage[key] }
    }

    public func set(_ value: Data?, forKey key: String) {
        lock.withLock {
            if let value {
                storage[key] = value
            } else {
                storage.removeValue(forKey: key)
            }
        }
    }

    @discardableResult
    public func synchronize() -> Bool { true }
}

public struct CloudSyncMergeResult: Equatable, Sendable {
    public let didChangeLocalState: Bool
    public let didPushToCloud: Bool
    public let syncedServerCount: Int
    public let addedServerIDs: [UUID]
    public let removedServerIDs: [UUID]

    public static let unchanged = CloudSyncMergeResult(
        didChangeLocalState: false,
        didPushToCloud: false,
        syncedServerCount: 0,
        addedServerIDs: [],
        removedServerIDs: []
    )
}

/// Syncs real Grafana server profiles, favorite dashboards, and pinned widget panels via
/// `NSUbiquitousKeyValueStore` (while secrets sync separately via Apple iCloud Keychain in `CredentialStore`).
///
/// Device-local state (active server selection, Demo server, DisplayPreferences, LocalLayoutPreferences)
/// is intentionally excluded from sync so Mac, iPhone, and iPad each keep their own viewing ergonomics.
public final class CloudSyncEngine: @unchecked Sendable {
    public static let shared = CloudSyncEngine()

    private let store: CredentialStore
    private let cloud: CloudKVStore
    private let lock = NSLock()

    private let serversCloudKey = "girafana.icloud.servers.v1"
    private let favoritesCloudKey = "girafana.icloud.favorites.v1"
    private let pinnedPanelsCloudKey = "girafana.icloud.pinnedPanels.v1"
    private let pinnedDashboardsCloudKey = "girafana.icloud.pinnedDashboards.v1"
    private let localMetaKey = "girafana.icloud.localMetadata.v1"
    private let tombstoneRetentionSeconds: TimeInterval = 90 * 24 * 3600

    private struct SyncedServerRecord: Codable, Equatable {
        var profile: ServerProfile
        var updatedAt: Date
    }

    private struct SyncedServersPayload: Codable, Equatable {
        var records: [String: SyncedServerRecord] = [:]
        var tombstones: [String: Date] = [:]
    }

    private struct SyncedFavoritesEntry: Codable, Equatable {
        var dashboardUIDs: [String]
        var updatedAt: Date
    }

    private struct SyncedFavoritesPayload: Codable, Equatable {
        var byServer: [String: SyncedFavoritesEntry] = [:]
    }

    private struct SyncedPinnedPanelsPayload: Codable, Equatable {
        var panels: [PinnedPanelConfig] = []
        var updatedAt: Date = .distantPast
    }

    private struct SyncedPinnedDashboardsPayload: Codable, Equatable {
        var dashboards: [PinnedDashboardConfig] = []
        var updatedAt: Date = .distantPast
    }

    private struct LocalSyncMetadata: Codable, Equatable {
        var serverUpdatedAt: [String: Date] = [:]
        var serverTombstones: [String: Date] = [:]
        var favoritesUpdatedAt: [String: Date] = [:]
        var pinnedPanelsUpdatedAt: Date?
        var pinnedDashboardsUpdatedAt: Date?
    }

    public init(
        store: CredentialStore = .shared,
        cloud: CloudKVStore = UbiquitousCloudKVStore.shared
    ) {
        self.store = store
        self.cloud = cloud
    }

    public var isEnabled: Bool {
        store.isICloudSyncEnabled
    }

    @discardableResult
    public func setEnabled(_ enabled: Bool, at now: Date = Date()) -> CloudSyncMergeResult {
        store.isICloudSyncEnabled = enabled
        if enabled {
            store.migrateSecretsToICloudKeychain()
            return syncNow(at: now)
        }
        return .unchanged
    }

    // MARK: - Local Mutation Recording

    public func recordServerUpsert(_ profile: ServerProfile, at now: Date = Date()) {
        guard !profile.isDemo else { return }
        lock.withLock {
            var meta = loadLocalMeta()
            let key = profile.id.uuidString
            meta.serverUpdatedAt[key] = now
            meta.serverTombstones.removeValue(forKey: key)
            saveLocalMeta(meta)
        }
        if store.isICloudSyncEnabled {
            _ = syncNow(at: now)
        }
    }

    public func recordServerRemoval(id: UUID, at now: Date = Date()) {
        guard id != ServerProfile.demoServerID else { return }
        lock.withLock {
            var meta = loadLocalMeta()
            let key = id.uuidString
            meta.serverUpdatedAt.removeValue(forKey: key)
            meta.favoritesUpdatedAt.removeValue(forKey: key)
            meta.serverTombstones[key] = now
            saveLocalMeta(meta)
        }
        if store.isICloudSyncEnabled {
            _ = syncNow(at: now)
        }
    }

    public func recordFavoritesChange(for serverID: UUID, at now: Date = Date()) {
        guard serverID != ServerProfile.demoServerID else { return }
        lock.withLock {
            var meta = loadLocalMeta()
            meta.favoritesUpdatedAt[serverID.uuidString] = now
            saveLocalMeta(meta)
        }
        if store.isICloudSyncEnabled {
            _ = syncNow(at: now)
        }
    }

    public func recordPinnedPanelsChange(at now: Date = Date()) {
        lock.withLock {
            var meta = loadLocalMeta()
            meta.pinnedPanelsUpdatedAt = now
            saveLocalMeta(meta)
        }
        if store.isICloudSyncEnabled {
            _ = syncNow(at: now)
        }
    }

    public func recordPinnedDashboardsChange(at now: Date = Date()) {
        lock.withLock {
            var meta = loadLocalMeta()
            meta.pinnedDashboardsUpdatedAt = now
            saveLocalMeta(meta)
        }
        if store.isICloudSyncEnabled {
            _ = syncNow(at: now)
        }
    }

    // MARK: - Two-Way Merge & Sync

    @discardableResult
    public func syncNow(at now: Date = Date()) -> CloudSyncMergeResult {
        guard store.isICloudSyncEnabled else { return .unchanged }

        return lock.withLock {
            _ = cloud.synchronize()

            var meta = loadLocalMeta()
            var didChangeLocal = false
            var didPushCloud = false

            // 1. Merge real server profiles (with tombstones) atomically under the store's
            //    registry lock so concurrent MainActor edits/deletes are never lost between
            //    `loadServers()` and `applySyncedServers(...)`.
            let existingCloudServers: SyncedServersPayload = decodeCloud(forKey: serversCloudKey) ?? SyncedServersPayload()
            var mergedRecords: [String: SyncedServerRecord] = [:]
            var mergedTombstones: [String: Date] = [:]
            var removedIDs: Set<UUID> = []
            var addedIDs: [UUID] = []
            var orderedMergedServers: [ServerProfile] = []
            let cutoff = now.addingTimeInterval(-tombstoneRetentionSeconds)

            store.withRegistryState {
                let localRealServers = store.loadServers().filter { !$0.isDemo }
                let localByKey = Dictionary(uniqueKeysWithValues: localRealServers.map { ($0.id.uuidString, $0) })

                var allServerKeys = Set(localByKey.keys)
                allServerKeys.formUnion(existingCloudServers.records.keys)
                allServerKeys.formUnion(meta.serverTombstones.keys)
                allServerKeys.formUnion(existingCloudServers.tombstones.keys)

                for key in allServerKeys {
                    let localProfile = localByKey[key]
                    let cloudRecord = existingCloudServers.records[key]

                    let localUpdatedAt: Date? = {
                        guard localProfile != nil else { return nil }
                        if let ts = meta.serverUpdatedAt[key] { return ts }
                        // First-time local server with no timestamp yet: seed with `now` so it uploads cleanly
                        return now
                    }()

                    let latestDelete = maxDate(meta.serverTombstones[key], existingCloudServers.tombstones[key])
                    let latestUpdate = maxDate(localUpdatedAt, cloudRecord?.updatedAt)

                    if let del = latestDelete, latestUpdate == nil || del >= latestUpdate! {
                        if del >= cutoff {
                            mergedTombstones[key] = del
                        }
                        meta.serverUpdatedAt.removeValue(forKey: key)
                        meta.favoritesUpdatedAt.removeValue(forKey: key)
                        if let localProfile {
                            removedIDs.insert(localProfile.id)
                        }
                        continue
                    }

                    // Server is alive: pick newer between local and cloud
                    if let cloudRecord, let localProfile, let localTS = localUpdatedAt {
                        if cloudRecord.updatedAt > localTS {
                            mergedRecords[key] = cloudRecord
                            meta.serverUpdatedAt[key] = cloudRecord.updatedAt
                            if cloudRecord.profile != localProfile {
                                didChangeLocal = true
                            }
                        } else {
                            mergedRecords[key] = SyncedServerRecord(profile: localProfile, updatedAt: localTS)
                            meta.serverUpdatedAt[key] = localTS
                        }
                    } else if let cloudRecord {
                        mergedRecords[key] = cloudRecord
                        meta.serverUpdatedAt[key] = cloudRecord.updatedAt
                        addedIDs.append(cloudRecord.profile.id)
                        didChangeLocal = true
                    } else if let localProfile, let localTS = localUpdatedAt {
                        mergedRecords[key] = SyncedServerRecord(profile: localProfile, updatedAt: localTS)
                        meta.serverUpdatedAt[key] = localTS
                    }
                }

                meta.serverTombstones = mergedTombstones

                // Preserve local ordering for existing servers, append newly synced servers sorted by name
                var seenKeys: Set<String> = []
                for local in localRealServers {
                    let key = local.id.uuidString
                    if let record = mergedRecords[key] {
                        orderedMergedServers.append(record.profile)
                        seenKeys.insert(key)
                    }
                }
                let newlyAdded = mergedRecords
                    .filter { !seenKeys.contains($0.key) }
                    .values
                    .map(\.profile)
                    .sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
                orderedMergedServers.append(contentsOf: newlyAdded)

                if !removedIDs.isEmpty || orderedMergedServers != localRealServers {
                    didChangeLocal = true
                    store.applySyncedServers(orderedMergedServers, removedIDs: removedIDs)
                }
            }

            let nextCloudServers = SyncedServersPayload(records: mergedRecords, tombstones: mergedTombstones)
            if nextCloudServers != existingCloudServers {
                encodeCloud(nextCloudServers, forKey: serversCloudKey)
                didPushCloud = true
            }

            // 2. Merge favorites per surviving real server
            let aliveKeys = Set(mergedRecords.keys)
            let existingCloudFavs: SyncedFavoritesPayload = decodeCloud(forKey: favoritesCloudKey) ?? SyncedFavoritesPayload()
            var mergedFavs: [String: SyncedFavoritesEntry] = [:]

            for key in aliveKeys {
                guard let serverID = UUID(uuidString: key) else { continue }
                let localFavs = store.loadFavorites(for: serverID)
                let localTS = meta.favoritesUpdatedAt[key]
                let cloudEntry = existingCloudFavs.byServer[key]

                if let cloudEntry {
                    if localTS == nil || cloudEntry.updatedAt > localTS! {
                        let cloudSet = Set(cloudEntry.dashboardUIDs)
                        if cloudSet != localFavs {
                            store.saveFavorites(cloudSet, for: serverID)
                            didChangeLocal = true
                        }
                        meta.favoritesUpdatedAt[key] = cloudEntry.updatedAt
                        mergedFavs[key] = SyncedFavoritesEntry(
                            dashboardUIDs: Array(cloudSet).sorted(),
                            updatedAt: cloudEntry.updatedAt
                        )
                    } else {
                        let effectiveTS = localTS ?? now
                        meta.favoritesUpdatedAt[key] = effectiveTS
                        mergedFavs[key] = SyncedFavoritesEntry(
                            dashboardUIDs: Array(localFavs).sorted(),
                            updatedAt: effectiveTS
                        )
                    }
                } else if !localFavs.isEmpty || localTS != nil {
                    let effectiveTS = localTS ?? now
                    meta.favoritesUpdatedAt[key] = effectiveTS
                    mergedFavs[key] = SyncedFavoritesEntry(
                        dashboardUIDs: Array(localFavs).sorted(),
                        updatedAt: effectiveTS
                    )
                }
            }

            let nextCloudFavs = SyncedFavoritesPayload(byServer: mergedFavs)
            if nextCloudFavs != existingCloudFavs {
                encodeCloud(nextCloudFavs, forKey: favoritesCloudKey)
                didPushCloud = true
            }

            // 3. Merge pinned widget panels (non-demo only; local Demo pins stay untouched)
            let allLocalPins = store.loadPinnedPanels()
            let localDemoPins = allLocalPins.filter { $0.serverID == ServerProfile.demoServerID }
            let localRealPins = allLocalPins.filter { pin in
                guard pin.serverID != ServerProfile.demoServerID else { return false }
                if let sid = pin.serverID, mergedTombstones[sid.uuidString] != nil {
                    return false
                }
                return true
            }

            let existingCloudPins: SyncedPinnedPanelsPayload? = decodeCloud(forKey: pinnedPanelsCloudKey)
            var nextCloudPins = existingCloudPins

            if let cloudPins = existingCloudPins {
                let filteredCloudPins = cloudPins.panels.filter { pin in
                    guard pin.serverID != ServerProfile.demoServerID else { return false }
                    if let sid = pin.serverID, mergedTombstones[sid.uuidString] != nil {
                        return false
                    }
                    return true
                }
                let localPinTS = meta.pinnedPanelsUpdatedAt
                if localPinTS == nil || cloudPins.updatedAt > localPinTS! {
                    let desiredLocal = filteredCloudPins + localDemoPins
                    if desiredLocal != allLocalPins {
                        store.savePinnedPanels(desiredLocal)
                        didChangeLocal = true
                    }
                    meta.pinnedPanelsUpdatedAt = cloudPins.updatedAt
                    if filteredCloudPins != cloudPins.panels {
                        nextCloudPins = SyncedPinnedPanelsPayload(panels: filteredCloudPins, updatedAt: cloudPins.updatedAt)
                    }
                } else {
                    let desiredLocal = localRealPins + localDemoPins
                    if desiredLocal != allLocalPins {
                        store.savePinnedPanels(desiredLocal)
                        didChangeLocal = true
                    }
                    let effectiveTS = localPinTS ?? now
                    meta.pinnedPanelsUpdatedAt = effectiveTS
                    nextCloudPins = SyncedPinnedPanelsPayload(panels: localRealPins, updatedAt: effectiveTS)
                }
            } else if !localRealPins.isEmpty || meta.pinnedPanelsUpdatedAt != nil {
                let effectiveTS = meta.pinnedPanelsUpdatedAt ?? now
                meta.pinnedPanelsUpdatedAt = effectiveTS
                nextCloudPins = SyncedPinnedPanelsPayload(panels: localRealPins, updatedAt: effectiveTS)
            }

            if let nextCloudPins, nextCloudPins != existingCloudPins {
                encodeCloud(nextCloudPins, forKey: pinnedPanelsCloudKey)
                didPushCloud = true
            }

            // 4. Merge pinned sidebar dashboards (non-demo only; local Demo pins stay untouched)
            let allLocalDashPins = store.loadPinnedDashboards()
            let localDemoDashPins = allLocalDashPins.filter { $0.serverID == ServerProfile.demoServerID }
            let localRealDashPins = allLocalDashPins.filter { pin in
                guard pin.serverID != ServerProfile.demoServerID else { return false }
                if let sid = pin.serverID, mergedTombstones[sid.uuidString] != nil {
                    return false
                }
                return true
            }

            let existingCloudDashPins: SyncedPinnedDashboardsPayload? = decodeCloud(forKey: pinnedDashboardsCloudKey)
            var nextCloudDashPins = existingCloudDashPins

            if let cloudDashPins = existingCloudDashPins {
                let filteredCloudDashPins = cloudDashPins.dashboards.filter { pin in
                    guard pin.serverID != ServerProfile.demoServerID else { return false }
                    if let sid = pin.serverID, mergedTombstones[sid.uuidString] != nil {
                        return false
                    }
                    return true
                }
                let localDashPinTS = meta.pinnedDashboardsUpdatedAt
                if localDashPinTS == nil || cloudDashPins.updatedAt > localDashPinTS! {
                    let desiredLocal = filteredCloudDashPins + localDemoDashPins
                    if desiredLocal != allLocalDashPins {
                        store.savePinnedDashboards(desiredLocal)
                        didChangeLocal = true
                    }
                    meta.pinnedDashboardsUpdatedAt = cloudDashPins.updatedAt
                    if filteredCloudDashPins != cloudDashPins.dashboards {
                        nextCloudDashPins = SyncedPinnedDashboardsPayload(dashboards: filteredCloudDashPins, updatedAt: cloudDashPins.updatedAt)
                    }
                } else {
                    let desiredLocal = localRealDashPins + localDemoDashPins
                    if desiredLocal != allLocalDashPins {
                        store.savePinnedDashboards(desiredLocal)
                        didChangeLocal = true
                    }
                    let effectiveTS = localDashPinTS ?? now
                    meta.pinnedDashboardsUpdatedAt = effectiveTS
                    nextCloudDashPins = SyncedPinnedDashboardsPayload(dashboards: localRealDashPins, updatedAt: effectiveTS)
                }
            } else if !localRealDashPins.isEmpty || meta.pinnedDashboardsUpdatedAt != nil {
                let effectiveTS = meta.pinnedDashboardsUpdatedAt ?? now
                meta.pinnedDashboardsUpdatedAt = effectiveTS
                nextCloudDashPins = SyncedPinnedDashboardsPayload(dashboards: localRealDashPins, updatedAt: effectiveTS)
            }

            if let nextCloudDashPins, nextCloudDashPins != existingCloudDashPins {
                encodeCloud(nextCloudDashPins, forKey: pinnedDashboardsCloudKey)
                didPushCloud = true
            }

            saveLocalMeta(meta)

            if didPushCloud {
                _ = cloud.synchronize()
            }

            return CloudSyncMergeResult(
                didChangeLocalState: didChangeLocal,
                didPushToCloud: didPushCloud,
                syncedServerCount: orderedMergedServers.count,
                addedServerIDs: addedIDs,
                removedServerIDs: Array(removedIDs)
            )
        }
    }

    // MARK: - Helpers

    private func loadLocalMeta() -> LocalSyncMetadata {
        guard let data = store.loadSyncMetadataData(forKey: localMetaKey),
              let meta = try? JSONDecoder().decode(LocalSyncMetadata.self, from: data)
        else {
            return LocalSyncMetadata()
        }
        return meta
    }

    private func saveLocalMeta(_ meta: LocalSyncMetadata) {
        if let data = try? JSONEncoder().encode(meta) {
            store.saveSyncMetadataData(data, forKey: localMetaKey)
        }
    }

    private func decodeCloud<T: Decodable>(forKey key: String) -> T? {
        guard let data = cloud.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    private func encodeCloud<T: Encodable>(_ value: T, forKey key: String) {
        if let data = try? JSONEncoder().encode(value) {
            cloud.set(data, forKey: key)
        }
    }

    private func maxDate(_ lhs: Date?, _ rhs: Date?) -> Date? {
        switch (lhs, rhs) {
        case let (a?, b?): return max(a, b)
        case let (a?, nil): return a
        case let (nil, b?): return b
        case (nil, nil): return nil
        }
    }
}
