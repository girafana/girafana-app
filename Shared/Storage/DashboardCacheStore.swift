import CryptoKit
import Foundation
import Security

public extension ServerProfile {
    /// Secret-free SHA-256 hash of the full effective connection identity: endpoint URL, auth
    /// method, username, TLS trust setting, secret token, and sorted custom HTTP headers.
    /// Used in cache keys so snapshots from one endpoint or credential set can never be read by
    /// another, and saving identical credentials does not invalidate existing caches.
    static func effectiveConnectionHash(
        profile: ServerProfile,
        token: String?,
        customHeaders: [CustomHTTPHeader]
    ) -> String {
        if profile.isDemo {
            return "demo"
        }
        let normalizedURL = profile.normalizedBaseURL?.absoluteString
            ?? profile.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let user = profile.username?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmedToken = (profile.authMethod == .anonymous ? "" : (token ?? ""))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let headerPart = customHeaders
            .filter(\.isValid)
            .map { "\($0.trimmedName.lowercased())=\($0.trimmedValue)" }
            .sorted()
            .joined(separator: "&")

        var hasher = SHA256()
        for piece in [
            normalizedURL,
            profile.authMethod.rawValue,
            user,
            profile.allowInvalidTLS ? "1" : "0",
            trimmedToken,
            headerPart,
        ] {
            hasher.update(data: Data(piece.utf8))
            hasher.update(data: Data([0]))
        }
        let digest = hasher.finalize()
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
    /// Effective credential+endpoint hash under which this snapshot was captured.
    public var connectionHash: String?
    /// True when sensitive payloads (such as raw Loki logs or textbox inputs) were stripped before
    /// disk persistence, signaling the view to revalidate immediately instead of skipping within
    /// the short freshness window.
    public var needsRevalidation: Bool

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
        connectionHash: String? = nil,
        needsRevalidation: Bool = false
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
        self.connectionHash = connectionHash
        self.needsRevalidation = needsRevalidation
    }

    private enum CodingKeys: String, CodingKey {
        case serverID, dashboardUID, document, panelData, variableValues
        case dynamicVariableOptions, timeRange, loadDurationMs, updatedAt
        case documentFetchedAt, connectionHash, needsRevalidation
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
        connectionHash = try c.decodeIfPresent(String.self, forKey: .connectionHash)
        needsRevalidation = try c.decodeIfPresent(Bool.self, forKey: .needsRevalidation) ?? false
    }

    /// Strips raw Loki log payloads and redacts free-text textbox variable values (both in
    /// `variableValues` and in `document.templating.list[].current`) before persisting to disk.
    /// Marks `needsRevalidation = true` if any log panel payload was stripped so reopening the
    /// dashboard refreshes logs right away instead of keeping empty log panels for 30 s.
    public func sanitizedForDiskPersistence() -> CachedDashboardState {
        var strippedLogs = false
        let filteredPanels = panelData.filter { _, value in
            if case .logs = value {
                strippedLogs = true
                return false
            }
            return true
        }

        let textboxNames = Set(
            (document.templating?.list ?? [])
                .filter { $0.type == "textbox" }
                .map(\.name)
        )

        var redactedVars = variableValues
        for name in textboxNames {
            redactedVars[name] = ""
        }

        let redactedDoc: DashboardDocument
        if let list = document.templating?.list, !textboxNames.isEmpty {
            let cleanList = list.map { v -> TemplateVariable in
                guard v.type == "textbox" else { return v }
                return TemplateVariable(
                    name: v.name,
                    label: v.label,
                    type: v.type,
                    query: v.query,
                    includeAll: v.includeAll,
                    allValue: v.allValue,
                    current: nil
                )
            }
            redactedDoc = DashboardDocument(
                uid: document.uid,
                title: document.title,
                tags: document.tags,
                panels: document.panels,
                templating: TemplatingSection(list: cleanList)
            )
        } else {
            redactedDoc = document
        }

        return CachedDashboardState(
            serverID: serverID,
            dashboardUID: dashboardUID,
            document: redactedDoc,
            panelData: filteredPanels,
            variableValues: redactedVars,
            dynamicVariableOptions: dynamicVariableOptions,
            timeRange: timeRange,
            loadDurationMs: loadDurationMs,
            updatedAt: updatedAt,
            documentFetchedAt: documentFetchedAt,
            connectionHash: connectionHash,
            needsRevalidation: needsRevalidation || strippedLogs
        )
    }
}

