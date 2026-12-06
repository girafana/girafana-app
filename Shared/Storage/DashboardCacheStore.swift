import CryptoKit
import Foundation
import Security

public extension ServerProfile {
    /// Secret-free SHA-256 hash of the full effective connection identity: endpoint URL, auth
    /// method, username, TLS trust setting, secret token, and effective HTTP headers after
    /// case-insensitive last-wins deduplication matching `GrafanaClient.applyRequestHeaders`.
    /// Uses length-prefixed framing so header names/values can never collide ambiguously.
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

        // Match `GrafanaClient.applyRequestHeaders`: apply valid custom headers in order using
        // case-insensitive last-wins semantics, then apply Authorization and Accept overrides.
        var effectiveHeaders: [String: String] = [:]
        for header in customHeaders where header.isValid {
            effectiveHeaders[header.trimmedName.lowercased()] = header.trimmedValue
        }
        switch profile.authMethod {
        case .bearerToken:
            if !trimmedToken.isEmpty {
                effectiveHeaders["authorization"] = "Bearer \(trimmedToken)"
            }
        case .basicAuth:
            if !user.isEmpty, !trimmedToken.isEmpty {
                let encoded = Data("\(user):\(trimmedToken)".utf8).base64EncodedString()
                effectiveHeaders["authorization"] = "Basic \(encoded)"
            }
        case .anonymous:
            break
        }
        effectiveHeaders["accept"] = "application/json"

        let sortedHeaders = effectiveHeaders.sorted { $0.key < $1.key }

        var hasher = SHA256()
        func feed(_ string: String) {
            let bytes = Data(string.utf8)
            var len = UInt64(bytes.count).bigEndian
            withUnsafeBytes(of: &len) { hasher.update(bufferPointer: $0) }
            hasher.update(data: bytes)
        }

        feed("v2")
        feed(normalizedURL)
        feed(profile.authMethod.rawValue)
        feed(user)
        feed(profile.allowInvalidTLS ? "1" : "0")
        feed(trimmedToken)
        feed(String(sortedHeaders.count))
        for (name, value) in sortedHeaders {
            feed(name)
            feed(value)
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
    /// True when sensitive payloads (raw Loki logs or textbox variable values/defaults) were
    /// stripped before disk persistence, signaling the view to fetch the live document and
    /// revalidate immediately instead of skipping within the short freshness window.
    public var needsRevalidation: Bool
    /// True once Loki variable dropdown options have finished loading for `document` (or when
    /// `document` has no Loki template variables). If `false`, reusing a fresh snapshot restarts
    /// the options lookup in the background instead of leaving dropdowns missing.
    public var variableOptionsLoaded: Bool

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
        needsRevalidation: Bool = false,
        variableOptionsLoaded: Bool = true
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
        self.variableOptionsLoaded = variableOptionsLoaded
    }

    private enum CodingKeys: String, CodingKey {
        case serverID, dashboardUID, document, panelData, variableValues
        case dynamicVariableOptions, timeRange, loadDurationMs, updatedAt
        case documentFetchedAt, connectionHash, needsRevalidation, variableOptionsLoaded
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
        variableOptionsLoaded = try c.decodeIfPresent(Bool.self, forKey: .variableOptionsLoaded) ?? true
    }

    private static func flattenAllPanels(_ panels: [GrafanaPanel]?) -> [GrafanaPanel] {
        guard let panels else { return [] }
        var result: [GrafanaPanel] = []
        for panel in panels {
            result.append(panel)
            if let nested = panel.panels {
                result.append(contentsOf: flattenAllPanels(nested))
            }
        }
        return result
    }

