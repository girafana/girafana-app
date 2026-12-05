import AppIntents
import Charts
import SwiftUI
import WidgetKit

// MARK: - Interactive Refresh Intent (iOS 17+)

struct RefreshGirafanaWidgetIntent: AppIntent {
    static var title: LocalizedStringResource { "Refresh Girafana Widget" }
    static var description: IntentDescription { "Fetches the latest metrics and alerts from Grafana." }

    func perform() async throws -> some IntentResult {
        WidgetCenter.shared.reloadAllTimelines()
        return .result()
    }
}

// MARK: - Per-Widget Configuration (AppEntity + WidgetConfigurationIntent)

enum WidgetTimeRangeOption: String, AppEnum {
    case m15 = "15m"
    case h1 = "1h"
    case h6 = "6h"
    case h24 = "24h"
    case d7 = "7d"
    case d30 = "30d"

    static var typeDisplayRepresentation: TypeDisplayRepresentation {
        "Time Range"
    }

    static var caseDisplayRepresentations: [WidgetTimeRangeOption: DisplayRepresentation] {
        [
            .m15: "Last 15 minutes",
            .h1: "Last 1 hour",
            .h6: "Last 6 hours",
            .h24: "Last 24 hours",
            .d7: "Last 7 days",
            .d30: "Last 30 days",
        ]
    }

    var preset: TimeRangePreset {
        TimeRangePreset(rawValue: rawValue) ?? .h6
    }
}

struct PanelEntity: AppEntity, Identifiable, Hashable, Sendable, Codable {
    let id: String // "\(serverID):\(dashboardUID):\(panelID)" or legacy "\(dashboardUID):\(panelID)"
    let serverID: UUID?
    let serverName: String?
    let dashboardUID: String
    let dashboardTitle: String
    let panelID: Int
    let panelTitle: String

    static var typeDisplayRepresentation: TypeDisplayRepresentation {
        "Grafana Panel"
    }

    static var defaultQuery: PanelEntityQuery {
        PanelEntityQuery()
    }

    var displayRepresentation: DisplayRepresentation {
        let subtitle: String
        if let serverName, !serverName.isEmpty, CredentialStore.shared.loadServers().count > 1 {
            subtitle = "\(serverName) · \(dashboardTitle)"
        } else {
            subtitle = dashboardTitle
        }
        return DisplayRepresentation(
            title: "\(panelTitle)",
            subtitle: "\(subtitle)"
        )
    }

    init(
        serverID: UUID? = nil,
        serverName: String? = nil,
        dashboardUID: String,
        dashboardTitle: String,
        panelID: Int,
        panelTitle: String
    ) {
        self.id = PinnedPanelConfig.makeID(serverID: serverID, dashboardUID: dashboardUID, panelID: panelID)
        self.serverID = serverID
        self.serverName = serverName
        self.dashboardUID = dashboardUID
        self.dashboardTitle = dashboardTitle
        self.panelID = panelID
        self.panelTitle = panelTitle
    }

    init(from pinned: PinnedPanelConfig) {
        self.init(
            serverID: pinned.serverID,
            serverName: pinned.serverName,
            dashboardUID: pinned.dashboardUID,
            dashboardTitle: pinned.dashboardTitle,
            panelID: pinned.panelID,
            panelTitle: pinned.panelTitle
        )
    }
}

struct PanelEntityQuery: EntityStringQuery {
    private static let cacheKey = "girafana.widget.panelCatalogCache.v2"

    func entities(for identifiers: [String]) async throws -> [PanelEntity] {
        let wanted = Set(identifiers)
        let catalog = await loadCatalog()
        let byID = Dictionary(uniqueKeysWithValues: catalog.map { ($0.id, $0) })
        let store = CredentialStore.shared

        return identifiers.compactMap { id -> PanelEntity? in
            if let found = byID[id] { return found }
            // Fallback parse for both 3-part ("serverUUID:dashboardUID:panelID") and legacy 2-part ("dashboardUID:panelID")
            let parts = id.split(separator: ":")
            if parts.count >= 3,
               let parsedServerID = UUID(uuidString: String(parts[0])),
               let pid = Int(parts.last ?? "")
            {
                let dashUID = parts[1..<(parts.count - 1)].joined(separator: ":")
                return PanelEntity(
                    serverID: parsedServerID,
                    serverName: store.server(id: parsedServerID)?.displayName,
                    dashboardUID: dashUID,
                    dashboardTitle: dashUID,
                    panelID: pid,
                    panelTitle: "Panel \(pid)"
                )
            } else if parts.count == 2, let pid = Int(parts[1]) {
                return PanelEntity(
                    serverID: nil,
                    serverName: nil,
                    dashboardUID: String(parts[0]),
                    dashboardTitle: String(parts[0]),
                    panelID: pid,
                    panelTitle: "Panel \(pid)"
                )
            }
            return nil
        }.filter { wanted.contains($0.id) }
    }

    func suggestedEntities() async throws -> [PanelEntity] {
        await loadCatalog()
    }

    func entities(matching string: String) async throws -> [PanelEntity] {
        let q = string.trimmingCharacters(in: .whitespacesAndNewlines)
        let all = await loadCatalog()
        guard !q.isEmpty else { return all }
        return all.filter {
            $0.panelTitle.localizedCaseInsensitiveContains(q)
                || $0.dashboardTitle.localizedCaseInsensitiveContains(q)
                || ($0.serverName?.localizedCaseInsensitiveContains(q) == true)
        }
    }

