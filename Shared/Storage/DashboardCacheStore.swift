import CryptoKit
import Foundation

/// Snapshot of a loaded dashboard (document, parsed panel data, variables, and timestamp) so
/// switching dashboards or relaunching the app renders immediately without a blank flash while a
/// background refresh fetches fresh data from Grafana.
public struct CachedDashboardState: Codable, Sendable {
    public let serverID: UUID?
    public let dashboardUID: String
    public let document: DashboardDocument
    public var panelData: [Int: PanelRenderData]
    public var variableValues: [String: String]
    public var dynamicVariableOptions: [String: [String]]
    public var timeRange: TimeRangePreset
    public var loadDurationMs: Int?
    public var updatedAt: Date

    public init(
        serverID: UUID?,
        dashboardUID: String,
        document: DashboardDocument,
        panelData: [Int: PanelRenderData],
        variableValues: [String: String],
        dynamicVariableOptions: [String: [String]],
        timeRange: TimeRangePreset,
        loadDurationMs: Int?,
        updatedAt: Date
    ) {
        self.serverID = serverID
        self.dashboardUID = dashboardUID
        self.document = document
        self.panelData = panelData
        self.variableValues = variableValues
        self.dynamicVariableOptions = dynamicVariableOptions
        self.timeRange = timeRange
        self.loadDurationMs = loadDurationMs
        self.updatedAt = updatedAt
    }
}

/// Cached dashboard and datasource lists for a single Grafana server so the list pane populates
/// immediately on launch or server switch while fresh metadata loads in the background.
public struct CachedServerCatalog: Codable, Sendable {
    public let serverID: UUID
    public let dashboards: [DashboardSummary]
    public let datasources: [DatasourceInfo]
    public let updatedAt: Date

    public init(
        serverID: UUID,
        dashboards: [DashboardSummary],
        datasources: [DatasourceInfo],
        updatedAt: Date
    ) {
        self.serverID = serverID
        self.dashboards = dashboards
        self.datasources = datasources
        self.updatedAt = updatedAt
    }
}