/// Cached dashboard and datasource lists for a single Grafana server so the list pane populates
/// immediately on launch or server switch while fresh metadata loads in the background.
public struct CachedServerCatalog: Codable, Sendable {
    public let serverID: UUID
    public let dashboards: [DashboardSummary]
    public let datasources: [DatasourceInfo]
    public let updatedAt: Date
    public let connectionHash: String?

    public init(
        serverID: UUID,
        dashboards: [DashboardSummary],
        datasources: [DatasourceInfo],
        updatedAt: Date,
        connectionHash: String? = nil
    ) {
        self.serverID = serverID
        self.dashboards = dashboards
        self.datasources = datasources
        self.updatedAt = updatedAt
        self.connectionHash = connectionHash
    }
}

/// Single-FIFO-queue encrypted disk cache for dashboard catalogs and rendered dashboard snapshots.
///
/// Every mutation (`enqueueSave*`, `enqueueClear`, `enqueuePrune`) and every read (`load*`,
/// `drain`) enters ONE `AsyncStream` FIFO synchronously in submission order and executes serially
/// off `@MainActor`. Because every snapshot filename is also scoped by `connectionHash` (which
/// incorporates the server's endpoint, auth, token, and custom headers), stale writes can never
/// resurrect deleted files and old credentials can never read or overwrite new snapshots.
public final class DashboardCacheStore: Sendable {
    public static let shared = DashboardCacheStore()

    private enum Operation: Sendable {
        case saveCatalog(CachedServerCatalog, connectionHash: String, reply: CheckedContinuation<Bool, Never>?)
        case loadCatalog(serverID: UUID, connectionHash: String, reply: CheckedContinuation<CachedServerCatalog?, Never>)
        case saveDashboard(CachedDashboardState, connectionHash: String, reply: CheckedContinuation<Bool, Never>?)
        case loadDashboard(uid: String, serverID: UUID?, connectionHash: String, reply: CheckedContinuation<CachedDashboardState?, Never>)
        case loadRecentDashboards(serverID: UUID, connectionHash: String, limit: Int, reply: CheckedContinuation<[CachedDashboardState], Never>)
        case clear(serverID: UUID?, reply: CheckedContinuation<Void, Never>?)
        case prune(validServerIDs: Set<UUID>, reply: CheckedContinuation<Void, Never>?)
        case drain(reply: CheckedContinuation<Void, Never>)
    }

    private let continuation: AsyncStream<Operation>.Continuation
    private let workerTask: Task<Void, Never>

    public init(
        directory: URL? = nil,
        maxDiskDashboards: Int = 50,
        encryptionKey: SymmetricKey? = nil
    ) {
        let baseDirectory: URL
        let legacyPlaintextDirectory: URL?
        let resolvedInjectedKey: SymmetricKey?

        if let directory {
            baseDirectory = directory
            legacyPlaintextDirectory = nil
            // Isolated test directories use an injected or ephemeral key and never touch Keychain.
            resolvedInjectedKey = encryptionKey ?? SymmetricKey(size: .bits256)
        } else {
            let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            let root = caches.appendingPathComponent("GirafanaCache", isDirectory: true)
            baseDirectory = root.appendingPathComponent("v2", isDirectory: true)
            legacyPlaintextDirectory = root.appendingPathComponent("v1", isDirectory: true)
            resolvedInjectedKey = encryptionKey
        }

        let (stream, continuation) = AsyncStream<Operation>.makeStream(bufferingPolicy: .unbounded)
        self.continuation = continuation

        let maxFiles = max(1, maxDiskDashboards)
        self.workerTask = Task.detached(priority: .utility) {
            let engine = Engine(
                baseDirectory: baseDirectory,
                legacyPlaintextDirectory: legacyPlaintextDirectory,
                maxDiskDashboards: maxFiles,
                injectedKey: resolvedInjectedKey
            )
            // Always clean up any legacy v1 plaintext cache directory on startup, regardless of
            // offline state or Keychain availability.
            engine.removeLegacyPlaintextDirectory()

            for await op in stream {
                switch op {
                case .saveCatalog(let catalog, let hash, let reply):
                    let ok = engine.saveCatalog(catalog, connectionHash: hash)
                    reply?.resume(returning: ok)
                case .loadCatalog(let serverID, let hash, let reply):
                    reply.resume(returning: engine.loadCatalog(for: serverID, connectionHash: hash))
                case .saveDashboard(let snapshot, let hash, let reply):
                    let ok = engine.saveDashboard(snapshot, connectionHash: hash)
                    reply?.resume(returning: ok)
                case .loadDashboard(let uid, let serverID, let hash, let reply):
                    reply.resume(returning: engine.loadDashboard(uid: uid, serverID: serverID, connectionHash: hash))
                case .loadRecentDashboards(let serverID, let hash, let limit, let reply):
                    reply.resume(returning: engine.loadRecentDashboards(for: serverID, connectionHash: hash, limit: limit))
                case .clear(let serverID, let reply):
                    engine.clear(for: serverID)
                    reply?.resume()
                case .prune(let validServerIDs, let reply):
                    engine.prune(keepingServerIDs: validServerIDs)
                    reply?.resume()
                case .drain(let reply):
                    reply.resume()
                }
            }
        }
    }