    /// Returns pinned panels first, followed by all stat/gauge/timeseries/barchart panels fetched from all configured Grafana servers.
    private func loadCatalog() async -> [PanelEntity] {
        let store = CredentialStore.shared
        var seen: Set<String> = []
        var result: [PanelEntity] = []

        // 1. Pinned panels always appear first
        for pin in store.loadPinnedPanels() {
            let entity = PanelEntity(from: pin)
            if seen.insert(entity.id).inserted {
                result.append(entity)
            }
        }

        // 2. Fetch live panels from all configured servers in parallel
        let servers = store.loadServers()
        if !servers.isEmpty {
            var fetched: [PanelEntity] = []
            await withTaskGroup(of: [PanelEntity].self) { serverGroup in
                for server in servers {
                    serverGroup.addTask {
                        guard let client = try? GrafanaClient.fromProfile(server, store: store),
                              let dashboards = try? await client.listDashboards()
                        else { return [] }

                        var serverItems: [PanelEntity] = []
                        await withTaskGroup(of: [PanelEntity].self) { dashGroup in
                            for dash in dashboards {
                                dashGroup.addTask {
                                    guard let doc = try? await client.fetchDashboard(uid: dash.uid) else { return [] }
                                    let allPanels = (doc.panels ?? []).flatMap { [$0] + ($0.panels ?? []) }
                                    return allPanels
                                        .filter { ["stat", "gauge", "bargauge", "piechart", "timeseries", "barchart"].contains($0.type) }
                                        .map { panel in
                                            PanelEntity(
                                                serverID: server.id,
                                                serverName: server.displayName,
                                                dashboardUID: dash.uid,
                                                dashboardTitle: dash.title,
                                                panelID: panel.id,
                                                panelTitle: panel.displayTitle
                                            )
                                        }
                                }
                            }
                            for await items in dashGroup {
                                serverItems.append(contentsOf: items)
                            }
                        }
                        return serverItems
                    }
                }
                for await items in serverGroup {
                    fetched.append(contentsOf: items)
                }
            }

            fetched.sort { lhs, rhs in
                let lhsServer = lhs.serverName ?? ""
                let rhsServer = rhs.serverName ?? ""
                if lhsServer != rhsServer {
                    return lhsServer.localizedCaseInsensitiveCompare(rhsServer) == .orderedAscending
                }
                if lhs.dashboardTitle != rhs.dashboardTitle {
                    return lhs.dashboardTitle.localizedCaseInsensitiveCompare(rhs.dashboardTitle) == .orderedAscending
                }
                return lhs.panelTitle.localizedCaseInsensitiveCompare(rhs.panelTitle) == .orderedAscending
            }

            if !fetched.isEmpty, let data = try? JSONEncoder().encode(fetched) {
                UserDefaults.standard.set(data, forKey: Self.cacheKey)
            }
            for item in fetched where seen.insert(item.id).inserted {
                result.append(item)
            }
        } else if let data = UserDefaults.standard.data(forKey: Self.cacheKey),
                  let cached = try? JSONDecoder().decode([PanelEntity].self, from: data)
        {
            for item in cached where seen.insert(item.id).inserted {
                result.append(item)
            }
        }

        return result
    }
}

struct GirafanaPanelConfigIntent: WidgetConfigurationIntent {
    static var title: LocalizedStringResource { "Girafana Panels" }
    static var description: IntentDescription {
        "Pick different Grafana panels and time ranges for each Home Screen widget."
    }

    @Parameter(title: "Panel 1")
    var panel1: PanelEntity?

    @Parameter(title: "Panel 2")
    var panel2: PanelEntity?

    @Parameter(title: "Panel 3")
    var panel3: PanelEntity?

    @Parameter(title: "Panel 4")
    var panel4: PanelEntity?

    @Parameter(title: "Panel 5")
    var panel5: PanelEntity?

    @Parameter(title: "Panel 6")
    var panel6: PanelEntity?

    @Parameter(title: "Time Range", default: .h6)
    var timeRange: WidgetTimeRangeOption

    func resolvedSelections(limit: Int, fallbackPinned: [PinnedPanelConfig]) -> [PinnedPanelConfig] {
        let chosen = [panel1, panel2, panel3, panel4, panel5, panel6].compactMap { $0 }
        let preset = timeRange.preset
        if !chosen.isEmpty {
            return Array(chosen.prefix(limit)).map { entity in
                PinnedPanelConfig(
                    serverID: entity.serverID,
                    serverName: entity.serverName,
                    dashboardUID: entity.dashboardUID,
                    dashboardTitle: entity.dashboardTitle,
                    panelID: entity.panelID,
                    panelTitle: entity.panelTitle,
                    timeRange: preset
                )
            }
        }
        return Array(fallbackPinned.prefix(limit)).map { pin in
            PinnedPanelConfig(
                serverID: pin.serverID,
                serverName: pin.serverName,
                dashboardUID: pin.dashboardUID,
                dashboardTitle: pin.dashboardTitle,
                panelID: pin.panelID,
                panelTitle: pin.panelTitle,
                timeRange: preset
            )
        }
    }
}

// MARK: - Server Entity (for Alerts Widget)

struct ServerEntity: AppEntity, Identifiable, Hashable, Sendable, Codable {
    let id: String // UUID string
    let name: String
    let host: String

    static var typeDisplayRepresentation: TypeDisplayRepresentation {
        "Grafana Server"
    }

    static var defaultQuery: ServerEntityQuery {
        ServerEntityQuery()
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)", subtitle: "\(host)")
    }

    init(from profile: ServerProfile) {
        self.id = profile.id.uuidString
        self.name = profile.displayName
        self.host = profile.hostDisplay
    }
}

struct ServerEntityQuery: EntityQuery {
    func entities(for identifiers: [String]) async throws -> [ServerEntity] {
        let wanted = Set(identifiers)
        return CredentialStore.shared.loadServers()
            .map(ServerEntity.init(from:))
            .filter { wanted.contains($0.id) }
    }

    func suggestedEntities() async throws -> [ServerEntity] {
        CredentialStore.shared.loadServers().map(ServerEntity.init(from:))
    }
}

struct GirafanaAlertsConfigIntent: WidgetConfigurationIntent {
    static var title: LocalizedStringResource { "Girafana Alerts" }
    static var description: IntentDescription {
        "Monitor alerts across all enabled Grafana servers or pick a single server."
    }

