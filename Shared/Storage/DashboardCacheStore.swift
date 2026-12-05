import CryptoKit
import Foundation
import Security

public extension ServerProfile {
    /// Deterministic, secret-free fingerprint of the connection endpoint and auth shape.
    /// Changes whenever the URL, auth method, username, or TLS trust setting changes so
    /// cached snapshots from an older endpoint under the same UUID are never reused.
    var connectionFingerprint: String {
        let normalizedURL = normalizedBaseURL?.absoluteString ?? baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let user = username?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let raw = "\(normalizedURL)|\(authMethod.rawValue)|\(user)|\(allowInvalidTLS ? "1" : "0")"
        let digest = SHA256.hash(data: Data(raw.utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}

/// Snapshot of a loaded dashboard (document, parsed panel data, variables, and timestamps) so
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
    /// When the dashboard definition itself (`/api/dashboards/uid/...`) was last fetched, tracked
    /// separately from panel data `updatedAt` so periodic panel refreshes don't mask schema edits.
    public var documentFetchedAt: Date
    /// Connection fingerprint under which this snapshot was captured.
    public var connectionFingerprint: String?

    public init(
        serverID: UUID?,
        dashboardUID: String,
        document: DashboardDocument,
        panelData: [Int: PanelRenderData],
        variableValues: [String: String],
        dynamicVariableOptions: [String: [String]],
        timeRange: TimeRangePreset,
        loadDurationMs: Int?,
        updatedAt: Date,
        documentFetchedAt: Date? = nil,
        connectionFingerprint: String? = nil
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
        self.documentFetchedAt = documentFetchedAt ?? updatedAt
        self.connectionFingerprint = connectionFingerprint
    }

    private enum CodingKeys: String, CodingKey {
        case serverID, dashboardUID, document, panelData, variableValues
        case dynamicVariableOptions, timeRange, loadDurationMs, updatedAt
        case documentFetchedAt, connectionFingerprint
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        serverID = try c.decodeIfPresent(UUID.self, forKey: .serverID)
        dashboardUID = try c.decode(String.self, forKey: .dashboardUID)
        document = try c.decode(DashboardDocument.self, forKey: .document)
        panelData = try c.decode([Int: PanelRenderData].self, forKey: .panelData)
        variableValues = try c.decode([String: String].self, forKey: .variableValues)
        dynamicVariableOptions = try c.decode([String: [String]].self, forKey: .dynamicVariableOptions)
        timeRange = try c.decode(TimeRangePreset.self, forKey: .timeRange)
        loadDurationMs = try c.decodeIfPresent(Int.self, forKey: .loadDurationMs)
        updatedAt = try c.decode(Date.self, forKey: .updatedAt)
        documentFetchedAt = try c.decodeIfPresent(Date.self, forKey: .documentFetchedAt) ?? updatedAt
        connectionFingerprint = try c.decodeIfPresent(String.self, forKey: .connectionFingerprint)
    }

    /// Strips raw Loki log payloads and free-text textbox variable values before persisting to disk
    /// so sensitive log lines or ad-hoc search strings are never written to the cache directory.
    public func sanitizedForDiskPersistence() -> CachedDashboardState {
        var copy = self
        copy.panelData = panelData.filter { _, value in
            if case .logs = value { return false }
            return true
        }
        let textboxNames = Set(
            (document.templating?.list ?? [])
                .filter { $0.type == "textbox" }
                .map(\.name)
        )
        if !textboxNames.isEmpty {
            for name in textboxNames {
                copy.variableValues[name] = ""
            }
        }
        return copy
    }
}

/// Cached dashboard and datasource lists for a single Grafana server so the list pane populates
/// immediately on launch or server switch while fresh metadata loads in the background.
public struct CachedServerCatalog: Codable, Sendable {
    public let serverID: UUID
    public let dashboards: [DashboardSummary]
    public let datasources: [DatasourceInfo]
    public let updatedAt: Date
    public let connectionFingerprint: String?

    public init(
        serverID: UUID,
        dashboards: [DashboardSummary],
        datasources: [DatasourceInfo],
        updatedAt: Date,
        connectionFingerprint: String? = nil
    ) {
        self.serverID = serverID
        self.dashboards = dashboards
        self.datasources = datasources
        self.updatedAt = updatedAt
        self.connectionFingerprint = connectionFingerprint
    }
}

/// Background-thread encrypted disk cache for dashboard catalogs and rendered dashboard snapshots.
/// All JSON encoding, encryption, decoding, and file I/O execute off `@MainActor` inside this actor.
/// Writes and invalidations are ordered by monotonic sequence numbers so delayed saves can never
/// resurrect deleted data or overwrite newer snapshots.
public actor DashboardCacheStore {
    public static let shared = DashboardCacheStore()

    private static let cacheKeyService = "app.girafana.shared"
    private static let cacheKeyAccount = "girafana-cache-key-v1"

    private let baseDirectory: URL
    private let legacyPlaintextDirectory: URL?
    private let maxDiskDashboards: Int
    private let injectedKey: SymmetricKey?
    private var cachedKey: SymmetricKey?
    private var keyLookupAttempted = false
    private var directoryReady = false

    // Monotonic sequence tracking to reject stale / out-of-order writes across detached tasks.
    private var globalInvalidationSeq: UInt64 = 0
    private var serverInvalidationSeq: [String: UInt64] = [:]
    private var pruneFilters: [(sequence: UInt64, validTokens: Set<String>)] = []
    private var lastDashboardWriteSeq: [String: UInt64] = [:]
    private var lastCatalogWriteSeq: [String: UInt64] = [:]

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

    public init(
        directory: URL? = nil,
        maxDiskDashboards: Int = 50,
        encryptionKey: SymmetricKey? = nil
    ) {
        if let directory {
            self.baseDirectory = directory
            self.legacyPlaintextDirectory = nil
            // Isolated test directories use an injected or ephemeral key and never touch Keychain.
            self.injectedKey = encryptionKey ?? SymmetricKey(size: .bits256)
        } else {
            let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            let root = caches.appendingPathComponent("GirafanaCache", isDirectory: true)
            self.baseDirectory = root.appendingPathComponent("v2", isDirectory: true)
            self.legacyPlaintextDirectory = root.appendingPathComponent("v1", isDirectory: true)
            self.injectedKey = encryptionKey
        }
        self.maxDiskDashboards = max(1, maxDiskDashboards)
    }

    // MARK: - Server Catalogs

    public func loadCatalog(for serverID: UUID, expectedFingerprint: String? = nil) -> CachedServerCatalog? {
        guard let key = resolveEncryptionKey() else { return nil }
        let url = catalogURL(for: serverID)
        guard let ciphertext = try? Data(contentsOf: url),
              let plaintext = decrypt(ciphertext, using: key),
              let catalog = try? Self.makeDecoder().decode(CachedServerCatalog.self, from: plaintext)
        else {
            if FileManager.default.fileExists(atPath: url.path) {
                try? FileManager.default.removeItem(at: url)
            }
            return nil
        }
        if let expectedFingerprint,
           let stored = catalog.connectionFingerprint,
           stored != expectedFingerprint
        {
            return nil
        }
        return catalog
    }

    @discardableResult
    public func saveCatalog(_ catalog: CachedServerCatalog, sequence: UInt64 = 0) -> Bool {
        let token = serverToken(for: catalog.serverID)
        guard shouldAcceptWrite(
            serverToken: token,
            sequence: sequence,
            lastWriteSeq: lastCatalogWriteSeq[token]
        ) else {
            return false
        }
        guard let key = resolveEncryptionKey() else { return false }
        ensureDirectory()
        guard let plaintext = try? Self.makeEncoder().encode(catalog),
              let ciphertext = encrypt(plaintext, using: key)
        else { return false }

        let url = catalogURL(for: catalog.serverID)
        guard writeProtected(ciphertext, to: url) else { return false }
        if sequence > 0 {
            lastCatalogWriteSeq[token] = sequence
        }
        return true
    }

    // MARK: - Dashboard Snapshots

    public func loadDashboard(
        uid: String,
        serverID: UUID?,
        expectedFingerprint: String? = nil
    ) -> CachedDashboardState? {
        guard let key = resolveEncryptionKey() else { return nil }
        let url = dashboardURL(uid: uid, serverID: serverID)
        guard let ciphertext = try? Data(contentsOf: url) else { return nil }
        guard let plaintext = decrypt(ciphertext, using: key),
              let snapshot = try? Self.makeDecoder().decode(CachedDashboardState.self, from: plaintext)
        else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        if let expectedFingerprint,
           let stored = snapshot.connectionFingerprint,
           stored != expectedFingerprint
        {
            return nil
        }
        // Touch modification date so frequently viewed dashboards survive LRU eviction.
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        return snapshot
    }

    @discardableResult
    public func saveDashboard(_ snapshot: CachedDashboardState, sequence: UInt64 = 0) -> Bool {
        let token = serverToken(for: snapshot.serverID)
        let writeKey = dashboardWriteKey(uid: snapshot.dashboardUID, serverID: snapshot.serverID)
        guard shouldAcceptWrite(
            serverToken: token,
            sequence: sequence,
            lastWriteSeq: lastDashboardWriteSeq[writeKey]
        ) else {
            return false
        }
        guard let key = resolveEncryptionKey() else { return false }
        ensureDirectory()
        let sanitized = snapshot.sanitizedForDiskPersistence()
        guard let plaintext = try? Self.makeEncoder().encode(sanitized),
              let ciphertext = encrypt(plaintext, using: key)
        else { return false }

        let url = dashboardURL(uid: snapshot.dashboardUID, serverID: snapshot.serverID)
        guard writeProtected(ciphertext, to: url) else { return false }
        if sequence > 0 {
            lastDashboardWriteSeq[writeKey] = sequence
        }
        pruneExcessDashboardFiles()
        return true
    }

    /// Loads up to `limit` most recently accessed dashboard snapshots for a server so the L1
    /// in-memory cache can be warmed on a background thread without touching `@MainActor`.
    public func loadRecentDashboards(
        for serverID: UUID,
        limit: Int,
        expectedFingerprint: String? = nil
    ) -> [CachedDashboardState] {
        guard limit > 0, let key = resolveEncryptionKey() else { return [] }
        let prefix = "dash_\(serverToken(for: serverID))_"
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: baseDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        let matching = entries
            .filter { $0.lastPathComponent.hasPrefix(prefix) && $0.pathExtension == "cache" }
            .sorted { lhs, rhs in
                let lDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let rDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return lDate > rDate
            }

        let decoder = Self.makeDecoder()
        var loaded: [CachedDashboardState] = []
        loaded.reserveCapacity(min(limit, matching.count))
        for url in matching.prefix(limit) {
            guard let ciphertext = try? Data(contentsOf: url),
                  let plaintext = decrypt(ciphertext, using: key),
                  let snapshot = try? decoder.decode(CachedDashboardState.self, from: plaintext)
            else { continue }
            if let expectedFingerprint,
               let stored = snapshot.connectionFingerprint,
               stored != expectedFingerprint
            {
                continue
            }
            loaded.append(snapshot)
        }
        return loaded
    }

    // MARK: - Invalidation & Pruning

    public func clear(for serverID: UUID? = nil, sequence: UInt64 = 0) {
        if let serverID {
            let token = serverToken(for: serverID)
            if sequence > 0 {
                serverInvalidationSeq[token] = max(serverInvalidationSeq[token] ?? 0, sequence)
            }
            lastCatalogWriteSeq.removeValue(forKey: token)
            let dashPrefix = "\(token):"
            lastDashboardWriteSeq = lastDashboardWriteSeq.filter { !$0.key.hasPrefix(dashPrefix) }
        } else {
            if sequence > 0 {
                globalInvalidationSeq = max(globalInvalidationSeq, sequence)
                pruneFilters.removeAll { $0.sequence <= globalInvalidationSeq }
            }
            serverInvalidationSeq.removeAll()
            lastCatalogWriteSeq.removeAll()
            lastDashboardWriteSeq.removeAll()
        }

        let fm = FileManager.default
        if let legacyPlaintextDirectory, fm.fileExists(atPath: legacyPlaintextDirectory.path) {
            try? fm.removeItem(at: legacyPlaintextDirectory)
        }
        guard let entries = try? fm.contentsOfDirectory(at: baseDirectory, includingPropertiesForKeys: nil) else {
            return
        }
        if let serverID {
            let token = serverToken(for: serverID)
            let dashPrefix = "dash_\(token)_"
            let catalogName = "catalog_\(token).cache"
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

    public func prune(keepingServerIDs validServerIDs: Set<UUID>, sequence: UInt64 = 0) {
        let validTokens = Set(validServerIDs.map(\.uuidString))
        if sequence > 0 {
            pruneFilters.append((sequence: sequence, validTokens: validTokens))
            if pruneFilters.count > 16 {
                pruneFilters.removeFirst(pruneFilters.count - 16)
            }
            lastCatalogWriteSeq = lastCatalogWriteSeq.filter { validTokens.contains($0.key) }
            lastDashboardWriteSeq = lastDashboardWriteSeq.filter { key, _ in
                guard let sep = key.firstIndex(of: ":") else { return true }
                let token = String(key[..<sep])
                return token == "default" || validTokens.contains(token)
            }
        }

        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: baseDirectory, includingPropertiesForKeys: nil) else {
            return
        }
        for url in entries {
            let name = url.lastPathComponent
            if name.hasPrefix("catalog_"), name.hasSuffix(".cache") {
                let token = String(name.dropFirst("catalog_".count).dropLast(".cache".count))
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

    // MARK: - Sequence & Encryption Helpers

    private func shouldAcceptWrite(serverToken: String, sequence: UInt64, lastWriteSeq: UInt64?) -> Bool {
        guard sequence > 0 else { return true }
        if sequence <= globalInvalidationSeq { return false }
        if sequence <= (serverInvalidationSeq[serverToken] ?? 0) { return false }
        for filter in pruneFilters where sequence <= filter.sequence {
            if serverToken != "default" && !filter.validTokens.contains(serverToken) {
                return false
            }
        }
        if let lastWriteSeq, sequence < lastWriteSeq {
            return false
        }
        return true
    }

    private func resolveEncryptionKey() -> SymmetricKey? {
        if let injectedKey { return injectedKey }
        if let cachedKey { return cachedKey }
        guard !keyLookupAttempted else { return nil }
        keyLookupAttempted = true

        if let existing = Self.loadDeviceCacheKey() {
            cachedKey = existing
            return existing
        }
        let fresh = SymmetricKey(size: .bits256)
        if Self.saveDeviceCacheKey(fresh) {
            cachedKey = fresh
            return fresh
        }
        // Never fall back to writing unencrypted snapshots to disk if Keychain is unavailable.
        return nil
    }

    private static func loadDeviceCacheKey() -> SymmetricKey? {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: cacheKeyService,
            kSecAttrAccount as String: cacheKeyAccount,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        #if os(macOS)
        query[kSecUseDataProtectionKeychain as String] = true
        #endif
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data, data.count == 32 else {
            return nil
        }
        return SymmetricKey(data: data)
    }

    private static func saveDeviceCacheKey(_ key: SymmetricKey) -> Bool {
        let data = key.withUnsafeBytes { Data($0) }
        var deleteQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: cacheKeyService,
            kSecAttrAccount as String: cacheKeyAccount,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
        ]
        #if os(macOS)
        deleteQuery[kSecUseDataProtectionKeychain as String] = true
        #endif
        SecItemDelete(deleteQuery as CFDictionary)

        var addQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: cacheKeyService,
            kSecAttrAccount as String: cacheKeyAccount,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        #if os(macOS)
        addQuery[kSecUseDataProtectionKeychain as String] = true
        #endif
        return SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess
    }

    private func encrypt(_ plaintext: Data, using key: SymmetricKey) -> Data? {
        try? AES.GCM.seal(plaintext, using: key).combined
    }

    private func decrypt(_ ciphertext: Data, using key: SymmetricKey) -> Data? {
        guard let box = try? AES.GCM.SealedBox(combined: ciphertext) else { return nil }
        return try? AES.GCM.open(box, using: key)
    }

    private func writeProtected(_ data: Data, to url: URL) -> Bool {
        do {
            #if os(macOS)
            try data.write(to: url, options: [.atomic])
            #else
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            #endif
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            return true
        } catch {
            return false
        }
    }

    // MARK: - Path & File Helpers

    private func ensureDirectory() {
        guard !directoryReady else { return }
        let fm = FileManager.default
        if let legacyPlaintextDirectory, fm.fileExists(atPath: legacyPlaintextDirectory.path) {
            try? fm.removeItem(at: legacyPlaintextDirectory)
        }
        try? fm.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        var dirURL = baseDirectory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dirURL.setResourceValues(values)
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: baseDirectory.path)
        directoryReady = true
    }

    private func serverToken(for serverID: UUID?) -> String {
        serverID?.uuidString ?? "default"
    }

    private func dashboardWriteKey(uid: String, serverID: UUID?) -> String {
        "\(serverToken(for: serverID)):\(uid)"
    }

    private func catalogURL(for serverID: UUID) -> URL {
        baseDirectory.appendingPathComponent("catalog_\(serverToken(for: serverID)).cache", isDirectory: false)
    }

    private func dashboardURL(uid: String, serverID: UUID?) -> URL {
        let digest = SHA256.hash(data: Data(uid.utf8))
        let hex = digest.prefix(16).map { String(format: "%02x", $0) }.joined()
        return baseDirectory.appendingPathComponent("dash_\(serverToken(for: serverID))_\(hex).cache", isDirectory: false)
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
            $0.lastPathComponent.hasPrefix("dash_") && $0.pathExtension == "cache"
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