/// Background-thread disk cache for dashboard catalogs and rendered dashboard snapshots.
/// All JSON encoding, decoding, and file I/O execute off `@MainActor` inside this actor.
public actor DashboardCacheStore {
    public static let shared = DashboardCacheStore()

    private let baseDirectory: URL
    private let maxDiskDashboards: Int
    private var directoryReady = false

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        encoder.nonConformingFloatEncodingStrategy = .convertToString(
            positiveInfinity: "Inf",
            negativeInfinity: "-Inf",
            nan: "NaN"
        )
        return encoder
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        decoder.nonConformingFloatDecodingStrategy = .convertFromString(
            positiveInfinity: "Inf",
            negativeInfinity: "-Inf",
            nan: "NaN"
        )
        return decoder
    }

    public init(directory: URL? = nil, maxDiskDashboards: Int = 50) {
        if let directory {
            self.baseDirectory = directory
        } else {
            let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.baseDirectory = caches
                .appendingPathComponent("GirafanaCache", isDirectory: true)
                .appendingPathComponent("v1", isDirectory: true)
        }
        self.maxDiskDashboards = max(1, maxDiskDashboards)
    }

    // MARK: - Server Catalogs

    public func loadCatalog(for serverID: UUID) -> CachedServerCatalog? {
        let url = catalogURL(for: serverID)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? Self.makeDecoder().decode(CachedServerCatalog.self, from: data)
    }

    public func saveCatalog(_ catalog: CachedServerCatalog) {
        ensureDirectory()
        guard let data = try? Self.makeEncoder().encode(catalog) else { return }
        let url = catalogURL(for: catalog.serverID)
        try? data.write(to: url, options: .atomic)
    }

    // MARK: - Dashboard Snapshots

    public func loadDashboard(uid: String, serverID: UUID?) -> CachedDashboardState? {
        let url = dashboardURL(uid: uid, serverID: serverID)
        guard let data = try? Data(contentsOf: url) else { return nil }
        guard let snapshot = try? Self.makeDecoder().decode(CachedDashboardState.self, from: data) else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        // Touch modification date so frequently viewed dashboards survive LRU eviction.
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        return snapshot
    }

    public func saveDashboard(_ snapshot: CachedDashboardState) {
        ensureDirectory()
        guard let data = try? Self.makeEncoder().encode(snapshot) else { return }
        let url = dashboardURL(uid: snapshot.dashboardUID, serverID: snapshot.serverID)
        try? data.write(to: url, options: .atomic)
        pruneExcessDashboardFiles()
    }

    /// Loads up to `limit` most recently accessed dashboard snapshots for a server so the L1
    /// in-memory cache can be warmed on a background thread without touching `@MainActor`.
    public func loadRecentDashboards(for serverID: UUID, limit: Int) -> [CachedDashboardState] {
        guard limit > 0 else { return [] }
        let prefix = "dash_\(serverToken(for: serverID))_"
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: baseDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        let matching = entries
            .filter { $0.lastPathComponent.hasPrefix(prefix) && $0.pathExtension == "json" }
            .sorted { lhs, rhs in
                let lDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let rDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return lDate > rDate
            }

        let decoder = Self.makeDecoder()
        var loaded: [CachedDashboardState] = []
        loaded.reserveCapacity(min(limit, matching.count))
        for url in matching.prefix(limit) {
            guard let data = try? Data(contentsOf: url),
                  let snapshot = try? decoder.decode(CachedDashboardState.self, from: data)
            else { continue }
            loaded.append(snapshot)
        }
        return loaded
    }

    // MARK: - Invalidation & Pruning

    public func clear(for serverID: UUID? = nil) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: baseDirectory, includingPropertiesForKeys: nil) else {
            return
        }
        if let serverID {
            let token = serverToken(for: serverID)
            let dashPrefix = "dash_\(token)_"
            let catalogName = "catalog_\(token).json"
            for url in entries {
                let name = url.lastPathComponent
                if name == catalogName || name.hasPrefix(dashPrefix) {
                    try? fm.removeItem(at: url)
                }
            }
        } else {
            for url in entries {
                try? fm.removeItem(at: url)
            }
        }
    }

    public func prune(keepingServerIDs validServerIDs: Set<UUID>) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: baseDirectory, includingPropertiesForKeys: nil) else {
            return
        }
        let validTokens = Set(validServerIDs.map(\.uuidString))
        for url in entries {
            let name = url.lastPathComponent
            if name.hasPrefix("catalog_"), name.hasSuffix(".json") {
                let token = String(name.dropFirst("catalog_".count).dropLast(".json".count))
                if !validTokens.contains(token) {
                    try? fm.removeItem(at: url)
                }
            } else if name.hasPrefix("dash_") {
                let rest = name.dropFirst("dash_".count)
                if let sep = rest.firstIndex(of: "_") {
                    let token = String(rest[..<sep])
                    if token != "default" && !validTokens.contains(token) {
                        try? fm.removeItem(at: url)
                    }
                }
            }
        }
    }

    // MARK: - Helpers

    private func ensureDirectory() {
        guard !directoryReady else { return }
        try? FileManager.default.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        directoryReady = true
    }

    private func serverToken(for serverID: UUID?) -> String {
        serverID?.uuidString ?? "default"
    }

    private func catalogURL(for serverID: UUID) -> URL {
        baseDirectory.appendingPathComponent("catalog_\(serverToken(for: serverID)).json", isDirectory: false)
    }

    private func dashboardURL(uid: String, serverID: UUID?) -> URL {
        let digest = SHA256.hash(data: Data(uid.utf8))
        let hex = digest.prefix(16).map { String(format: "%02x", $0) }.joined()
        return baseDirectory.appendingPathComponent("dash_\(serverToken(for: serverID))_\(hex).json", isDirectory: false)
    }

    private func pruneExcessDashboardFiles() {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: baseDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        let dashFiles = entries.filter {
            $0.lastPathComponent.hasPrefix("dash_") && $0.pathExtension == "json"
        }
        guard dashFiles.count > maxDiskDashboards else { return }

        let sorted = dashFiles.sorted { lhs, rhs in
            let lDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let rDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return lDate > rDate
        }
        for stale in sorted.dropFirst(maxDiskDashboards) {
            try? fm.removeItem(at: stale)
        }
    }
}