    @Parameter(title: "Server")
    var server: ServerEntity?
}

// MARK: - 1. Pinned / Custom Panels Widget

struct GirafanaWidgetEntry: TimelineEntry {
    let date: Date
    let panels: [RenderedWidgetPanel]
    let timeRangeLabel: String
    let statusNote: String?
    let requiresProUpgrade: Bool

    init(
        date: Date,
        panels: [RenderedWidgetPanel],
        timeRangeLabel: String,
        statusNote: String?,
        requiresProUpgrade: Bool = false
    ) {
        self.date = date
        self.panels = panels
        self.timeRangeLabel = timeRangeLabel
        self.statusNote = statusNote
        self.requiresProUpgrade = requiresProUpgrade
    }
}

struct RenderedWidgetPanel: Identifiable, Sendable {
    let id: String
    let serverID: UUID?
    let dashboardUID: String
    let title: String
    let subtitle: String
    let data: PanelRenderData

    var deepLinkURL: URL? {
        if let serverID {
            return URL(string: "girafana://dashboard/\(dashboardUID)?server=\(serverID.uuidString)")
        }
        return URL(string: "girafana://dashboard/\(dashboardUID)")
    }
}

struct GirafanaTimelineProvider: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> GirafanaWidgetEntry {
        GirafanaWidgetEntry(
            date: Date(),
            panels: [
                RenderedWidgetPanel(
                    id: "placeholder-1",
                    serverID: nil,
                    dashboardUID: "production-servers",
                    title: "CPU used",
                    subtitle: "Production servers",
                    data: .timeSeries(
                        [
                            TimeSeriesLine(
                                id: "s1",
                                name: "api-1",
                                points: (0..<12).map { i in
                                    TimeSeriesPoint(
                                        id: i,
                                        date: Date().addingTimeInterval(Double(i - 12) * 300),
                                        value: [4.2, 5.1, 4.8, 6.4, 14.2, 8.9, 6.1, 5.5, 5.8, 7.2, 6.4, 5.9][i]
                                    )
                                }
                            ),
                        ],
                        barStyle: false,
                        unit: "percent",
                        decimals: 1
                    )
                ),
                RenderedWidgetPanel(
                    id: "placeholder-2",
                    serverID: nil,
                    dashboardUID: "production-servers",
                    title: "Host exporters",
                    subtitle: "Production servers",
                    data: .stat([
                        StatItem(id: "1", label: "api-1", formattedValue: "Up", rawValue: 1, color: .green),
                        StatItem(id: "2", label: "db-1", formattedValue: "Up", rawValue: 1, color: .green),
                        StatItem(id: "3", label: "db-2", formattedValue: "Up", rawValue: 1, color: .green),
                    ])
                ),
            ],
            timeRangeLabel: "6h",
            statusNote: nil
        )
    }

    func snapshot(for configuration: GirafanaPanelConfigIntent, in context: Context) async -> GirafanaWidgetEntry {
        if context.isPreview {
            return placeholder(in: context)
        }
        return await loadEntry(configuration: configuration, maxPanels: maxPanels(for: context.family))
    }

    func timeline(for configuration: GirafanaPanelConfigIntent, in context: Context) async -> Timeline<GirafanaWidgetEntry> {
        let entry = await loadEntry(configuration: configuration, maxPanels: maxPanels(for: context.family))
        let nextRefresh = Calendar.current.date(byAdding: .minute, value: 15, to: Date()) ?? Date().addingTimeInterval(900)
        return Timeline(entries: [entry], policy: .after(nextRefresh))
    }

    private func maxPanels(for family: WidgetFamily) -> Int {
        switch family {
        case .systemSmall: return 1
        case .systemMedium: return 4
        default: return 6
        }
    }

    private func loadEntry(configuration: GirafanaPanelConfigIntent, maxPanels: Int) async -> GirafanaWidgetEntry {
        let store = CredentialStore.shared
        let selected = configuration.resolvedSelections(limit: maxPanels, fallbackPinned: store.loadPinnedPanels())
        let rangeLabel = configuration.timeRange.preset.label

        guard !selected.isEmpty else {
            return GirafanaWidgetEntry(
                date: Date(),
                panels: [],
                timeRangeLabel: rangeLabel,
                statusNote: "Long-press → Edit Widget to pick panels, or pin any panel inside Girafana."
            )
        }

        let fallbackServerID = store.loadActiveServerID()
        let allServers = store.loadServers()
        let serversByID = Dictionary(uniqueKeysWithValues: allServers.map { ($0.id, $0) })

        guard fallbackServerID != nil || !allServers.isEmpty else {
            return GirafanaWidgetEntry(
                date: Date(),
                panels: [],
                timeRangeLabel: rangeLabel,
                statusNote: GrafanaError.missingCredentials.localizedDescription
            )
        }

        let isPro = store.loadProEntitlement().isPro
        let isDemoOnly = selected.allSatisfy { pin in
            let sid = pin.serverID ?? fallbackServerID
            return sid.flatMap { serversByID[$0]?.isDemo } == true
        }
        let gatedMultiPanel = (maxPanels > 1) && !isPro && !isDemoOnly
        let effectiveSelection = gatedMultiPanel ? Array(selected.prefix(1)) : selected

        struct ServerPinKey: Hashable, Sendable {
            let serverID: UUID?
            let dashboardUID: String
            let panelID: Int
        }

        let byServer: [UUID?: [PinnedPanelConfig]] = Dictionary(grouping: effectiveSelection) { pin in
            pin.serverID ?? fallbackServerID
        }
        let distinctServerCount = Set(effectiveSelection.compactMap { $0.serverID ?? fallbackServerID }).count
        let preset = configuration.timeRange.preset

        var resultsByKey: [ServerPinKey: PanelRenderData] = [:]
        var firstError: String?

        await withTaskGroup(of: (UUID?, [ServerPinKey: PanelRenderData], String?).self) { serverGroup in
            for (sid, pins) in byServer {
                serverGroup.addTask {
                    do {
                        let client = try GrafanaClient.fromStore(store, serverID: sid)
                        let byDashboard = Dictionary(grouping: pins, by: \.dashboardUID)
                        var docs: [String: DashboardDocument] = [:]
                        await withTaskGroup(of: (String, DashboardDocument?).self) { docGroup in
                            for uid in byDashboard.keys {
                                docGroup.addTask { (uid, try? await client.fetchDashboard(uid: uid)) }
                            }
                            for await (uid, doc) in docGroup {
                                if let doc { docs[uid] = doc }
                            }
                        }

                        var serverResults: [ServerPinKey: PanelRenderData] = [:]
                        await withTaskGroup(of: (String, [Int: PanelRenderData]).self) { queryGroup in
                            for (uid, dashPins) in byDashboard {
                                guard let doc = docs[uid] else { continue }
                                let all = (doc.panels ?? []).flatMap { [$0] + ($0.panels ?? []) }
                                let wantedIDs = Set(dashPins.map(\.panelID))
                                let matching = all.filter { wantedIDs.contains($0.id) }
                                guard !matching.isEmpty else { continue }
                                queryGroup.addTask {
                                    let queried = await client.queryPanels(matching, timeRange: preset)
                                    return (uid, queried)
                                }
                            }
                            for await (uid, queried) in queryGroup {
                                for (pid, data) in queried {
                                    serverResults[ServerPinKey(serverID: sid, dashboardUID: uid, panelID: pid)] = data
                                }
                            }
                        }
                        return (sid, serverResults, nil)
                    } catch {
                        return (sid, [:], error.localizedDescription)
                    }
                }
            }
            for await (_, map, err) in serverGroup {
                for (k, v) in map { resultsByKey[k] = v }
                if firstError == nil, let err { firstError = err }
            }
        }

        if resultsByKey.isEmpty, let firstError {
            return GirafanaWidgetEntry(date: Date(), panels: [], timeRangeLabel: rangeLabel, statusNote: firstError)
        }

        let rendered: [RenderedWidgetPanel] = effectiveSelection.map { pin in
            let sid = pin.serverID ?? fallbackServerID
            let key = ServerPinKey(serverID: sid, dashboardUID: pin.dashboardUID, panelID: pin.panelID)
            let data = resultsByKey[key] ?? .empty
            let serverLabel = sid.flatMap { serversByID[$0]?.displayName } ?? pin.serverName
            let subtitle: String
            if distinctServerCount > 1, let serverLabel, !serverLabel.isEmpty {
                subtitle = "\(serverLabel) · \(pin.dashboardTitle)"
            } else {
                subtitle = pin.dashboardTitle
            }
            return RenderedWidgetPanel(
                id: pin.id,
                serverID: sid,
                dashboardUID: pin.dashboardUID,
                title: pin.panelTitle,
                subtitle: subtitle,
                data: data
            )
        }

        return GirafanaWidgetEntry(
            date: Date(),
            panels: rendered,
            timeRangeLabel: rangeLabel,
            statusNote: nil,
            requiresProUpgrade: gatedMultiPanel
        )
    }
}