    deinit {
        continuation.finish()
        workerTask.cancel()
    }

    // MARK: - Synchronous Fire-and-Forget FIFO Enqueues (Zero Main-Thread I/O)

    public func enqueueSaveCatalog(_ catalog: CachedServerCatalog, connectionHash: String = "default") {
        continuation.yield(.saveCatalog(catalog, connectionHash: connectionHash, reply: nil))
    }

    public func enqueueSaveDashboard(_ snapshot: CachedDashboardState, connectionHash: String = "default") {
        continuation.yield(.saveDashboard(snapshot, connectionHash: connectionHash, reply: nil))
    }

    public func enqueueClear(for serverID: UUID? = nil) {
        continuation.yield(.clear(serverID: serverID, reply: nil))
    }

    public func enqueuePrune(keepingServerIDs validServerIDs: Set<UUID>) {
        continuation.yield(.prune(validServerIDs: validServerIDs, reply: nil))
    }

    // MARK: - Async FIFO Operations (Ordered with All Enqueued Mutations)

    @discardableResult
    public func saveCatalog(_ catalog: CachedServerCatalog, connectionHash: String = "default") async -> Bool {
        await withCheckedContinuation { reply in
            continuation.yield(.saveCatalog(catalog, connectionHash: connectionHash, reply: reply))
        }
    }

    public func loadCatalog(for serverID: UUID, connectionHash: String = "default") async -> CachedServerCatalog? {
        await withCheckedContinuation { reply in
            continuation.yield(.loadCatalog(serverID: serverID, connectionHash: connectionHash, reply: reply))
        }
    }

    @discardableResult
    public func saveDashboard(_ snapshot: CachedDashboardState, connectionHash: String = "default") async -> Bool {
        await withCheckedContinuation { reply in
            continuation.yield(.saveDashboard(snapshot, connectionHash: connectionHash, reply: reply))
        }
    }

    public func loadDashboard(
        uid: String,
        serverID: UUID?,
        connectionHash: String = "default"
    ) async -> CachedDashboardState? {
        await withCheckedContinuation { reply in
            continuation.yield(.loadDashboard(uid: uid, serverID: serverID, connectionHash: connectionHash, reply: reply))
        }
    }

    public func loadRecentDashboards(
        for serverID: UUID,
        connectionHash: String = "default",
        limit: Int
    ) async -> [CachedDashboardState] {
        await withCheckedContinuation { reply in
            continuation.yield(.loadRecentDashboards(serverID: serverID, connectionHash: connectionHash, limit: limit, reply: reply))
        }
    }

    public func clear(for serverID: UUID? = nil) async {
        await withCheckedContinuation { reply in
            continuation.yield(.clear(serverID: serverID, reply: reply))
        }
    }

    public func prune(keepingServerIDs validServerIDs: Set<UUID>) async {
        await withCheckedContinuation { reply in
            continuation.yield(.prune(validServerIDs: validServerIDs, reply: reply))
        }
    }

    /// Waits until every operation enqueued before this call has finished executing.
    public func drain() async {
        await withCheckedContinuation { reply in
            continuation.yield(.drain(reply: reply))
        }
    }

    // MARK: - Single-Threaded Worker Engine

    private final class Engine {
        private static let cacheKeyService = "app.girafana.shared"
        private static let cacheKeyAccount = "girafana-cache-key-v1"

