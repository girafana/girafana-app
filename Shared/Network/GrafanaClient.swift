import Foundation

public enum GrafanaError: LocalizedError, Sendable {
    case invalidURL
    case missingCredentials
    case keychainUnavailable(Int32)
    case httpStatus(Int, String)
    case decodingFailed(String)

    public var errorDescription: String? {
        #if os(tvOS)
        // A TV hangs where anyone can read it, and a proxy's error page can carry diagnostics or
        // credentials, so the TV names the status and leaves the response body out.
        switch self {
        case .invalidURL: return "Invalid Grafana server URL."
        case .missingCredentials: return "Sign in to this server in Settings → Servers."
        case .keychainUnavailable: return "Credentials are temporarily unavailable from Keychain. Try again in a moment."
        case .httpStatus(let code, _):
            if code == 401 || code == 403 {
                return "Grafana didn’t accept the token or password (HTTP \(code))."
            }
            return "The server returned an error (HTTP \(code))."
        case .decodingFailed:
            return "Girafana couldn’t read the server’s response. Check that the address points to Grafana."
        }
        #else
        switch self {
        case .invalidURL: return "Invalid Grafana server URL."
        case .missingCredentials: return "Configure your Grafana URL and credentials in Settings."
        case .keychainUnavailable: return "Credentials are temporarily unavailable from Keychain. Try again in a moment."
        case .httpStatus(let code, let detail):
            if code == 401 || code == 403 {
                return "Authentication failed (HTTP \(code)). Check your credentials or reverse-proxy headers."
            }
            return "Grafana returned HTTP \(code): \(detail)"
        case .decodingFailed(let detail):
            return "Could not read Grafana response: \(detail)"
        }
        #endif
    }
}

/// What the Apple TV says when a request to a server fails. A TV often sits on a network that
/// can't reach a server the iPhone and Mac reach through a VPN, and the system's "The request
/// timed out." doesn't tell anyone that the TV is what's cut off.
public enum TVServerError {
    public static let unreachableMessage = "Your Apple TV can’t reach this server. Make sure your Apple TV is on the same network or VPN as your other devices."

    /// Whether `error` means no answer came from the address at all: no route to it, nothing
    /// by that name, or nothing listening. Not a TV that's offline altogether, a refused
    /// certificate, or an answer Grafana did give.
    public static func isUnreachable(_ error: Error) -> Bool {
        let error = error as NSError
        guard error.domain == NSURLErrorDomain else { return false }
        return [
            NSURLErrorTimedOut,
            NSURLErrorCannotFindHost,
            NSURLErrorCannotConnectToHost,
            NSURLErrorDNSLookupFailed
        ].contains(error.code)
    }

    public static func message(for error: Error) -> String {
        isUnreachable(error) ? unreachableMessage : error.localizedDescription
    }
}

public enum GrafanaAuth: Sendable, Equatable {
    case bearer(String)
    case basic(username: String, password: String)
    case anonymous
    case demo

    public var authorizationHeaderValue: String? {
        switch self {
        case .bearer(let token):
            return "Bearer \(token)"
        case .basic(let username, let password):
            let raw = "\(username):\(password)"
            let encoded = Data(raw.utf8).base64EncodedString()
            return "Basic \(encoded)"
        case .anonymous, .demo:
            return nil
        }
    }
}

/// URLSession delegate that permits self-signed / untrusted TLS certificates **strictly**
/// for the configured Grafana server host when the user explicitly opts in per server.
private final class ScopedInsecureTLSDelegate: NSObject, URLSessionDelegate, Sendable {
    private let allowedHost: String

    init(allowedHost: String) {
        self.allowedHost = allowedHost.lowercased()
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              challenge.protectionSpace.host.lowercased() == allowedHost,
              let trust = challenge.protectionSpace.serverTrust
        else {
            return (.performDefaultHandling, nil)
        }
        return (.useCredential, URLCredential(trust: trust))
    }
}

public struct AuthenticatedGrafanaClient: Sendable {
    public let client: GrafanaClient
    public let connectionHash: String

    public init(client: GrafanaClient, connectionHash: String) {
        self.client = client
        self.connectionHash = connectionHash
    }
}