struct GirafanaWidgetView: View {
    let entry: GirafanaWidgetEntry
    @Environment(\.widgetFamily) private var family

    private static let widgetOrange = Color(red: 0.94, green: 0.54, blue: 0.16)

    private static func sliceColor(_ idx: Int) -> Color {
        let palette: [Color] = [
            Color(red: 0.94, green: 0.54, blue: 0.16),
            Color(red: 0.22, green: 0.58, blue: 0.96),
            Color(red: 0.18, green: 0.74, blue: 0.45),
            Color(red: 0.62, green: 0.44, blue: 0.94),
            Color(red: 0.90, green: 0.32, blue: 0.34),
        ]
        return palette[idx % palette.count]
    }

    var body: some View {
        Group {
            if let note = entry.statusNote, entry.panels.isEmpty {
                emptyState(note: note)
            } else if family == .systemSmall, let first = entry.panels.first {
                widgetPanelTile(first, density: .smallSingle)
                    .widgetURL(first.deepLinkURL)
            } else if family == .systemMedium {
                let items = Array(entry.panels.prefix(4))
                VStack(spacing: 6) {
                    widgetHeaderBar
                    if entry.requiresProUpgrade, let first = items.first {
                        HStack(spacing: 7) {
                            widgetPanelTile(first, density: .mediumPair)
                            proUpgradeTile(slotCount: 4)
                        }
                    } else if items.count <= 2 {
                        HStack(spacing: 7) {
                            ForEach(items) { panel in
                                widgetPanelTile(panel, density: .mediumPair)
                            }
                        }
                    } else {
                        // Crisp 2x2 grid fitting 4 cards comfortably in a Medium widget
                        twoColumnGrid(items: items, density: .mediumQuad)
                    }
                }
                .widgetURL(entry.requiresProUpgrade ? URL(string: "girafana://pro") : entry.panels.first?.deepLinkURL)
            } else {
                let items = Array(entry.panels.prefix(6))
                VStack(spacing: 7) {
                    widgetHeaderBar
                    if entry.requiresProUpgrade, let first = items.first {
                        widgetPanelTile(first, density: .largeWide)
                        proUpgradeTile(slotCount: 6)
                    } else if items.count <= 2 {
                        ForEach(items) { panel in
                            widgetPanelTile(panel, density: .largeWide)
                        }
                    } else {
                        twoColumnGrid(items: items, density: items.count > 4 ? .largeSix : .largeQuad)
                    }
                }
                .widgetURL(entry.requiresProUpgrade ? URL(string: "girafana://pro") : entry.panels.first?.deepLinkURL)
            }
        }
        .containerBackground(.background, for: .widget)
    }

    private enum TileDensity {
        case smallSingle
        case mediumPair
        case mediumQuad
        case largeWide
        case largeQuad
        case largeSix