        private let baseDirectory: URL
        private let legacyPlaintextDirectory: URL?
        private let maxDiskDashboards: Int
        private let injectedKey: SymmetricKey?
        private var cachedKey: SymmetricKey?
        private var directoryReady = false

        init(
            baseDirectory: URL,
            legacyPlaintextDirectory: URL?,
            maxDiskDashboards: Int,
            injectedKey: SymmetricKey?
        ) {
            self.baseDirectory = baseDirectory
            self.legacyPlaintextDirectory = legacyPlaintextDirectory
            self.maxDiskDashboards = maxDiskDashboards
            self.injectedKey = injectedKey
        }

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

        func removeLegacyPlaintextDirectory() {
            guard let legacyPlaintextDirectory else { return }
            let fm = FileManager.default
            if fm.fileExists(atPath: legacyPlaintextDirectory.path) {
                try? fm.removeItem(at: legacyPlaintextDirectory)
            }
        }

        func loadCatalog(for serverID: UUID, connectionHash: String) -> CachedServerCatalog? {
            guard let key = resolveEncryptionKey() else { return nil }
            let url = catalogURL(for: serverID, connectionHash: connectionHash)
            guard let ciphertext = try? Data(contentsOf: url) else { return nil }
            guard let plaintext = decrypt(ciphertext, using: key),
                  let catalog = try? Self.makeDecoder().decode(CachedServerCatalog.self, from: plaintext)
            else {
                try? FileManager.default.removeItem(at: url)
                return nil
            }
            return catalog
        }

        func saveCatalog(_ catalog: CachedServerCatalog, connectionHash: String) -> Bool {
            guard let key = resolveEncryptionKey() else { return false }
            ensureDirectory()
            var stamped = catalog
            if stamped.connectionHash != connectionHash {
                stamped = CachedServerCatalog(
                    serverID: catalog.serverID,
                    dashboards: catalog.dashboards,
                    datasources: catalog.datasources,
                    updatedAt: catalog.updatedAt,
                    connectionHash: connectionHash
                )
            }
            guard let plaintext = try? Self.makeEncoder().encode(stamped),
                  let ciphertext = encrypt(plaintext, using: key)
            else { return false }
            let url = catalogURL(for: catalog.serverID, connectionHash: connectionHash)
            return writeProtected(ciphertext, to: url)
        }

        func loadDashboard(uid: String, serverID: UUID?, connectionHash: String) -> CachedDashboardState? {
            guard let key = resolveEncryptionKey() else { return nil }
            let url = dashboardURL(uid: uid, serverID: serverID, connectionHash: connectionHash)
            guard let ciphertext = try? Data(contentsOf: url) else { return nil }
            guard let plaintext = decrypt(ciphertext, using: key),
                  let snapshot = try? Self.makeDecoder().decode(CachedDashboardState.self, from: plaintext)
            else {
                try? FileManager.default.removeItem(at: url)
                return nil
            }
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
            return snapshot
        }

        func saveDashboard(_ snapshot: CachedDashboardState, connectionHash: String) -> Bool {
            guard let key = resolveEncryptionKey() else { return false }
            ensureDirectory()
            var sanitized = snapshot.sanitizedForDiskPersistence()
            sanitized.connectionHash = connectionHash
            guard let plaintext = try? Self.makeEncoder().encode(sanitized),
                  let ciphertext = encrypt(plaintext, using: key)
            else { return false }
            let url = dashboardURL(uid: snapshot.dashboardUID, serverID: snapshot.serverID, connectionHash: connectionHash)
            guard writeProtected(ciphertext, to: url) else { return false }
            pruneExcessDashboardFiles()
            return true
        }