public actor GrafanaClient {
    private static let interactiveSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.waitsForConnectivity = false
        config.httpMaximumConnectionsPerHost = 8
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        return URLSession(configuration: config)
    }()

    /// Isolated session for background alert polling so slow or hanging Prometheus
    /// rule proxy endpoints on one server can never starve interactive dashboard/log loads.
    private static let backgroundSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.waitsForConnectivity = false
        config.httpMaximumConnectionsPerHost = 4
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 15
        return URLSession(configuration: config)
    }()

    private let baseURL: URL
    private let auth: GrafanaAuth
    private let customHeaders: [CustomHTTPHeader]
    private let session: URLSession
    private let alertSession: URLSession
    private let ownsSession: Bool

    public init(baseURL: URL, token: String, session: URLSession? = nil) {
        self.baseURL = baseURL
        self.auth = .bearer(token)
        self.customHeaders = []
        self.session = session ?? Self.interactiveSession
        self.alertSession = session ?? Self.backgroundSession
        self.ownsSession = false
    }

    public init(
        baseURL: URL,
        auth: GrafanaAuth,
        customHeaders: [CustomHTTPHeader] = [],
        allowInvalidTLS: Bool = false,
        session: URLSession? = nil
    ) {
        self.baseURL = baseURL
        self.auth = auth
        self.customHeaders = customHeaders.filter(\.isValid)
        if let session {
            self.session = session
            self.alertSession = session
            self.ownsSession = false
        } else if allowInvalidTLS, let host = baseURL.host, !host.isEmpty {
            let config = URLSessionConfiguration.default
            config.waitsForConnectivity = false
            config.httpMaximumConnectionsPerHost = 8
            config.timeoutIntervalForRequest = 15
            config.timeoutIntervalForResource = 30
            let custom = URLSession(
                configuration: config,
                delegate: ScopedInsecureTLSDelegate(allowedHost: host),
                delegateQueue: nil
            )
            self.session = custom
            self.alertSession = custom
            self.ownsSession = true
        } else {
            self.session = Self.interactiveSession
            self.alertSession = Self.backgroundSession
            self.ownsSession = false
        }
    }

    deinit {
        if ownsSession {
            session.finishTasksAndInvalidate()
        }
    }

    public static func demo() -> GrafanaClient {
        GrafanaClient(
            baseURL: URL(string: "https://demo.girafana.local")!,
            auth: .demo
        )
    }

    public static func fromStore(_ store: CredentialStore = .shared, serverID: UUID? = nil) throws -> GrafanaClient {
        try authenticatedFromStore(store, serverID: serverID).client
    }

    public static func fromProfile(_ profile: ServerProfile, store: CredentialStore = .shared) throws -> GrafanaClient {
        try authenticatedFromProfile(profile, store: store).client
    }

    public static func authenticatedFromStore(
        _ store: CredentialStore = .shared,
        serverID: UUID? = nil
    ) throws -> AuthenticatedGrafanaClient {
        let profile: ServerProfile?
        if let serverID {
            profile = store.server(id: serverID)
        } else {
            profile = store.activeServer()
        }
        guard let profile else {
            throw GrafanaError.missingCredentials
        }
        return try authenticatedFromProfile(profile, store: store)
    }

    public static func authenticatedFromProfile(
        _ profile: ServerProfile,
        store: CredentialStore = .shared
    ) throws -> AuthenticatedGrafanaClient {
        if profile.isDemo {
            return AuthenticatedGrafanaClient(client: .demo(), connectionHash: "demo")
        }
        guard let url = profile.normalizedBaseURL else {
            throw GrafanaError.missingCredentials
        }
        let resolvedToken: String?
        let auth: GrafanaAuth
        switch profile.authMethod {
        case .anonymous:
            resolvedToken = nil
            auth = .anonymous
        case .bearerToken:
            switch store.loadTokenStatus(for: profile.id) {
            case .found(let secret):
                let trimmed = secret.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { throw GrafanaError.missingCredentials }
                resolvedToken = trimmed
                auth = .bearer(trimmed)
            case .notFound:
                throw GrafanaError.missingCredentials
            case .transientError(let status):
                throw GrafanaError.keychainUnavailable(status)
            }
        case .basicAuth:
            guard let username = profile.username?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !username.isEmpty else {
                throw GrafanaError.missingCredentials
            }
            switch store.loadTokenStatus(for: profile.id) {
            case .found(let secret):
                let trimmed = secret.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { throw GrafanaError.missingCredentials }
                resolvedToken = trimmed
                auth = .basic(username: username, password: trimmed)
            case .notFound:
                throw GrafanaError.missingCredentials
            case .transientError(let status):
                throw GrafanaError.keychainUnavailable(status)
            }
        }
        let headers: [CustomHTTPHeader]
        switch store.loadCustomHeadersStatus(for: profile.id) {
        case .found(let loaded):
            headers = loaded
        case .notFound:
            headers = []
        case .transientError(let status):
            throw GrafanaError.keychainUnavailable(status)
        }
        let client = GrafanaClient(
            baseURL: url,
            auth: auth,
            customHeaders: headers,
            allowInvalidTLS: profile.allowInvalidTLS
        )
        let hash = ServerProfile.effectiveConnectionHash(
            profile: profile,
            token: resolvedToken,
            customHeaders: headers
        )
        return AuthenticatedGrafanaClient(client: client, connectionHash: hash)
    }

    // MARK: - Core REST Calls

    public func listDashboards() async throws -> [DashboardSummary] {
        if auth == .demo { return DemoDataProvider.dashboards }
        return try await get(path: "/api/search", queryItems: [URLQueryItem(name: "type", value: "dash-db")])
    }

    public func fetchDashboard(uid: String) async throws -> DashboardDocument {
        if auth == .demo { return DemoDataProvider.dashboardDocument(uid: uid) }
        let envelope: DashboardEnvelope = try await get(path: "/api/dashboards/uid/\(uid)")
        return envelope.dashboard
    }

    public func listDatasources(useBackgroundSession: Bool = false) async throws -> [DatasourceInfo] {
        if auth == .demo { return DemoDataProvider.datasources }
        let timeout: TimeInterval = useBackgroundSession ? 8 : 15
        do {
            return try await get(path: "/api/datasources", timeout: timeout, useBackgroundSession: useBackgroundSession)
        } catch GrafanaError.httpStatus(403, _) {
            // Viewer / anonymous sessions on some Grafana instances restrict /api/datasources;
            // fall back to /api/frontend/settings which exposes readable datasource metadata.
            struct FrontendSettings: Decodable {
                struct FrontendDatasource: Decodable {
                    let id: Int?
                    let uid: String?
                    let name: String?
                    let type: String?
                    let isDefault: Bool?
                }
                let datasources: [String: FrontendDatasource]?
            }
            if let settings: FrontendSettings = try? await get(
                path: "/api/frontend/settings",
                timeout: timeout,
                useBackgroundSession: useBackgroundSession
            ),
               let map = settings.datasources
            {
                return map.values.compactMap { ds in
                    guard let uid = ds.uid, !uid.isEmpty, let name = ds.name, let type = ds.type else {
                        return nil
                    }
                    return DatasourceInfo(id: ds.id ?? 0, uid: uid, name: name, type: type, isDefault: ds.isDefault)
                }
            }
            return []
        }
    }

    // MARK: - Batched Panel Queries (/api/ds/query)

    /// Executes all panel targets for a dashboard in chunked /api/ds/query calls (grouped by datasource),
    /// streaming parsed native render data via `onBatch` as each chunk completes so fast panels appear
    /// immediately even when other panels on a slow server take longer.
    public func queryPanels(
        _ panels: [GrafanaPanel],
        timeRange: TimeRangePreset,
        variables: [String: String] = [:],
        onBatch: (@Sendable ([Int: PanelRenderData]) async -> Void)? = nil
    ) async -> [Int: PanelRenderData] {
        if auth == .demo {
            let demo = DemoDataProvider.queryPanels(panels, timeRange: timeRange, variables: variables)
            if let onBatch, !demo.isEmpty {
                await onBatch(demo)
            }
            return demo
        }
        let bounds = timeRange.bounds()
        let fromMs = String(Int64(bounds.from.timeIntervalSince1970 * 1000))
        let toMs = String(Int64(bounds.to.timeIntervalSince1970 * 1000))

        struct PendingQuery: Sendable {
            let refId: String
            let panelID: Int
            let target: PanelTarget
            let datasource: DatasourceRef
            let body: [String: JSONValue]
        }

        struct QueryChunk: Sendable {
            let items: [PendingQuery]
        }

        var panelMap: [Int: GrafanaPanel] = [:]
        var refToPanel: [String: (panelID: Int, target: PanelTarget)] = [:]
        var queriesByDS: [String: [[PendingQuery]]] = [:]
        var dsOrder: [String] = []
        var expectedChunksByPanel: [Int: Int] = [:]
        var emptyPanels: [Int: PanelRenderData] = [:]

        for panel in panels where panel.type != "row" {
            panelMap[panel.id] = panel
            guard let targets = panel.targets else {
                emptyPanels[panel.id] = .empty
                continue
            }
            var panelQueriesByDS: [String: [PendingQuery]] = [:]
            for (idx, target) in targets.enumerated() {
                if target.hide == true { continue }
                guard let ds = target.datasource ?? panel.datasource, let uid = ds.uid else { continue }
                let uniqueRef = "p\(panel.id)_\(idx)"
                var q: [String: JSONValue] = [
                    "refId": .string(uniqueRef),
                    "datasource": .object([
                        "type": .string(ds.type ?? ""),
                        "uid": .string(uid),
                    ]),
                    "intervalMs": .number(Double(timeRange.intervalMs)),
                    "maxDataPoints": .number(panel.type == "logs" ? 200 : 180),
                ]
                if let rawSql = target.rawSql {
                    q["rawSql"] = .string(TemplateEngine.interpolate(rawSql, variables: variables, timeRange: timeRange))
                    q["rawQuery"] = .bool(true)
                    q["format"] = .string(target.format ?? "table")
                } else if let expr = target.expr {
                    q["expr"] = .string(TemplateEngine.interpolate(expr, variables: variables, timeRange: timeRange))
                    if let instant = target.instant { q["instant"] = .bool(instant) }
                    if let range = target.range { q["range"] = .bool(range) }
                    if let legend = target.legendFormat { q["legendFormat"] = .string(legend) }
                    if ds.type == "loki" && panel.type == "logs" {
                        q["queryType"] = .string("range")
                        q["maxLines"] = .number(200)
                    }
                } else {
                    continue
                }
                let pending = PendingQuery(refId: uniqueRef, panelID: panel.id, target: target, datasource: ds, body: q)
                panelQueriesByDS[uid, default: []].append(pending)
                refToPanel[uniqueRef] = (panel.id, target)
            }
            if panelQueriesByDS.isEmpty {
                emptyPanels[panel.id] = .empty
            } else {
                for (uid, items) in panelQueriesByDS {
                    if queriesByDS[uid] == nil {
                        dsOrder.append(uid)
                    }
                    queriesByDS[uid, default: []].append(items)
                }
            }
        }

        // Chunk queries per datasource (max 6 queries per POST) while keeping each panel's
        // targets together and preserving top-to-bottom dashboard order so above-the-fold panels
        // arrive first and a single slow query cannot stall or time out the entire dashboard.
        let maxQueriesPerChunk = 6
        var chunks: [QueryChunk] = []
        for uid in dsOrder {
            guard let panelGroups = queriesByDS[uid] else { continue }
            var current: [PendingQuery] = []
            for group in panelGroups {
                if !current.isEmpty && current.count + group.count > maxQueriesPerChunk {
                    chunks.append(QueryChunk(items: current))
                    current = []
                }
                current.append(contentsOf: group)
            }
            if !current.isEmpty {
                chunks.append(QueryChunk(items: current))
            }
        }

        for chunk in chunks {
            let uniquePanelsInChunk = Set(chunk.items.map(\.panelID))
            for pid in uniquePanelsInChunk {
                expectedChunksByPanel[pid, default: 0] += 1
            }
        }

        var output: [Int: PanelRenderData] = emptyPanels
        if let onBatch, !emptyPanels.isEmpty, !Task.isCancelled {
            await onBatch(emptyPanels)
        }

        guard !chunks.isEmpty else { return output }

        var framesByPanel: [Int: [(DataFrame, PanelTarget)]] = [:]
        var panelErrors: [Int: String] = [:]
        var remainingChunksByPanel = expectedChunksByPanel

        let maxConcurrentChunks = 4
        await withTaskGroup(of: (Set<Int>, [String: QueryResult], [Int: String]).self) { group in
            var nextIndex = 0

            func enqueueNext() {
                guard !Task.isCancelled, nextIndex < chunks.count else { return }
                let chunk = chunks[nextIndex]
                nextIndex += 1
                let panelIDs = Set(chunk.items.map(\.panelID))
                group.addTask {
                    guard !Task.isCancelled else { return (panelIDs, [:], [:]) }
                    let payload: [String: JSONValue] = [
                        "from": .string(fromMs),
                        "to": .string(toMs),
                        "queries": .array(chunk.items.map { .object($0.body) }),
                    ]
                    do {
                        let response: QueryResponse = try await self.post(path: "/api/ds/query", body: payload)
                        return (panelIDs, response.results ?? [:], [:])
                    } catch {
                        if Task.isCancelled { return (panelIDs, [:], [:]) }
                        var errs: [Int: String] = [:]
                        for item in chunk.items { errs[item.panelID] = error.localizedDescription }
                        return (panelIDs, [:], errs)
                    }
                }
            }

            for _ in 0..<min(maxConcurrentChunks, chunks.count) {
                enqueueNext()
            }

            for await (panelIDs, res, errs) in group {
                if Task.isCancelled {
                    group.cancelAll()
                    break
                }
                for (refId, result) in res {
                    guard let info = refToPanel[refId] else { continue }
                    if let err = result.error, !err.isEmpty {
                        #if os(tvOS)
                        // Like the HTTP errors on the TV: a data source's own message can name
                        // internal hosts and addresses.
                        panelErrors[info.panelID] = "Couldn’t load this panel’s data."
                        #else
                        panelErrors[info.panelID] = err
                        #endif
                        continue
                    }
                    for frame in result.frames ?? [] {
                        framesByPanel[info.panelID, default: []].append((frame, info.target))
                    }
                }
                for (pid, err) in errs {
                    panelErrors[pid] = err
                }

                var completedBatch: [Int: PanelRenderData] = [:]
                for pid in panelIDs {
                    let left = (remainingChunksByPanel[pid] ?? 1) - 1
                    remainingChunksByPanel[pid] = left
                    guard left <= 0, let panel = panelMap[pid] else { continue }
                    let rendered: PanelRenderData
                    if let err = panelErrors[pid] {
                        rendered = .error(err)
                    } else {
                        rendered = Self.parsePanel(panel, frames: framesByPanel[pid] ?? [])
                    }
                    output[pid] = rendered
                    completedBatch[pid] = rendered
                }

                if let onBatch, !completedBatch.isEmpty, !Task.isCancelled {
                    await onBatch(completedBatch)
                }

                enqueueNext()
            }
        }

        return output
    }

    // MARK: - Loki Direct Proxy API (through Grafana)

    public func lokiLabelValues(datasourceUID: String, label: String, range: TimeRangePreset = .h6) async throws -> [String] {
        if auth == .demo {
            return DemoDataProvider.lokiLabelValues(label: label)
        }
        let bounds = range.bounds()
        let startNs = String(Int64(bounds.from.timeIntervalSince1970) * 1_000_000_000)
        let endNs = String(Int64(bounds.to.timeIntervalSince1970) * 1_000_000_000)
        struct LokiLabelResponse: Codable { let data: [String]? }
        let res: LokiLabelResponse = try await get(
            path: "/api/datasources/proxy/uid/\(datasourceUID)/loki/api/v1/label/\(label)/values",
            queryItems: [
                URLQueryItem(name: "start", value: startNs),
                URLQueryItem(name: "end", value: endNs),
            ]
        )
        return (res.data ?? []).sorted()
    }

    public func lokiQueryRange(
        datasourceUID: String,
        query: String,
        range: TimeRangePreset,
        limit: Int = 250
    ) async throws -> [LogEntry] {
        if auth == .demo {
            return DemoDataProvider.lokiQueryRange(query: query, range: range, limit: limit)
        }
        let bounds = range.bounds()
        let startNs = String(Int64(bounds.from.timeIntervalSince1970) * 1_000_000_000)
        let endNs = String(Int64(bounds.to.timeIntervalSince1970) * 1_000_000_000)
        struct LokiStream: Codable {
            let stream: [String: String]?
            let values: [[String]]?
        }
        struct LokiData: Codable { let result: [LokiStream]? }
        struct LokiRangeResponse: Codable { let data: LokiData? }

        let res: LokiRangeResponse = try await get(
            path: "/api/datasources/proxy/uid/\(datasourceUID)/loki/api/v1/query_range",
            queryItems: [
                URLQueryItem(name: "query", value: query),
                URLQueryItem(name: "start", value: startNs),
                URLQueryItem(name: "end", value: endNs),
                URLQueryItem(name: "limit", value: String(limit)),
                URLQueryItem(name: "direction", value: "backward"),
            ]
        )

        // IDs must be stable across refreshes (live tail re-queries every few
        // seconds and Loki doesn't keep stream order), otherwise the list
        // rebuilds every row and interrupts scrolling. Derive them from content.
        var entries: [LogEntry] = []
        var seen: [String: Int] = [:]
        for stream in res.data?.result ?? [] {
            let labels = stream.stream ?? [:]
            var labelHasher = Hasher()
            for key in labels.keys.sorted() {
                labelHasher.combine(key)
                labelHasher.combine(labels[key])
            }
            let labelHash = labelHasher.finalize()
            for pair in stream.values ?? [] where pair.count >= 2 {
                let ns = Double(pair[0]) ?? 0
                let date = Date(timeIntervalSince1970: ns / 1_000_000_000.0)
                var lineHasher = Hasher()
                lineHasher.combine(labelHash)
                lineHasher.combine(pair[1])
                let baseID = "\(pair[0])-\(lineHasher.finalize())"
                let occurrence = seen[baseID, default: 0]
                seen[baseID] = occurrence + 1
                entries.append(LogEntry(
                    id: occurrence == 0 ? baseID : "\(baseID)-\(occurrence)",
                    timestamp: date,
                    line: pair[1],
                    labels: labels
                ))
            }
        }
        return entries.sorted { $0.timestamp > $1.timestamp }
    }

    // MARK: - Alerting (Grafana Alertmanager + Grafana Rules + Prometheus Rules)

    public func fetchAlertsSnapshot(prometheusUIDs: [String] = []) async -> AlertsSnapshot {
        if auth == .demo {
            return DemoDataProvider.alertsSnapshot()
        }
        async let amAlerts = loadAlertmanagerAlerts()
        async let grafanaRules = loadRules(path: "/api/prometheus/grafana/api/v1/rules", source: "Grafana")

        var promActive: [GrafanaActiveAlert] = []
        var promRules: [AlertRuleItem] = []
        var promFailed = false
        let limitedPromUIDs = Array(prometheusUIDs.prefix(12))
        let maxConcurrentRuleProbes = 3
        await withTaskGroup(of: (active: [GrafanaActiveAlert], rules: [AlertRuleItem], failed: Bool).self) { group in
            var nextIndex = 0

            func enqueueNext() {
                guard !Task.isCancelled, nextIndex < limitedPromUIDs.count else { return }
                let uid = limitedPromUIDs[nextIndex]
                nextIndex += 1
                group.addTask {
                    guard !Task.isCancelled else { return ([], [], true) }
                    return await self.loadRules(
                        path: "/api/datasources/proxy/uid/\(uid)/api/v1/rules",
                        source: "Prometheus"
                    )
                }
            }

            for _ in 0..<min(maxConcurrentRuleProbes, limitedPromUIDs.count) {
                enqueueNext()
            }

            for await (active, rules, failed) in group {
                if Task.isCancelled {
                    group.cancelAll()
                    promFailed = true
                    break
                }
                promActive.append(contentsOf: active)
                promRules.append(contentsOf: rules)
                promFailed = promFailed || failed
                enqueueNext()
            }
        }

        let (amResult, grafanaResult) = await (amAlerts, grafanaRules)
        let am = amResult.alerts
        let (gActive, gRules) = (grafanaResult.active, grafanaResult.rules)
        var failedSources: Set<String> = []
        if amResult.failed || grafanaResult.failed { failedSources.insert("Grafana") }
        if promFailed { failedSources.insert("Prometheus") }

        // Merge active alerts, deduplicating by fingerprint/id.
        var seen: Set<String> = []
        var mergedActive: [GrafanaActiveAlert] = []
        for alert in am + gActive + promActive {
            if seen.insert(alert.id).inserted {
                mergedActive.append(alert)
            }
        }
        mergedActive.sort { lhs, rhs in
            if lhs.isSilenced != rhs.isSilenced { return !lhs.isSilenced }
            if lhs.severity != rhs.severity {
                let rank: (AlertSeverity) -> Int = { $0 == .critical ? 0 : ($0 == .warning ? 1 : 2) }
                return rank(lhs.severity) < rank(rhs.severity)
            }
            return (lhs.startsAt ?? .distantPast) > (rhs.startsAt ?? .distantPast)
        }

        let allRules = (gRules + promRules).sorted { lhs, rhs in
            let rank: (AlertRuleState) -> Int = {
                switch $0 {
                case .firing: return 0
                case .error: return 1
                case .pending: return 2
                case .nodata: return 3
                case .inactive: return 4
                }
            }
            if rank(lhs.state) != rank(rhs.state) { return rank(lhs.state) < rank(rhs.state) }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }

        return AlertsSnapshot(
            activeAlerts: mergedActive,
            rules: allRules,
            fetchedAt: Date(),
            failedSources: failedSources
        )
    }

    private func loadAlertmanagerAlerts() async -> (alerts: [GrafanaActiveAlert], failed: Bool) {
        do {
            return (try await fetchAlertmanagerAlerts(), false)
        } catch {
            return ([], Self.isTransientAlertFailure(error))
        }
    }

    private func loadRules(path: String, source: String) async -> (active: [GrafanaActiveAlert], rules: [AlertRuleItem], failed: Bool) {
        do {
            let (active, rules) = try await fetchRulesEndpoint(path: path, source: source)
            return (active, rules, false)
        } catch {
            return ([], [], Self.isTransientAlertFailure(error))
        }
    }

    /// A source that answers "not here" (no ruler on this datasource, alerting turned off, no
    /// permission) says the same every time, so an empty answer from it is a real one. Anything
    /// else (timeout, offline, 5xx, rate limit, unreadable body, cancelled) means we don't know.
    static func isTransientAlertFailure(_ error: Error) -> Bool {
        if case GrafanaError.httpStatus(let code, _) = error, [400, 403, 404, 405, 501].contains(code) {
            return false
        }
        return true
    }

    private func fetchAlertmanagerAlerts() async throws -> [GrafanaActiveAlert] {
        struct AMStatus: Codable { let state: String? }
        struct AMAlert: Codable {
            let fingerprint: String?
            let labels: [String: String]?
            let annotations: [String: String]?
            let startsAt: String?
            let generatorURL: String?
            let status: AMStatus?
        }
        let raw: [AMAlert] = try await get(
            path: "/api/alertmanager/grafana/api/v2/alerts",
            timeout: 8,
            useBackgroundSession: true
        )
        return raw.enumerated().map { idx, item in
            let labels = item.labels ?? [:]
            let annotations = item.annotations ?? [:]
            let name = labels["alertname"] ?? annotations["summary"] ?? "Grafana Alert"
            let summary = annotations["summary"] ?? annotations["description"] ?? name
            let description = annotations["description"] ?? ""
            let severity = AlertSeverity.from(labels["severity"])
            let id = item.fingerprint ?? "am-\(idx)-\(name)"
            let startsAt = item.startsAt.flatMap { Self.parseTimestamp(.string($0)) }
            return GrafanaActiveAlert(
                id: id,
                name: name,
                summary: summary,
                description: description,
                severity: severity,
                state: item.status?.state ?? "active",
                source: "Grafana",
                startsAt: startsAt,
                labels: labels,
                annotations: annotations,
                generatorURL: item.generatorURL
            )
        }
    }

    private func fetchRulesEndpoint(path: String, source: String) async throws -> ([GrafanaActiveAlert], [AlertRuleItem]) {
        struct PromAlertInstance: Codable {
            let labels: [String: String]?
            let annotations: [String: String]?
            let state: String?
            let activeAt: String?
        }
        struct PromRule: Codable {
            let name: String
            let state: String?
            let type: String?
            let labels: [String: String]?
            let annotations: [String: String]?
            let alerts: [PromAlertInstance]?
            let lastEvaluation: String?
        }
        struct PromGroup: Codable {
            let name: String
            let rules: [PromRule]?
        }
        struct PromRulesData: Codable {
            let groups: [PromGroup]?
        }
        struct PromRulesResponse: Codable {
            let data: PromRulesData?
        }

        let res: PromRulesResponse = try await get(
            path: path,
            timeout: 8,
            useBackgroundSession: true
        )
        var rulesOut: [AlertRuleItem] = []
        var activeOut: [GrafanaActiveAlert] = []

        for group in res.data?.groups ?? [] {
            for (rIdx, rule) in (group.rules ?? []).enumerated() {
                if let type = rule.type, type != "alerting" { continue }
                let state = AlertRuleState.from(rule.state)
                let summary = rule.annotations?["summary"] ?? rule.annotations?["description"] ?? ""
                let lastEval = rule.lastEvaluation.flatMap { Self.parseTimestamp(.string($0)) }
                rulesOut.append(AlertRuleItem(
                    id: "\(source)-\(group.name)-\(rIdx)-\(rule.name)",
                    name: rule.name,
                    group: group.name,
                    source: source,
                    state: state,
                    summary: summary,
                    lastEvaluation: lastEval
                ))

                if source == "Prometheus" {
                    for (aIdx, inst) in (rule.alerts ?? []).enumerated() where (inst.state ?? "").lowercased() == "firing" {
                        let labels = inst.labels ?? rule.labels ?? [:]
                        let annotations = inst.annotations ?? rule.annotations ?? [:]
                        let instanceTag = labels["instance"] ?? labels["job"] ?? "\(aIdx)"
                        activeOut.append(GrafanaActiveAlert(
                            id: "prom:\(rule.name):\(instanceTag)",
                            name: rule.name,
                            summary: annotations["summary"] ?? rule.name,
                            description: annotations["description"] ?? "",
                            severity: AlertSeverity.from(labels["severity"] ?? "critical"),
                            state: "active",
                            source: "Prometheus",
                            startsAt: inst.activeAt.flatMap { Self.parseTimestamp(.string($0)) },
                            labels: labels,
                            annotations: annotations,
                            generatorURL: nil
                        ))
                    }
                }
            }
        }
        return (activeOut, rulesOut)
    }

    // MARK: - DataFrame -> Native Render Parsing

    public static func parsePanel(_ panel: GrafanaPanel, frames: [(DataFrame, PanelTarget)]) -> PanelRenderData {
        guard !frames.isEmpty else { return .empty }
        let defaults = panel.fieldConfig?.defaults

        switch panel.type {
        case "stat":
            let entries = extractLabeledValues(frames: frames).prefix(40)
            var items: [StatItem] = []
            for entry in entries {
                if let num = entry.value {
                    let formatted = UnitFormatter.format(
                        value: num,
                        unit: defaults?.unit,
                        decimals: defaults?.decimals,
                        mappings: defaults?.mappings
                    )
                    let color = formatted.mappedColor ?? UnitFormatter.thresholdColor(for: num, config: defaults?.thresholds)
                    items.append(StatItem(
                        id: entry.id,
                        label: entry.label,
                        formattedValue: formatted.text,
                        rawValue: num,
                        color: color,
                        sparkline: entry.sparkline
                    ))
                } else if let str = entry.textValue {
                    items.append(StatItem(
                        id: entry.id,
                        label: entry.label,
                        formattedValue: str,
                        rawValue: nil,
                        color: .accent
                    ))
                }
            }
            return items.isEmpty ? .empty : .stat(items)

        case "gauge", "bargauge":
            let entries = Array(extractLabeledValues(frames: frames).prefix(40))
            let rawMax = entries.compactMap(\.value).max() ?? 100
            let defaultMax: Double = (defaults?.unit == "percent") ? 100 : (defaults?.unit == "percentunit" ? 1 : max(rawMax, 1))
            let minBound = defaults?.min ?? 0
            let maxBound = defaults?.max ?? defaultMax

            let gauges: [GaugeItem] = entries.compactMap { entry in
                guard let num = entry.value else { return nil }
                let formatted = UnitFormatter.format(
                    value: num,
                    unit: defaults?.unit,
                    decimals: defaults?.decimals,
                    mappings: defaults?.mappings
                )
                let color = formatted.mappedColor ?? UnitFormatter.thresholdColor(for: num, config: defaults?.thresholds)
                return GaugeItem(
                    id: entry.id,
                    label: entry.label,
                    formattedValue: formatted.text,
                    rawValue: num,
                    minValue: minBound,
                    maxValue: maxBound,
                    color: color
                )
            }
            if gauges.isEmpty { return .empty }
            return panel.type == "gauge" ? .gauge(gauges) : .barGauge(gauges)

        case "piechart":
            let entries = extractLabeledValues(frames: frames).prefix(24)
            let slices: [PieSlice] = entries.compactMap { entry in
                guard let num = entry.value, num > 0 else { return nil }
                let formatted = UnitFormatter.format(
                    value: num,
                    unit: defaults?.unit,
                    decimals: defaults?.decimals,
                    mappings: defaults?.mappings
                )
                return PieSlice(id: entry.id, label: entry.label, value: num, formattedValue: formatted.text)
            }
            return slices.isEmpty ? .empty : .pieChart(slices)

        case "timeseries", "barchart":
            let maxSeries = 12
            let maxPointsPerSeries = 240
            var lines: [TimeSeriesLine] = []
            for (fIdx, (frame, target)) in frames.enumerated() {
                guard lines.count < maxSeries else { break }
                guard let fields = frame.schema?.fields, let columns = frame.data?.values, !columns.isEmpty else { continue }
                guard let timeIdx = fields.firstIndex(where: { $0.type == "time" || $0.name.lowercased() == "time" }),
                      timeIdx < columns.count else { continue }
                let timeCol = columns[timeIdx]
                let parsedTimes = timeCol.map { parseTimestamp($0) }
                for (cIdx, field) in fields.enumerated() where cIdx != timeIdx {
                    guard lines.count < maxSeries else { break }
                    guard cIdx < columns.count else { continue }
                    let valCol = columns[cIdx]
                    let count = min(parsedTimes.count, valCol.count)
                    var points: [TimeSeriesPoint] = []
                    points.reserveCapacity(min(count, maxPointsPerSeries))
                    var isSorted = true
                    var previousDate: Date?
                    for i in 0..<count {
                        guard let date = parsedTimes[i], let val = valCol[i].doubleValue, val.isFinite else { continue }
                        if let prev = previousDate, date < prev {
                            isSorted = false
                        }
                        previousDate = date
                        points.append(TimeSeriesPoint(id: i, date: date, value: val))
                    }
                    guard !points.isEmpty else { continue }
                    if !isSorted {
                        points.sort { $0.date < $1.date }
                    }
                    if points.count > maxPointsPerSeries {
                        points = downsamplePoints(points, maxPoints: maxPointsPerSeries)
                    }
                    let name = TemplateEngine.formatLegend(
                        target.legendFormat,
                        labels: field.labels,
                        fallback: field.config?.displayName ?? field.config?.displayNameFromDS ?? field.name
                    )
                    lines.append(TimeSeriesLine(id: "\(fIdx)-\(cIdx)-\(name)", name: name, points: points))
                }
            }
            return lines.isEmpty ? .empty : .timeSeries(lines, barStyle: panel.isBarStyle, unit: defaults?.unit, decimals: defaults?.decimals)

        case "logs":
            var logs: [LogEntry] = []
            for (fIdx, (frame, _)) in frames.enumerated() {
                guard let fields = frame.schema?.fields, let columns = frame.data?.values else { continue }
                let tsIdx = fields.firstIndex(where: { $0.type == "time" || $0.name == "Time" || $0.name == "time" || $0.name == "tsNs" })
                let lineIdx = fields.firstIndex(where: { $0.name == "Line" || $0.name == "line" || $0.name == "body" })
                let labelsIdx = fields.firstIndex(where: { $0.name == "labels" || $0.name == "Labels" })
                guard let lineIdx, lineIdx < columns.count else { continue }
                let lineCol = columns[lineIdx]
                for row in 0..<lineCol.count {
                    guard let text = lineCol[row].stringValue else { continue }
                    let date: Date
                    if let tsIdx, tsIdx < columns.count, row < columns[tsIdx].count, let parsed = parseTimestamp(columns[tsIdx][row]) {
                        date = parsed
                    } else {
                        date = Date()
                    }
                    var labels: [String: String] = [:]
                    if let labelsIdx, labelsIdx < columns.count, row < columns[labelsIdx].count {
                        let cell = columns[labelsIdx][row]
                        if let obj = cell.objectValue {
                            for (k, v) in obj {
                                if let s = v.stringValue { labels[k] = s }
                            }
                        } else if let jsonStr = cell.stringValue,
                                  let data = jsonStr.data(using: .utf8),
                                  let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                            for (k, v) in parsed {
                                labels[k] = String(describing: v)
                            }
                        }
                    }
                    logs.append(LogEntry(id: "\(fIdx)-\(row)-\(date.timeIntervalSince1970)", timestamp: date, line: text, labels: labels))
                }
            }
            logs.sort { $0.timestamp > $1.timestamp }
            return logs.isEmpty ? .empty : .logs(logs)

        default:
            // Table or generic fallback
            guard let first = frames.first?.0,
                  let fields = first.schema?.fields,
                  let columns = first.data?.values,
                  !fields.isEmpty else { return .empty }
            let colNames = fields.map { $0.config?.displayName ?? $0.name }
            let rowCount = columns.map(\.count).max() ?? 0
            var rows: [[String]] = []
            for r in 0..<min(rowCount, 50) {
                var row: [String] = []
                for c in 0..<fields.count {
                    if c < columns.count && r < columns[c].count {
                        let cell = columns[c][r]
                        if fields[c].type == "time", let d = parseTimestamp(cell) {
                            row.append(Self.shortDateFormatter.string(from: d))
                        } else {
                            row.append(cell.stringValue ?? "—")
                        }
                    } else {
                        row.append("—")
                    }
                }
                rows.append(row)
            }
            return rows.isEmpty ? .empty : .table(columns: colNames, rows: rows)
        }
    }

    private struct ExtractedValue {
        let id: String
        let label: String
        let value: Double?
        let textValue: String?
        let sparkline: [Double]
    }

    /// Extracts labeled values from either Prometheus-style time-series frames OR SQL `(label, value)` table frames.
    private static func extractLabeledValues(frames: [(DataFrame, PanelTarget)]) -> [ExtractedValue] {
        var out: [ExtractedValue] = []
        for (fIdx, (frame, target)) in frames.enumerated() {
            guard let fields = frame.schema?.fields, let columns = frame.data?.values, !columns.isEmpty else { continue }

            // SQL 2-column (string label, numeric value) table pattern (e.g. SELECT region, value FROM ...)
            if fields.count == 2,
               fields[0].type == "string",
               fields[1].type == "number",
               columns.count >= 2,
               columns[0].count > 1
            {
                let count = min(columns[0].count, columns[1].count)
                for r in 0..<count {
                    let lbl = columns[0][r].stringValue ?? "Row \(r + 1)"
                    let val = columns[1][r].doubleValue
                    out.append(ExtractedValue(
                        id: "\(fIdx)-r\(r)-\(lbl)",
                        label: lbl,
                        value: val,
                        textValue: val == nil ? columns[1][r].stringValue : nil,
                        sparkline: []
                    ))
                }
                continue
            }

            // Standard time-series or single-row numeric columns
            for (cIdx, field) in fields.enumerated() {
                if field.type == "time" { continue }
                guard cIdx < columns.count else { continue }
                let col = columns[cIdx]
                guard let last = col.last(where: { $0 != .null }) else { continue }
                let label = TemplateEngine.formatLegend(
                    target.legendFormat,
                    labels: field.labels,
                    fallback: field.config?.displayName ?? field.config?.displayNameFromDS ?? field.name
                )
                let nums = col.compactMap(\.doubleValue)
                let spark: [Double] = nums.count >= 3 ? downsample(nums, maxPoints: 36) : []
                out.append(ExtractedValue(
                    id: "\(fIdx)-\(cIdx)-\(label)",
                    label: label,
                    value: last.doubleValue,
                    textValue: last.doubleValue == nil ? last.stringValue : nil,
                    sparkline: spark
                ))
            }
        }
        return out
    }

    private static func downsample(_ values: [Double], maxPoints: Int) -> [Double] {
        guard values.count > maxPoints, maxPoints > 1 else { return values }
        let step = Double(values.count - 1) / Double(maxPoints - 1)
        return (0..<maxPoints).map { i in
            values[min(values.count - 1, Int((Double(i) * step).rounded()))]
        }
    }

    private static func downsamplePoints(_ points: [TimeSeriesPoint], maxPoints: Int) -> [TimeSeriesPoint] {
        guard points.count > maxPoints, maxPoints > 1 else { return points }
        let step = Double(points.count - 1) / Double(maxPoints - 1)
        return (0..<maxPoints).map { i in
            let pt = points[min(points.count - 1, Int((Double(i) * step).rounded()))]
            return TimeSeriesPoint(id: i, date: pt.date, value: pt.value)
        }
    }

    private static let shortDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f
    }()

    private static let isoFractionalStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private static let isoStandardStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: false)

    public static func parseTimestamp(_ value: JSONValue) -> Date? {
        switch value {
        case .number(let n):
            guard n.isFinite else { return nil }
            if n > 1e15 { return Date(timeIntervalSince1970: n / 1_000_000_000.0) } // ns
            if n > 1e11 { return Date(timeIntervalSince1970: n / 1_000.0) }          // ms
            return Date(timeIntervalSince1970: n)                                     // s
        case .string(let s):
            if let num = Double(s), num.isFinite {
                if num > 1e15 { return Date(timeIntervalSince1970: num / 1_000_000_000.0) }
                if num > 1e11 { return Date(timeIntervalSince1970: num / 1_000.0) }
                return Date(timeIntervalSince1970: num)
            }
            if let d = try? isoFractionalStyle.parse(s) { return d }
            return try? isoStandardStyle.parse(s)
        default:
            return nil
        }
    }

    // MARK: - HTTP Helpers

    public static func applyRequestHeaders(
        to request: inout URLRequest,
        auth: GrafanaAuth,
        customHeaders: [CustomHTTPHeader]
    ) {
        for header in customHeaders where header.isValid {
            request.setValue(header.trimmedValue, forHTTPHeaderField: header.trimmedName)
        }
        if let authValue = auth.authorizationHeaderValue {
            request.setValue(authValue, forHTTPHeaderField: "Authorization")
        }
        request.setValue("application/json", forHTTPHeaderField: "Accept")
    }

    private func get<T: Decodable>(
        path: String,
        queryItems: [URLQueryItem] = [],
        timeout: TimeInterval = 15,
        useBackgroundSession: Bool = false
    ) async throws -> T {
        var components = URLComponents(url: baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)
        if !queryItems.isEmpty {
            components?.queryItems = queryItems
            // Go's url.QueryUnescape (Grafana proxy + Loki) decodes literal '+' as space, whereas
            // RFC 3986 URLComponents leaves '+' unescaped. Percent-encode '+' so LogQL regexes like `.+` survive.
            if let encoded = components?.percentEncodedQuery {
                components?.percentEncodedQuery = encoded.replacingOccurrences(of: "+", with: "%2B")
            }
        }
        guard let url = components?.url else { throw GrafanaError.invalidURL }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = timeout
        Self.applyRequestHeaders(to: &req, auth: auth, customHeaders: customHeaders)
        return try await execute(req, useBackgroundSession: useBackgroundSession)
    }

    private func post<T: Decodable, Body: Encodable>(path: String, body: Body) async throws -> T {
        let url = baseURL.appendingPathComponent(path)
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 20
        Self.applyRequestHeaders(to: &req, auth: auth, customHeaders: customHeaders)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(body)
        return try await execute(req, useBackgroundSession: false)
    }

    /// Sends any request, such as a write to Grafana's admin or provisioning APIs, and returns the
    /// response body. Throws `GrafanaError.httpStatus` for a status outside 200–299.
    func send(
        _ method: String,
        path: String,
        queryItems: [URLQueryItem] = [],
        json body: JSONValue? = nil,
        headers: [String: String] = [:]
    ) async throws -> Data {
        var components = URLComponents(url: baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)
        if !queryItems.isEmpty {
            components?.queryItems = queryItems
        }
        guard let url = components?.url else { throw GrafanaError.invalidURL }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = 20
        Self.applyRequestHeaders(to: &req, auth: auth, customHeaders: customHeaders)
        for (name, value) in headers {
            req.setValue(value, forHTTPHeaderField: name)
        }
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONEncoder().encode(body)
        }
        return try await executeRaw(req, useBackgroundSession: false)
    }

    private func executeRaw(_ request: URLRequest, useBackgroundSession: Bool) async throws -> Data {
        let targetSession = useBackgroundSession ? alertSession : session
        let (data, response) = try await targetSession.data(for: request)
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else {
            throw GrafanaError.httpStatus(0, "No HTTP response")
        }
        guard (200..<300).contains(http.statusCode) else {
            let preview = String(data: data.prefix(200), encoding: .utf8) ?? ""
            throw GrafanaError.httpStatus(http.statusCode, preview)
        }
        return data
    }

    private func execute<T: Decodable>(_ request: URLRequest, useBackgroundSession: Bool = false) async throws -> T {
        let data = try await executeRaw(request, useBackgroundSession: useBackgroundSession)
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw GrafanaError.decodingFailed(error.localizedDescription)
        }
    }
}