    private static func isTemplateVariableRef(_ value: String?) -> Bool {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return false
        }
        return trimmed.contains("$")
    }

    private static func isMixedDatasourceRef(_ ref: DatasourceRef) -> Bool {
        let type = ref.type?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let uid = ref.uid?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return uid == "-- mixed --" || type == "datasource"
    }

    private static func isPotentiallyLokiDatasource(
        _ ref: DatasourceRef,
        knownTypesByUID: [String: String],
        knownTypesByName: [String: String]
    ) -> Bool {
        if isMixedDatasourceRef(ref) {
            return true
        }
        if isTemplateVariableRef(ref.uid) || isTemplateVariableRef(ref.type) {
            return true
        }
        let trimmedType = ref.type?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let trimmedUID = ref.uid?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmedType == "loki" {
            return true
        }
        if trimmedType == "grafana" || trimmedUID.lowercased() == "-- grafana --" {
            return false
        }
        if !trimmedUID.isEmpty {
            if let resolvedType = knownTypesByUID[trimmedUID] {
                return resolvedType.isEmpty || resolvedType == "loki"
            }
            if let resolvedByName = knownTypesByName[trimmedUID.lowercased()] {
                return resolvedByName.isEmpty || resolvedByName == "loki"
            }
            // UID/name not found in the server's known datasources: keep only if the ref explicitly
            // carries a concrete non-Loki type; uid-only, name-only, or unknown references are
            // treated as possibly Loki so sensitive log rows are never persisted in plaintext tables.
            return trimmedType.isEmpty
        }
        return trimmedType.isEmpty
    }

    private static func lokiBackedPanelIDs(
        in document: DashboardDocument,
        knownDatasources: [DatasourceInfo]
    ) -> Set<Int> {
        var knownTypesByUID: [String: String] = [:]
        knownTypesByUID.reserveCapacity(knownDatasources.count)
        var knownTypesByName: [String: String] = [:]
        knownTypesByName.reserveCapacity(knownDatasources.count)
        var defaultDatasourceType: String?
        for ds in knownDatasources {
            let uid = ds.uid.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = ds.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let type = ds.type.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !uid.isEmpty {
                knownTypesByUID[uid] = type
            }
            if !name.isEmpty {
                if let existing = knownTypesByName[name], existing != type {
                    knownTypesByName[name] = ""
                } else {
                    knownTypesByName[name] = type
                }
            }
            if ds.isDefault == true {
                defaultDatasourceType = type
            }
        }

        var ids = Set<Int>()
        for panel in flattenAllPanels(document.panels) where panel.type != "row" {
            if panel.type == "logs" {
                ids.insert(panel.id)
                continue
            }

            let activeTargets = (panel.targets ?? []).filter { $0.hide != true }
            if !activeTargets.isEmpty {
                let panelIsMixed = panel.datasource.map(isMixedDatasourceRef) ?? false
                var potentiallyLoki = false
                for target in activeTargets {
                    let effectiveRef: DatasourceRef?
                    if panelIsMixed {
                        // In a Mixed panel each target must carry its own concrete datasource.
                        effectiveRef = target.datasource
                    } else {
                        effectiveRef = target.datasource ?? panel.datasource
                    }
                    if let ref = effectiveRef {
                        if isPotentiallyLokiDatasource(ref, knownTypesByUID: knownTypesByUID, knownTypesByName: knownTypesByName) {
                            potentiallyLoki = true
                            break
                        }
                    } else if panelIsMixed {
                        // Missing target datasource on a Mixed panel is unresolved.
                        potentiallyLoki = true
                        break
                    } else {
                        // Target and panel both omitted datasource: resolve against server default.
                        guard let defaultType = defaultDatasourceType,
                              !defaultType.isEmpty,
                              defaultType != "loki"
                        else {
                            potentiallyLoki = true
                            break
                        }
                    }
                }
                if potentiallyLoki {
                    ids.insert(panel.id)
                }
            } else if let panelDS = panel.datasource,
                      isPotentiallyLokiDatasource(panelDS, knownTypesByUID: knownTypesByUID, knownTypesByName: knownTypesByName)
            {
                ids.insert(panel.id)
            }
        }
        return ids
    }

    /// Strips raw Loki payloads (both `.logs` render data AND any panel backed by a `"loki"`,
    /// uid-only Loki, Mixed-with-Loki, or unresolved/templated datasource such as `${ds}` or an
    /// unknown UID) and redacts free-text textbox variable values and defaults (`variableValues`,
    /// `document.templating.list[].current`, and `document.templating.list[].query`) before
    /// persisting to disk. Marks `needsRevalidation = true` whenever any log/Loki/unresolved panel
    /// or textbox value/default was redacted so reopening the dashboard fetches the live document
    /// and refreshes right away instead of running queries with an empty redacted filter.
    public func sanitizedForDiskPersistence(knownDatasources: [DatasourceInfo] = []) -> CachedDashboardState {
        let lokiPanelIDs = Self.lokiBackedPanelIDs(in: document, knownDatasources: knownDatasources)
        var strippedLogs = false
        let filteredPanels = panelData.filter { panelID, value in
            if case .logs = value {
                strippedLogs = true
                return false
            }
            if lokiPanelIDs.contains(panelID) {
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

        var redactedTextbox = false
        var redactedVars = variableValues
        for name in textboxNames {
            if let existing = redactedVars[name], !existing.isEmpty {
                redactedTextbox = true
            }
            redactedVars[name] = ""
        }

        let redactedDoc: DashboardDocument
        if let list = document.templating?.list, !textboxNames.isEmpty {
            let cleanList = list.map { v -> TemplateVariable in
                guard v.type == "textbox" else { return v }
                if v.current != nil || v.query != nil {
                    redactedTextbox = true
                }
                return TemplateVariable(
                    name: v.name,
                    label: v.label,
                    type: v.type,
                    query: nil,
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
            needsRevalidation: needsRevalidation || strippedLogs || redactedTextbox,
            variableOptionsLoaded: variableOptionsLoaded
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

/// Bounded, coalescing single-FIFO-queue encrypted disk cache for dashboard catalogs and rendered
/// dashboard snapshots.
///
/// Every mutation (`enqueueSave*`, `enqueueClear`, `enqueuePrune`) and every read (`load*`,
/// `drain`) enters ONE FIFO queue synchronously in submission order and executes serially off
/// `@MainActor`. Repeated fire-and-forget saves for the same key coalesce in place (bounded so
/// stalled I/O never grows memory unboundedly), and on-disk filenames use an HMAC keyed with the
/// device-local Keychain cache key so filenames reveal nothing about credentials or Basic Auth
/// passwords.
public final class DashboardCacheStore: Sendable {
    public static let shared = DashboardCacheStore()

    private enum SaveKey: Equatable, Sendable {
        case catalog(serverID: UUID, connectionHash: String)
        case dashboard(serverID: UUID?, connectionHash: String, uid: String)

        var serverID: UUID? {
            switch self {
            case .catalog(let id, _): return id
            case .dashboard(let id, _, _): return id
            }
        }
    }

    private enum Operation: Sendable {
        case saveCatalog(CachedServerCatalog, connectionHash: String, reply: CheckedContinuation<Bool, Never>?)
        case loadCatalog(serverID: UUID, connectionHash: String, reply: CheckedContinuation<CachedServerCatalog?, Never>)
        case saveDashboard(CachedDashboardState, connectionHash: String, knownDatasources: [DatasourceInfo], defaultLokiUID: String?, reply: CheckedContinuation<Bool, Never>?)
        case loadDashboard(uid: String, serverID: UUID?, connectionHash: String, reply: CheckedContinuation<CachedDashboardState?, Never>)
        case loadRecentDashboards(serverID: UUID, connectionHash: String, limit: Int, reply: CheckedContinuation<[CachedDashboardState], Never>)
        case clear(serverID: UUID?, reply: CheckedContinuation<Void, Never>?)
        case prune(validServerIDs: Set<UUID>, reply: CheckedContinuation<Void, Never>?)
        case drain(reply: CheckedContinuation<Void, Never>)

        var fireAndForgetSaveKey: SaveKey? {
            switch self {
            case .saveCatalog(let catalog, let hash, nil):
                return .catalog(serverID: catalog.serverID, connectionHash: hash)
            case .saveDashboard(let snapshot, let hash, _, _, nil):
                return .dashboard(serverID: snapshot.serverID, connectionHash: hash, uid: snapshot.dashboardUID)
            default:
                return nil
            }
        }

        var isBarrier: Bool {
            switch self {
            case .saveCatalog(_, _, nil), .saveDashboard(_, _, _, _, nil):
                return false
            default:
                return true
            }
        }
    }

    /// Lock-protected bounded FIFO queue that coalesces redundant fire-and-forget saves per key
    /// and drops superseded fire-and-forget saves when a clear/prune arrives, while strictly
    /// preserving FIFO ordering across all barriers (reads, clears, prunes, drains, replied saves).
    private final class FIFOQueue: @unchecked Sendable {
        private let lock = NSLock()
        private let maxPendingFireAndForgetSaves: Int
        private let onBarrierEnqueued: (@Sendable () -> Void)?
        private var queue: [Operation] = []
        private var waiter: CheckedContinuation<Operation?, Never>?
        private var isFinished = false

        init(
            maxPendingFireAndForgetSaves: Int,
            onBarrierEnqueued: (@Sendable () -> Void)? = nil
        ) {
            self.maxPendingFireAndForgetSaves = max(1, maxPendingFireAndForgetSaves)
            self.onBarrierEnqueued = onBarrierEnqueued
        }

        func enqueue(_ op: Operation) {
            let (resumeWaiter, notifyBarrier): (CheckedContinuation<Operation?, Never>?, Bool) = lock.withLock {
                guard !isFinished else { return (nil, false) }
                if let waiter {
                    self.waiter = nil
                    return (waiter, op.isBarrier)
                }

                if let saveKey = op.fireAndForgetSaveKey {
                    let segmentStart = queue.lastIndex(where: \.isBarrier).map { $0 + 1 } ?? 0
                    // Coalesce into an existing fire-and-forget save in the current barrier segment
                    // and move the replacement to the tail so recency ordering stays accurate.
                    if segmentStart < queue.count,
                       let existingIdx = queue[segmentStart...].firstIndex(where: { $0.fireAndForgetSaveKey == saveKey })
                    {
                        queue.remove(at: existingIdx)
                        queue.append(op)
                        return (nil, false)
                    }
                    // Enforce an upper bound ONLY on fire-and-forget saves after the last barrier;
                    // never evict a save that sits in front of a queued read/load/barrier.
                    let tailSaveCount = segmentStart < queue.count
                        ? queue[segmentStart...].reduce(0) { $0 + ($1.fireAndForgetSaveKey != nil ? 1 : 0) }
                        : 0
                    if tailSaveCount >= maxPendingFireAndForgetSaves,
                       let tailOldest = queue[segmentStart...].firstIndex(where: { $0.fireAndForgetSaveKey != nil })
                    {
                        queue.remove(at: tailOldest)
                    }
                    queue.append(op)
                    return (nil, false)
                }

                // A clear supersedes any earlier fire-and-forget saves for that scope after the
                // last barrier (no read sits between them).
                if case .clear(let targetServerID, _) = op {
                    var idx = queue.count - 1
                    while idx >= 0 {
                        if queue[idx].isBarrier { break }
                        if let key = queue[idx].fireAndForgetSaveKey,
                           targetServerID == nil || key.serverID == targetServerID
                        {
                            queue.remove(at: idx)
                        }
                        idx -= 1
                    }
                }

                queue.append(op)
                return (nil, op.isBarrier)
            }
            if notifyBarrier {
                onBarrierEnqueued?()
            }
            resumeWaiter?.resume(returning: op)
        }

        func next() async -> Operation? {
            await withCheckedContinuation { continuation in
                let immediate: (hasValue: Bool, value: Operation?) = lock.withLock {
                    if !queue.isEmpty {
                        return (true, queue.removeFirst())
                    }
                    if isFinished {
                        return (true, nil)
                    }
                    waiter = continuation
                    return (false, nil)
                }
                if immediate.hasValue {
                    continuation.resume(returning: immediate.value)
                }
            }
        }

        func finish() {
            let pendingWaiter: CheckedContinuation<Operation?, Never>? = lock.withLock {
                isFinished = true
                let w = waiter
                waiter = nil
                return w
            }
            pendingWaiter?.resume(returning: nil)
        }
    }

    private let queue: FIFOQueue
    private let workerTask: Task<Void, Never>

    public init(
        directory: URL? = nil,
        maxDiskDashboards: Int = 50,
        maxPendingSaves: Int = 64,
        encryptionKey: SymmetricKey? = nil,
        startGate: (@Sendable () async -> Void)? = nil,
        onBarrierEnqueued: (@Sendable () -> Void)? = nil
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

        let queue = FIFOQueue(
            maxPendingFireAndForgetSaves: maxPendingSaves,
            onBarrierEnqueued: onBarrierEnqueued
        )
        self.queue = queue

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
            if let startGate {
                await startGate()
            }

            while let op = await queue.next() {
                switch op {
                case .saveCatalog(let catalog, let hash, let reply):
                    let ok = engine.saveCatalog(catalog, connectionHash: hash)
                    reply?.resume(returning: ok)
                case .loadCatalog(let serverID, let hash, let reply):
                    reply.resume(returning: engine.loadCatalog(for: serverID, connectionHash: hash))
                case .saveDashboard(let snapshot, let hash, let knownDatasources, let defaultLokiUID, let reply):
                    let ok = engine.saveDashboard(
                        snapshot,
                        connectionHash: hash,
                        knownDatasources: knownDatasources,
                        defaultLokiUID: defaultLokiUID
                    )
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
        queue.finish()
        workerTask.cancel()
    }

    // MARK: - Synchronous Fire-and-Forget FIFO Enqueues (Zero Main-Thread I/O)

    public func enqueueSaveCatalog(_ catalog: CachedServerCatalog, connectionHash: String = "default") {
        queue.enqueue(.saveCatalog(catalog, connectionHash: connectionHash, reply: nil))
    }

    public func enqueueSaveDashboard(
        _ snapshot: CachedDashboardState,
        connectionHash: String = "default",
        knownDatasources: [DatasourceInfo] = [],
        defaultLokiUID: String? = nil
    ) {
        queue.enqueue(.saveDashboard(snapshot, connectionHash: connectionHash, knownDatasources: knownDatasources, defaultLokiUID: defaultLokiUID, reply: nil))
    }

    public func enqueueClear(for serverID: UUID? = nil) {
        queue.enqueue(.clear(serverID: serverID, reply: nil))
    }

    public func enqueuePrune(keepingServerIDs validServerIDs: Set<UUID>) {
        queue.enqueue(.prune(validServerIDs: validServerIDs, reply: nil))
    }

    // MARK: - Async FIFO Operations (Ordered with All Enqueued Mutations)

    @discardableResult
    public func saveCatalog(_ catalog: CachedServerCatalog, connectionHash: String = "default") async -> Bool {
        await withCheckedContinuation { reply in
            queue.enqueue(.saveCatalog(catalog, connectionHash: connectionHash, reply: reply))
        }
    }

    public func loadCatalog(for serverID: UUID, connectionHash: String = "default") async -> CachedServerCatalog? {
        await withCheckedContinuation { reply in
            queue.enqueue(.loadCatalog(serverID: serverID, connectionHash: connectionHash, reply: reply))
        }
    }

    @discardableResult
    public func saveDashboard(
        _ snapshot: CachedDashboardState,
        connectionHash: String = "default",
        knownDatasources: [DatasourceInfo] = [],
        defaultLokiUID: String? = nil
    ) async -> Bool {
        await withCheckedContinuation { reply in
            queue.enqueue(.saveDashboard(snapshot, connectionHash: connectionHash, knownDatasources: knownDatasources, defaultLokiUID: defaultLokiUID, reply: reply))
        }
    }

    public func loadDashboard(
        uid: String,
        serverID: UUID?,
        connectionHash: String = "default"
    ) async -> CachedDashboardState? {
        await withCheckedContinuation { reply in
            queue.enqueue(.loadDashboard(uid: uid, serverID: serverID, connectionHash: connectionHash, reply: reply))
        }
    }

    public func loadRecentDashboards(
        for serverID: UUID,
        connectionHash: String = "default",
        limit: Int
    ) async -> [CachedDashboardState] {
        await withCheckedContinuation { reply in
            queue.enqueue(.loadRecentDashboards(serverID: serverID, connectionHash: connectionHash, limit: limit, reply: reply))
        }
    }

    public func clear(for serverID: UUID? = nil) async {
        await withCheckedContinuation { reply in
            queue.enqueue(.clear(serverID: serverID, reply: reply))
        }
    }

    public func prune(keepingServerIDs validServerIDs: Set<UUID>) async {
        await withCheckedContinuation { reply in
            queue.enqueue(.prune(validServerIDs: validServerIDs, reply: reply))
        }
    }

    /// Waits until every operation enqueued before this call has finished executing.
    public func drain() async {
        await withCheckedContinuation { reply in
            queue.enqueue(.drain(reply: reply))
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
        /// Monotonic per-process access/write sequence used as a deterministic tie-breaker
        /// alongside file modification dates during LRU eviction and recent-dashboard loading.
        private var accessSequenceCounter: UInt64 = 0
        private var accessSequenceByFile: [String: UInt64] = [:]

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

        private func recordAccess(for url: URL) {
            accessSequenceCounter &+= 1
            accessSequenceByFile[url.lastPathComponent] = accessSequenceCounter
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
            let url = catalogURL(for: serverID, connectionHash: connectionHash, using: key)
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
            guard let key = resolveEncryptionKey(), ensureDirectory() else { return false }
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
            let url = catalogURL(for: catalog.serverID, connectionHash: connectionHash, using: key)
            return writeProtected(ciphertext, to: url)
        }

        func loadDashboard(uid: String, serverID: UUID?, connectionHash: String) -> CachedDashboardState? {
            guard let key = resolveEncryptionKey() else { return nil }
            let url = dashboardURL(uid: uid, serverID: serverID, connectionHash: connectionHash, using: key)
            guard let ciphertext = try? Data(contentsOf: url) else { return nil }
            guard let plaintext = decrypt(ciphertext, using: key),
                  let snapshot = try? Self.makeDecoder().decode(CachedDashboardState.self, from: plaintext)
            else {
                try? FileManager.default.removeItem(at: url)
                accessSequenceByFile.removeValue(forKey: url.lastPathComponent)
                return nil
            }
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
            recordAccess(for: url)
            return snapshot
        }

        func saveDashboard(
            _ snapshot: CachedDashboardState,
            connectionHash: String,
            knownDatasources: [DatasourceInfo],
            defaultLokiUID: String?
        ) -> Bool {
            guard let key = resolveEncryptionKey(), ensureDirectory() else { return false }
            var resolvedDatasources: [DatasourceInfo]
            if !knownDatasources.isEmpty {
                resolvedDatasources = knownDatasources
            } else if let sid = snapshot.serverID,
                      let catalog = loadCatalog(for: sid, connectionHash: connectionHash)
            {
                resolvedDatasources = catalog.datasources
            } else {
                resolvedDatasources = []
            }
            if let lokiUID = defaultLokiUID?.trimmingCharacters(in: .whitespacesAndNewlines),
               !lokiUID.isEmpty,
               !resolvedDatasources.contains(where: { $0.uid == lokiUID })
            {
                resolvedDatasources.append(DatasourceInfo(id: -1, uid: lokiUID, name: "Loki", type: "loki", isDefault: nil))
            }
            var sanitized = snapshot.sanitizedForDiskPersistence(knownDatasources: resolvedDatasources)
            sanitized.connectionHash = connectionHash
            guard let plaintext = try? Self.makeEncoder().encode(sanitized),
                  let ciphertext = encrypt(plaintext, using: key)
            else { return false }
            let url = dashboardURL(
                uid: snapshot.dashboardUID,
                serverID: snapshot.serverID,
                connectionHash: connectionHash,
                using: key
            )
            guard writeProtected(ciphertext, to: url) else { return false }
            recordAccess(for: url)
            pruneExcessDashboardFiles()
            return true
        }

        func loadRecentDashboards(for serverID: UUID, connectionHash: String, limit: Int) -> [CachedDashboardState] {
            guard limit > 0, let key = resolveEncryptionKey() else { return [] }
            let prefix = "dash_\(serverToken(for: serverID))_\(keyedHashToken(for: connectionHash, using: key))_"
            let fm = FileManager.default
            guard let entries = try? fm.contentsOfDirectory(
                at: baseDirectory,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) else {
                return []
            }

            let matching = sortMostRecentFirst(
                entries.filter { $0.lastPathComponent.hasPrefix(prefix) && $0.pathExtension == "cache" }
            )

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
                    accessSequenceByFile.removeValue(forKey: url.lastPathComponent)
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
                        accessSequenceByFile.removeValue(forKey: name)
                    }
                }
            } else {
                for url in entries {
                    try? fm.removeItem(at: url)
                }
                accessSequenceByFile.removeAll()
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
                            accessSequenceByFile.removeValue(forKey: name)
                        }
                    }
                } else if name.hasPrefix("dash_") {
                    let rest = name.dropFirst("dash_".count)
                    if let sep = rest.firstIndex(of: "_") {
                        let token = String(rest[..<sep])
                        if token != "default" && !validTokens.contains(token) {
                            try? fm.removeItem(at: url)
                            accessSequenceByFile.removeValue(forKey: name)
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
                // Any files already in baseDirectory were encrypted and HMAC-named under a
                // previous lost key and can never be decrypted again; purge them now.
                clear(for: nil)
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
            func performWrite() throws {
                #if os(macOS)
                try data.write(to: url, options: [.atomic])
                #else
                try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                #endif
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            }
            do {
                try performWrite()
                return true
            } catch {
                // The OS may purge Caches/ on a long-running device (e.g. tvOS wallboard);
                // recreate the cache directory and retry once.
                directoryReady = false
                guard ensureDirectory() else { return false }
                do {
                    try performWrite()
                    return true
                } catch {
                    return false
                }
            }
        }

        // MARK: - Directory & Filenames

        @discardableResult
        private func ensureDirectory() -> Bool {
            if directoryReady { return true }
            let fm = FileManager.default
            do {
                try fm.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
                var dirURL = baseDirectory
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                try? dirURL.setResourceValues(values)
                try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: baseDirectory.path)
                directoryReady = true
                return true
            } catch {
                directoryReady = false
                return false
            }
        }

        private func serverToken(for serverID: UUID?) -> String {
            serverID?.uuidString ?? "default"
        }

        /// Derives a keyed HMAC-SHA256 filename token using the device-local Keychain cache key so
        /// filenames on disk cannot be used for offline credential guessing (e.g. Basic Auth passwords).
        private func keyedHashToken(for connectionHash: String, using key: SymmetricKey) -> String {
            let mac = HMAC<SHA256>.authenticationCode(for: Data(connectionHash.utf8), using: key)
            return Data(mac).prefix(16).map { String(format: "%02x", $0) }.joined()
        }

        private func catalogURL(for serverID: UUID, connectionHash: String, using key: SymmetricKey) -> URL {
            baseDirectory.appendingPathComponent(
                "catalog_\(serverToken(for: serverID))_\(keyedHashToken(for: connectionHash, using: key)).cache",
                isDirectory: false
            )
        }

        private func dashboardURL(
            uid: String,
            serverID: UUID?,
            connectionHash: String,
            using key: SymmetricKey
        ) -> URL {
            let digest = SHA256.hash(data: Data(uid.utf8))
            let hex = digest.prefix(16).map { String(format: "%02x", $0) }.joined()
            return baseDirectory.appendingPathComponent(
                "dash_\(serverToken(for: serverID))_\(keyedHashToken(for: connectionHash, using: key))_\(hex).cache",
                isDirectory: false
            )
        }

        private func sortMostRecentFirst(_ urls: [URL]) -> [URL] {
            urls.sorted { lhs, rhs in
                let lSeq = accessSequenceByFile[lhs.lastPathComponent]
                let rSeq = accessSequenceByFile[rhs.lastPathComponent]
                if lSeq != nil || rSeq != nil {
                    let lVal = lSeq ?? 0
                    let rVal = rSeq ?? 0
                    if lVal != rVal { return lVal > rVal }
                }
                let lDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let rDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                if lDate != rDate { return lDate > rDate }
                return lhs.lastPathComponent > rhs.lastPathComponent
            }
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

            let sorted = sortMostRecentFirst(dashFiles)
            for stale in sorted.dropFirst(maxDiskDashboards) {
                try? fm.removeItem(at: stale)
                accessSequenceByFile.removeValue(forKey: stale.lastPathComponent)
            }
        }
    }
}