        func loadRecentDashboards(for serverID: UUID, connectionHash: String, limit: Int) -> [CachedDashboardState] {
            guard limit > 0, let key = resolveEncryptionKey() else { return [] }
            let prefix = "dash_\(serverToken(for: serverID))_\(safeHashToken(connectionHash))_"
            let fm = FileManager.default
            guard let entries = try? fm.contentsOfDirectory(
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
            for url in matching {
                guard let ciphertext = try? Data(contentsOf: url) else { continue }
                guard let plaintext = decrypt(ciphertext, using: key),
                      let snapshot = try? decoder.decode(CachedDashboardState.self, from: plaintext)
                else {
                    // Remove undecryptable or corrupted cache files instead of leaving them behind.
                    try? fm.removeItem(at: url)
                    continue
                }
                if loaded.count < limit {
                    loaded.append(snapshot)
                }
            }
            return loaded
        }

        func clear(for serverID: UUID?) {
            removeLegacyPlaintextDirectory()
            let fm = FileManager.default
            guard let entries = try? fm.contentsOfDirectory(at: baseDirectory, includingPropertiesForKeys: nil) else {
                return
            }
            if let serverID {
                let token = serverToken(for: serverID)
                let dashPrefix = "dash_\(token)_"
                let catalogPrefix = "catalog_\(token)_"
                for url in entries {
                    let name = url.lastPathComponent
                    if name.hasPrefix(catalogPrefix) || name.hasPrefix(dashPrefix) {
                        try? fm.removeItem(at: url)
                    }
                }
            } else {
                for url in entries {
                    try? fm.removeItem(at: url)
                }
            }
        }

        func prune(keepingServerIDs validServerIDs: Set<UUID>) {
            let validTokens = Set(validServerIDs.map(\.uuidString))
            let fm = FileManager.default
            guard let entries = try? fm.contentsOfDirectory(at: baseDirectory, includingPropertiesForKeys: nil) else {
                return
            }
            for url in entries {
                let name = url.lastPathComponent
                if name.hasPrefix("catalog_") {
                    let rest = name.dropFirst("catalog_".count)
                    if let sep = rest.firstIndex(of: "_") {
                        let token = String(rest[..<sep])
                        if !validTokens.contains(token) {
                            try? fm.removeItem(at: url)
                        }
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

        // MARK: - Keychain & Crypto

        /// Loads the device-local 256-bit cache key from Keychain, creating one ONLY when Keychain
        /// explicitly reports `errSecItemNotFound`. Transient Keychain errors do not permanently
        /// latch failure (later operations retry), and concurrent creation races (`errSecDuplicateItem`)
        /// re-read the winning key without deleting an existing one.
        private func resolveEncryptionKey() -> SymmetricKey? {
            if let injectedKey { return injectedKey }
            if let cachedKey { return cachedKey }

            let (status, existing) = Self.readDeviceCacheKey()
            if status == errSecSuccess, let existing {
                cachedKey = existing
                return existing
            }
            guard status == errSecItemNotFound else {
                // Transient or locked-device Keychain error: skip disk I/O now and retry later.
                return nil
            }

            let fresh = SymmetricKey(size: .bits256)
            let addStatus = Self.addDeviceCacheKey(fresh)
            if addStatus == errSecSuccess {
                cachedKey = fresh
                return fresh
            }
            if addStatus == errSecDuplicateItem {
                let (retryStatus, winner) = Self.readDeviceCacheKey()
                if retryStatus == errSecSuccess, let winner {
                    cachedKey = winner
                    return winner
                }
            }
            return nil
        }

        private static func readDeviceCacheKey() -> (OSStatus, SymmetricKey?) {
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
                return (status, nil)
            }
            return (status, SymmetricKey(data: data))
        }

        private static func addDeviceCacheKey(_ key: SymmetricKey) -> OSStatus {
            let data = key.withUnsafeBytes { Data($0) }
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
            return SecItemAdd(addQuery as CFDictionary, nil)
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

        // MARK: - Directory & Filenames

        private func ensureDirectory() {
            guard !directoryReady else { return }
            let fm = FileManager.default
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

        private func safeHashToken(_ raw: String) -> String {
            let cleaned = raw.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
            return cleaned.isEmpty ? "default" : cleaned
        }

        private func catalogURL(for serverID: UUID, connectionHash: String) -> URL {
            baseDirectory.appendingPathComponent(
                "catalog_\(serverToken(for: serverID))_\(safeHashToken(connectionHash)).cache",
                isDirectory: false
            )
        }

        private func dashboardURL(uid: String, serverID: UUID?, connectionHash: String) -> URL {
            let digest = SHA256.hash(data: Data(uid.utf8))
            let hex = digest.prefix(16).map { String(format: "%02x", $0) }.joined()
            return baseDirectory.appendingPathComponent(
                "dash_\(serverToken(for: serverID))_\(safeHashToken(connectionHash))_\(hex).cache",
                isDirectory: false
            )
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
}