        var isUltraCompact: Bool {
            self == .mediumQuad
        }

        var isCompact: Bool {
            switch self {
            case .mediumQuad, .largeSix, .smallSingle, .mediumPair: return true
            case .largeWide, .largeQuad: return false
            }
        }

        var paddingH: CGFloat {
            switch self {
            case .smallSingle: return 0
            case .mediumQuad: return 9
            case .largeSix: return 10
            default: return 10
            }
        }

        var paddingV: CGFloat {
            switch self {
            case .smallSingle: return 0
            case .mediumQuad: return 6
            case .largeSix: return 8
            default: return 9
            }
        }

        var chartHeight: CGFloat {
            switch self {
            case .mediumQuad: return 22
            case .smallSingle, .mediumPair: return 50
            case .largeSix: return 42
            case .largeQuad: return 64
            case .largeWide: return 80
            }
        }

        var maxMultiItems: Int {
            switch self {
            case .mediumQuad: return 2
            case .largeSix: return 3
            case .smallSingle, .mediumPair: return 4
            case .largeQuad, .largeWide: return 6
            }
        }
    }

    /// Evenly divides panels into 2-column rows that fill the exact available height of the widget.
    private func twoColumnGrid(items: [RenderedWidgetPanel], density: TileDensity) -> some View {
        let rows: [[RenderedWidgetPanel]] = stride(from: 0, to: items.count, by: 2).map { idx in
            Array(items[idx..<min(idx + 2, items.count)])
        }
        return VStack(spacing: density == .mediumQuad ? 6 : 7) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                HStack(spacing: density == .mediumQuad ? 6 : 7) {
                    ForEach(row) { panel in
                        widgetPanelTile(panel, density: density)
                    }
                    if row.count == 1 {
                        Color.clear
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
        }
    }

    private var widgetHeaderBar: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(Self.widgetOrange)
                .frame(width: 7, height: 7)
            Text("Girafana")
                .font(.caption2.weight(.bold))
                .foregroundStyle(.secondary)
            Text("· \(entry.timeRangeLabel)")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.tertiary)
            Spacer()
            Text(entry.date, style: .time)
                .font(.system(size: 10).monospacedDigit())
                .foregroundStyle(.tertiary)
            Button(intent: RefreshGirafanaWidgetIntent()) {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
    }

    private func proUpgradeTile(slotCount: Int) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 4) {
                Image(systemName: "sparkles")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(Self.widgetOrange)
                Text("Girafana Pro")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(Self.widgetOrange)
            }
            Spacer(minLength: 0)
            Text("Show up to \(slotCount) live panels in this widget.")
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
                .lineLimit(3)
            Spacer(minLength: 0)
            Text("Tap to unlock →")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Self.widgetOrange)
        }
        .padding(10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(
            Self.widgetOrange.opacity(0.10),
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
    }

    private func emptyState(note: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Circle()
                    .fill(Self.widgetOrange)
                    .frame(width: 8, height: 8)
                Text("Girafana")
                    .font(.caption.bold())
            }
            Spacer(minLength: 0)
            Text(note)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(4)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    @ViewBuilder
    private func widgetPanelTile(_ panel: RenderedWidgetPanel, density: TileDensity) -> some View {
        VStack(alignment: .leading, spacing: density.isUltraCompact ? 2 : 4) {
            HStack(alignment: .top, spacing: 4) {
                Text(panel.title)
                    .font(density.isUltraCompact ? .system(size: 10, weight: .semibold) : .caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 2)
                if family == .systemSmall {
                    Button(intent: RefreshGirafanaWidgetIntent()) {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                }
            }

            switch panel.data {
            case .stat(let items):
                if items.count == 1, let item = items.first {
                    Spacer(minLength: 0)
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        if item.color != .accent {
                            RoundedRectangle(cornerRadius: 2)
                                .fill(item.color.swiftUIColor)
                                .frame(width: 3, height: density.isUltraCompact ? 16 : 22)
                        }
                        Text(item.formattedValue)
                            .font(.system(
                                density.isUltraCompact ? .title3 : (density.isCompact ? .title2 : .title),
                                design: .rounded,
                                weight: .bold
                            ))
                            .monospacedDigit()
                            .foregroundStyle(item.color == .accent ? Color.primary : item.color.swiftUIColor)
                            .minimumScaleFactor(0.6)
                            .lineLimit(1)
                    }
                    if !density.isUltraCompact { Spacer(minLength: 0) }
                } else {
                    VStack(alignment: .leading, spacing: density.isUltraCompact ? 1.5 : 3) {
                        ForEach(items.prefix(density.maxMultiItems)) { item in
                            HStack(spacing: 4) {
                                Circle()
                                    .fill(item.color.swiftUIColor)
                                    .frame(width: 5.5, height: 5.5)
                                Text(item.label.replacingOccurrences(of: "kb-prd-", with: ""))
                                    .font(.system(size: density.isUltraCompact ? 9 : 10))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                Spacer(minLength: 2)
                                Text(item.formattedValue)
                                    .font(.system(size: density.isUltraCompact ? 9 : 10, weight: .semibold))
                                    .monospacedDigit()
                                    .foregroundStyle(item.color == .accent ? Color.primary : item.color.swiftUIColor)
                            }
                        }
                    }
                    Spacer(minLength: 0)
                }

            case .timeSeries(let lines, let barStyle, let unit, let decimals):
                if let primary = lines.first {
                    if density.isUltraCompact {
                        HStack(alignment: .bottom, spacing: 6) {
                            if let last = primary.points.last?.value {
                                Text(UnitFormatter.format(value: last, unit: unit, decimals: decimals).text)
                                    .font(.system(.subheadline, design: .rounded, weight: .bold))
                                    .monospacedDigit()
                                    .lineLimit(1)
                            }
                            sparklineChart(points: primary.points, barStyle: barStyle)
                                .frame(maxWidth: .infinity, maxHeight: density.chartHeight)
                        }
                    } else {
                        if let last = primary.points.last?.value {
                            Text(UnitFormatter.format(value: last, unit: unit, decimals: decimals).text)
                                .font(.system(.callout, design: .rounded, weight: .bold))
                                .monospacedDigit()
                                .lineLimit(1)
                        }
                        sparklineChart(points: primary.points, barStyle: barStyle)
                            .frame(maxHeight: density.chartHeight)
                    }
                }

            case .gauge(let items), .barGauge(let items):
                if items.count == 1, let item = items.first {
                    let color = item.color == .accent ? Self.widgetOrange : item.color.swiftUIColor
                    Spacer(minLength: 0)
                    Text(item.formattedValue)
                        .font(.system(density.isUltraCompact ? .title3 : .title2, design: .rounded, weight: .bold))
                        .monospacedDigit()
                        .foregroundStyle(color)
                        .lineLimit(1)
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.girafanaTertiaryFill)
                            Capsule().fill(color)
                                .frame(width: max(4, geo.size.width * CGFloat(item.fraction)))
                        }
                    }
                    .frame(height: 6)
                } else {
                    VStack(alignment: .leading, spacing: density.isUltraCompact ? 2 : 4) {
                        ForEach(items.prefix(density.maxMultiItems)) { item in
                            let color = item.color == .accent ? Self.widgetOrange : item.color.swiftUIColor
                            HStack(spacing: 4) {
                                Text(item.label)
                                    .font(.system(size: density.isUltraCompact ? 9 : 10))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                Spacer(minLength: 2)
                                Text(item.formattedValue)
                                    .font(.system(size: density.isUltraCompact ? 9 : 10, weight: .semibold))
                                    .monospacedDigit()
                                    .foregroundStyle(color)
                            }
                        }
                    }
                    Spacer(minLength: 0)
                }

            case .pieChart(let slices):
                let total = max(0.0001, slices.reduce(0) { $0 + $1.value })
                HStack(spacing: 6) {
                    Chart(Array(slices.prefix(5).enumerated()), id: \.element.id) { idx, slice in
                        SectorMark(
                            angle: .value("V", slice.value),
                            innerRadius: .ratio(0.56),
                            angularInset: 1.5
                        )
                        .foregroundStyle(Self.sliceColor(idx))
                    }
                    .chartLegend(.hidden)
                    .frame(width: density.isUltraCompact ? 34 : 52, height: density.isUltraCompact ? 34 : 52)

                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(slices.prefix(density.isUltraCompact ? 2 : 3).enumerated()), id: \.element.id) { idx, slice in
                            let pct = Int((slice.value / total * 100).rounded())
                            HStack(spacing: 3) {
                                Circle().fill(Self.sliceColor(idx)).frame(width: 5, height: 5)
                                Text(slice.label)
                                    .font(.system(size: 9))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                Spacer(minLength: 2)
                                Text("\(pct)%")
                                    .font(.system(size: 9, weight: .semibold))
                                    .monospacedDigit()
                            }
                        }
                    }
                }
                Spacer(minLength: 0)

            case .error(let err):
                Text(err)
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .lineLimit(2)
                Spacer(minLength: 0)

            default:
                Spacer(minLength: 0)
                Text("—")
                    .font(density.isUltraCompact ? .title3.bold() : .title2.bold())
                    .foregroundStyle(.tertiary)
                if !density.isUltraCompact { Spacer(minLength: 0) }
            }

            if family == .systemSmall {
                HStack {
                    Text(panel.subtitle)
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                    Spacer()
                    Text(entry.date, style: .time)
                        .font(.system(size: 9).monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .padding(.horizontal, density.paddingH)
        .padding(.vertical, density.paddingV)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(
            family == .systemSmall
                ? Color.clear
                : Color(.secondarySystemFill).opacity(0.6),
            in: RoundedRectangle(cornerRadius: density.isUltraCompact ? 10 : 12, style: .continuous)
        )
    }

    private func sparklineChart(points: [TimeSeriesPoint], barStyle: Bool) -> some View {
        Chart(points) { pt in
            if barStyle {
                BarMark(x: .value("T", pt.date), y: .value("V", pt.value))
                    .foregroundStyle(Self.widgetOrange)
                    .cornerRadius(1.5)
            } else {
                AreaMark(x: .value("T", pt.date), y: .value("V", pt.value))
                    .foregroundStyle(
                        LinearGradient(
                            colors: [Self.widgetOrange.opacity(0.28), Self.widgetOrange.opacity(0.0)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                LineMark(x: .value("T", pt.date), y: .value("V", pt.value))
                    .foregroundStyle(Self.widgetOrange)
                    .lineStyle(StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
            }
        }
        .chartXAxis(.hidden)
        .chartYAxis(.hidden)
    }
}

// MARK: - 2. Cluster Alerts Widget (Home Screen + Lock Screen)

struct WidgetAlertItem: Identifiable, Sendable {
    let id: String
    let displayTitle: String
    let severity: AlertSeverity
}

struct GirafanaAlertsWidgetEntry: TimelineEntry {
    let date: Date
    let firingCount: Int
    let ruleCount: Int
    let topAlerts: [WidgetAlertItem]
    let scopeLabel: String?
    let deepLinkServerID: UUID?
    let statusNote: String?
    let isLockScreenLocked: Bool

    init(
        date: Date,
        firingCount: Int,
        ruleCount: Int,
        topAlerts: [WidgetAlertItem],
        scopeLabel: String?,
        deepLinkServerID: UUID?,
        statusNote: String?,
        isLockScreenLocked: Bool = false
    ) {
        self.date = date
        self.firingCount = firingCount
        self.ruleCount = ruleCount
        self.topAlerts = topAlerts
        self.scopeLabel = scopeLabel
        self.deepLinkServerID = deepLinkServerID
        self.statusNote = statusNote
        self.isLockScreenLocked = isLockScreenLocked
    }

    var deepLinkURL: URL? {
        if isLockScreenLocked {
            return URL(string: "girafana://pro")
        }
        if let deepLinkServerID {
            return URL(string: "girafana://alerts?server=\(deepLinkServerID.uuidString)")
        }
        return URL(string: "girafana://alerts")
    }
}

struct GirafanaAlertsTimelineProvider: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> GirafanaAlertsWidgetEntry {
        GirafanaAlertsWidgetEntry(
            date: Date(),
            firingCount: 0,
            ruleCount: 14,
            topAlerts: [],
            scopeLabel: nil,
            deepLinkServerID: nil,
            statusNote: nil
        )
    }

    func snapshot(for configuration: GirafanaAlertsConfigIntent, in context: Context) async -> GirafanaAlertsWidgetEntry {
        if context.isPreview {
            return placeholder(in: context)
        }
        return await loadEntry(configuration: configuration, family: context.family)
    }

    func timeline(for configuration: GirafanaAlertsConfigIntent, in context: Context) async -> Timeline<GirafanaAlertsWidgetEntry> {
        let entry = await loadEntry(configuration: configuration, family: context.family)
        let nextRefresh = Calendar.current.date(byAdding: .minute, value: 15, to: Date()) ?? Date().addingTimeInterval(900)
        return Timeline(entries: [entry], policy: .after(nextRefresh))
    }

    private func isLockScreenFamily(_ family: WidgetFamily) -> Bool {
        switch family {
        case .accessoryCircular, .accessoryRectangular, .accessoryInline:
            return true
        default:
            return false
        }
    }

    private func loadEntry(configuration: GirafanaAlertsConfigIntent, family: WidgetFamily) async -> GirafanaAlertsWidgetEntry {
        let store = CredentialStore.shared
        let allServers = store.loadServers()

        let targets: [ServerProfile]
        let scopeLabel: String?
        let explicitServerID: UUID?

        if let chosenID = configuration.server.flatMap({ UUID(uuidString: $0.id) }),
           let match = allServers.first(where: { $0.id == chosenID })
        {
            targets = [match]
            scopeLabel = allServers.count > 1 ? match.displayName : nil
            explicitServerID = match.id
        } else {
            let monitored = allServers.filter(\.alertsEnabled)
            targets = monitored.isEmpty ? allServers : monitored
            scopeLabel = targets.count > 1 ? "\(targets.count) servers" : nil
            explicitServerID = targets.count == 1 ? targets[0].id : nil
        }

        let isPro = store.loadProEntitlement().isPro
        let isDemoOnly = !targets.isEmpty && targets.allSatisfy(\.isDemo)
        if isLockScreenFamily(family) && !isPro && !isDemoOnly {
            return GirafanaAlertsWidgetEntry(
                date: Date(),
                firingCount: 0,
                ruleCount: 0,
                topAlerts: [],
                scopeLabel: scopeLabel,
                deepLinkServerID: explicitServerID,
                statusNote: "Unlock Lock Screen widgets with Girafana Pro.",
                isLockScreenLocked: true
            )
        }

        guard !targets.isEmpty else {
            return GirafanaAlertsWidgetEntry(
                date: Date(),
                firingCount: 0,
                ruleCount: 0,
                topAlerts: [],
                scopeLabel: nil,
                deepLinkServerID: nil,
                statusNote: GrafanaError.missingCredentials.localizedDescription
            )
        }

        let prefixWithServer = targets.count > 1
        var totalFiring = 0
        var totalRules = 0
        var collectedAlerts: [(serverID: UUID, item: WidgetAlertItem)] = []
        var latestDate = Date()
        var succeededCount = 0
        var firstError: String?

        await withTaskGroup(of: (ServerProfile, AlertsSnapshot?, String?).self) { group in
            for server in targets {
                group.addTask {
                    do {
                        let client = try GrafanaClient.fromProfile(server, store: store)
                        let sources = (try? await client.listDatasources()) ?? []
                        let promUIDs = sources.filter { $0.type == "prometheus" }.map(\.uid)
                        let snap = await client.fetchAlertsSnapshot(prometheusUIDs: promUIDs)
                        return (server, snap, nil)
                    } catch {
                        return (server, nil, error.localizedDescription)
                    }
                }
            }
            for await (server, snap, err) in group {
                if let snap {
                    succeededCount += 1
                    latestDate = max(latestDate, snap.fetchedAt)
                    totalFiring += snap.firingCount
                    totalRules += snap.rules.count
                    for alert in snap.activeAlerts where !alert.isSilenced {
                        let title = prefixWithServer ? "[\(server.displayName)] \(alert.name)" : alert.name
                        collectedAlerts.append((
                            server.id,
                            WidgetAlertItem(id: "\(server.id.uuidString)::\(alert.id)", displayTitle: title, severity: alert.severity)
                        ))
                    }
                } else if firstError == nil {
                    firstError = err
                }
            }
        }

        if succeededCount == 0 {
            return GirafanaAlertsWidgetEntry(
                date: Date(),
                firingCount: 0,
                ruleCount: 0,
                topAlerts: [],
                scopeLabel: scopeLabel,
                deepLinkServerID: explicitServerID,
                statusNote: firstError ?? GrafanaError.missingCredentials.localizedDescription
            )
        }

        let targetServerForTap = explicitServerID ?? collectedAlerts.first?.serverID
        return GirafanaAlertsWidgetEntry(
            date: latestDate,
            firingCount: totalFiring,
            ruleCount: totalRules,
            topAlerts: Array(collectedAlerts.map(\.item).prefix(3)),
            scopeLabel: scopeLabel,
            deepLinkServerID: targetServerForTap,
            statusNote: nil
        )
    }
}

struct GirafanaAlertsWidgetView: View {
    let entry: GirafanaAlertsWidgetEntry
    @Environment(\.widgetFamily) private var family

    private var isClear: Bool { entry.firingCount == 0 && entry.statusNote == nil }
    private var tint: Color {
        if entry.statusNote != nil { return .secondary }
        return isClear ? SemanticColor.green.swiftUIColor : SemanticColor.red.swiftUIColor
    }

    var body: some View {
        Group {
            switch family {
            case .accessoryInline:
                if entry.isLockScreenLocked {
                    Label("Girafana Pro", systemImage: "sparkles")
                } else {
                    Label(
                        isClear ? "All clear (\(entry.ruleCount))" : "\(entry.firingCount) alert\(entry.firingCount == 1 ? "" : "s") firing",
                        systemImage: isClear ? "checkmark.shield.fill" : "exclamationmark.triangle.fill"
                    )
                }
            case .accessoryCircular:
                ZStack {
                    AccessoryWidgetBackground()
                    VStack(spacing: 1) {
                        if entry.isLockScreenLocked {
                            Image(systemName: "sparkles")
                                .font(.caption)
                            Text("PRO")
                                .font(.system(.caption2, design: .rounded, weight: .bold))
                        } else {
                            Image(systemName: isClear ? "checkmark.shield.fill" : "bell.badge.fill")
                                .font(.caption)
                            Text(isClear ? "OK" : "\(entry.firingCount)")
                                .font(.system(.headline, design: .rounded, weight: .bold))
                                .monospacedDigit()
                        }
                    }
                }
            case .accessoryRectangular:
                VStack(alignment: .leading, spacing: 2) {
                    if entry.isLockScreenLocked {
                        HStack(spacing: 4) {
                            Image(systemName: "sparkles")
                            Text("Girafana Pro")
                                .font(.caption.weight(.bold))
                        }
                        Text("Unlock Lock Screen alerts")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    } else {
                        HStack(spacing: 4) {
                            Image(systemName: isClear ? "checkmark.shield.fill" : "bell.badge.fill")
                            Text(entry.scopeLabel ?? "Girafana")
                                .font(.caption.weight(.bold))
                                .lineLimit(1)
                        }
                        if let first = entry.topAlerts.first {
                            Text(first.displayTitle)
                                .font(.caption2.weight(.semibold))
                                .lineLimit(2)
                        } else {
                            Text("All \(entry.ruleCount) rules healthy")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            case .systemMedium:
                HStack(spacing: 12) {
                    smallStatusBody
                        .frame(maxWidth: 135)
                    Divider()
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(entry.topAlerts.isEmpty ? (entry.scopeLabel ?? "Status") : "Active Alerts")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Spacer()
                            Button(intent: RefreshGirafanaWidgetIntent()) {
                                Image(systemName: "arrow.clockwise")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                        if let note = entry.statusNote {
                            Text(note)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(3)
                        } else if entry.topAlerts.isEmpty {
                            Text("No active alerts across Grafana and Prometheus.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(entry.topAlerts.prefix(3)) { alert in
                                HStack(spacing: 6) {
                                    Circle()
                                        .fill(alert.severity.color.swiftUIColor)
                                        .frame(width: 6, height: 6)
                                    Text(alert.displayTitle)
                                        .font(.caption2.weight(.medium))
                                        .lineLimit(1)
                                }
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                }
            default:
                smallStatusBody
            }
        }
        .widgetURL(entry.deepLinkURL)
        .containerBackground(.background, for: .widget)
    }

    private var smallStatusBody: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                ZStack {
                    Circle()
                        .fill(tint.opacity(0.16))
                        .frame(width: 30, height: 30)
                    Image(systemName: isClear ? "checkmark.shield.fill" : "bell.badge.fill")
                        .font(.subheadline)
                        .foregroundStyle(tint)
                }
                Spacer()
                if family == .systemSmall {
                    Button(intent: RefreshGirafanaWidgetIntent()) {
                        Image(systemName: "arrow.clockwise")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                }
            }

            Spacer(minLength: 0)

            if let note = entry.statusNote {
                Text("Setup Needed")
                    .font(.subheadline.bold())
                Text(note)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            } else if isClear {
                Text("All Clear")
                    .font(.system(.title3, design: .rounded, weight: .bold))
                    .foregroundStyle(tint)
                Text(entry.scopeLabel.map { "\($0) · \(entry.ruleCount) rules" } ?? "\(entry.ruleCount) rules healthy")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            } else {
                Text("\(entry.firingCount) Firing")
                    .font(.system(.title3, design: .rounded, weight: .bold))
                    .monospacedDigit()
                    .foregroundStyle(tint)
                if let first = entry.topAlerts.first {
                    Text(first.displayTitle)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }

            Text(entry.date, style: .time)
                .font(.system(size: 9).monospacedDigit())
                .foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

// MARK: - Widget Bundle

@main
struct GirafanaWidgetBundle: WidgetBundle {
    var body: some Widget {
        GirafanaPanelWidget()
        GirafanaAlertsWidget()
    }
}

struct GirafanaPanelWidget: Widget {
    let kind: String = "GirafanaPanelWidget"

    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: kind, intent: GirafanaPanelConfigIntent.self, provider: GirafanaTimelineProvider()) { entry in
            GirafanaWidgetView(entry: entry)
        }
        .configurationDisplayName("Girafana Panels")
        .description("Choose specific Grafana stats or sparklines from any connected server (long-press → Edit Widget).")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
    }
}

struct GirafanaAlertsWidget: Widget {
    let kind: String = "GirafanaAlertsWidget"

    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: kind, intent: GirafanaAlertsConfigIntent.self, provider: GirafanaAlertsTimelineProvider()) { entry in
            GirafanaAlertsWidgetView(entry: entry)
        }
        .configurationDisplayName("Girafana Alerts")
        .description("Live Grafana & Prometheus alert status across all monitored servers or a single server.")
        .supportedFamilies([.systemSmall, .systemMedium, .accessoryCircular, .accessoryRectangular, .accessoryInline])
    }
}
