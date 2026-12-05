import SwiftUI

struct DashboardDetailView: View {
    let summary: DashboardSummary
    var serverID: UUID? = nil
    var isActive: Bool = true
    var showsNavigationChrome: Bool = true
    @Environment(AppState.self) private var appState
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @State private var document: DashboardDocument?
    @State private var loadedDashboardUID: String?
    @State private var loadedServerID: UUID?
    @State private var loadedConnectionRevision: Int?
    @State private var panelData: [Int: PanelRenderData] = [:]
    @State private var timeRange: TimeRangePreset = .h6
    @State private var variableValues: [String: String] = [:]
    @State private var dynamicVariableOptions: [String: [String]] = [:]
    @State private var isLoading = false
    @State private var isRefreshingInBackground = false
    @State private var backgroundRefreshFailed = false
    @State private var loadDurationMs: Int?
    @State private var lastUpdatedAt: Date?
    @State private var documentFetchedAt: Date?
    @State private var committedSnapshot: CachedDashboardState?
    @State private var stagedVariableOptions: (document: DashboardDocument, options: [String: [String]])?
    @State private var errorMessage: String?
    @State private var selectedLog: LogEntry?
    @State private var selectedTableRow: InspectedTableRow?
    @State private var containerWidth: CGFloat = 390
    @State private var loadGeneration = 0
    @State private var activeQueryTask: Task<Void, Never>?
    /// The dashboard load (the first one, or pull to refresh), so a change made meanwhile can stop it.
    @State private var activeLoadTask: Task<Void, Never>?
    @State private var variableOptionsTask: Task<Void, Never>?

    private static let cacheFreshnessInterval: TimeInterval = 30
    private static let staleDisplayThreshold: TimeInterval = 60
    private static let documentRefreshInterval: TimeInterval = 600

    init(
        summary: DashboardSummary,
        serverID: UUID? = nil,
        isActive: Bool = true,
        showsNavigationChrome: Bool = true,
        initialSnapshot: CachedDashboardState? = nil,
        initialConnectionRevision: Int? = nil
    ) {
        self.summary = summary
        self.serverID = serverID
        self.isActive = isActive
        self.showsNavigationChrome = showsNavigationChrome
        _document = State(initialValue: initialSnapshot?.document)
        _loadedDashboardUID = State(initialValue: initialSnapshot?.dashboardUID)
        _loadedServerID = State(initialValue: initialSnapshot?.serverID)
        _loadedConnectionRevision = State(initialValue: initialSnapshot != nil ? (initialConnectionRevision ?? 0) : nil)
        _panelData = State(initialValue: initialSnapshot?.panelData ?? [:])
        _timeRange = State(initialValue: initialSnapshot?.timeRange ?? .h6)
        _variableValues = State(initialValue: initialSnapshot?.variableValues ?? [:])
        _dynamicVariableOptions = State(initialValue: initialSnapshot?.dynamicVariableOptions ?? [:])
        _loadDurationMs = State(initialValue: initialSnapshot?.loadDurationMs)
        _lastUpdatedAt = State(initialValue: initialSnapshot?.updatedAt)
        _documentFetchedAt = State(initialValue: initialSnapshot?.documentFetchedAt)
        _committedSnapshot = State(initialValue: initialSnapshot)
    }

    private var isWideLayout: Bool {
        #if os(macOS) || os(tvOS)
        return true
        #else
        return horizontalSizeClass == .regular
        #endif
    }

    private static var isTV: Bool {
        #if os(tvOS)
        true
        #else
        false
        #endif
    }

    private var effectiveServerID: UUID? {
        serverID ?? appState.activeServerID
    }

    private var targetServer: ServerProfile? {
        if let id = effectiveServerID {
            return appState.servers.first(where: { $0.id == id })
        }
        return appState.activeServer
    }

    private var currentConnectionRevision: Int {
        appState.connectionRevision(for: effectiveServerID)
    }

    private var loadTaskID: String {
        "\(effectiveServerID?.uuidString ?? "none"):\(currentConnectionRevision):\(summary.uid):\(isActive)"
    }

    /// True when `@State` holds data for the currently requested `(serverID, connectionRevision, summary.uid)`.
    /// On the single frame right after switching dashboards or editing a server connection (before
    /// `.task(id:)` runs), reading from the L1 cache fallback avoids flashing stale panels.
    private var isStateAligned: Bool {
        loadedDashboardUID == summary.uid
            && loadedServerID == effectiveServerID
            && loadedConnectionRevision == currentConnectionRevision
    }

    private var fallbackSnapshot: CachedDashboardState? {
        isStateAligned ? nil : appState.cachedDashboard(for: summary.uid, serverID: effectiveServerID)
    }

    private var activeDocument: DashboardDocument? {
        isStateAligned ? document : fallbackSnapshot?.document
    }

    private var activePanelData: [Int: PanelRenderData] {
        isStateAligned ? panelData : (fallbackSnapshot?.panelData ?? [:])
    }

    private var activeTimeRange: TimeRangePreset {
        if isStateAligned { return timeRange }
        return dashboardLayout.timeRange ?? fallbackSnapshot?.timeRange ?? .h6
    }

    private var activeVariableValues: [String: String] {
        isStateAligned ? variableValues : (fallbackSnapshot?.variableValues ?? [:])
    }

    private var activeDynamicVariableOptions: [String: [String]] {
        isStateAligned ? dynamicVariableOptions : (fallbackSnapshot?.dynamicVariableOptions ?? [:])
    }

    private var activeLastUpdatedAt: Date? {
        isStateAligned ? lastUpdatedAt : fallbackSnapshot?.updatedAt
    }

    private var activeLoadDurationMs: Int? {
        isStateAligned ? loadDurationMs : fallbackSnapshot?.loadDurationMs
    }

    private var metrics: DisplayMetrics {
        DisplayMetrics(isWide: isWideLayout, prefs: appState.displayPrefs, dynamicTypeSize: dynamicTypeSize)
    }

    private var dashboardLayout: DashboardLayoutState {
        appState.dashboardLayout(for: summary.uid, serverID: effectiveServerID)
    }

    private struct SectionGroup: Identifiable {
        let id: String
        let title: String?
        let panelCount: Int
        let blocks: [LayoutBlock]
    }

    private enum LayoutBlock: Identifiable {
        case statGrid([GrafanaPanel])
        case widePairGrid([GrafanaPanel])
        case single(GrafanaPanel)

        var id: String {
            switch self {
            case .statGrid(let list): return "stat-\(list.map(\.id).map(String.init).joined(separator: "-"))"
            case .widePairGrid(let list): return "pair-\(list.map(\.id).map(String.init).joined(separator: "-"))"
            case .single(let panel): return "single-\(panel.id)"
            }
        }
    }

    private var statColumnCount: Int {
        appState.displayPrefs.columns.fixedCount ?? fittingStatColumnCount
    }

    /// How many stat tiles fit side by side at this width and text size.
    private var fittingStatColumnCount: Int {
        let scalePenalty = appState.displayPrefs.scale == .wallboard ? 1 : 0
        // Larger system text needs wider tiles, so it counts as a narrower screen.
        let width = containerWidth / metrics.textScale
        let auto: Int
        if width >= 1080 { auto = 5 }
        else if width >= 680 { auto = 4 }
        else if width >= 500 { auto = 3 }
        else if width >= 250 { auto = 2 }
        else { auto = 1 }
        return max(1, auto - scalePenalty)
    }

    private var wideColumnCount: Int {
        if let fixed = appState.displayPrefs.columns.fixedCount {
            return min(fixed, 3)
        }
        if containerWidth >= 1180 && appState.displayPrefs.scale != .wallboard { return 2 }
        return containerWidth >= 620 ? 2 : 1
    }

    private var canPairCharts: Bool {
        wideColumnCount >= 2
    }

    private var allPanels: [GrafanaPanel] {
        Self.flattenPanels(activeDocument)
    }

    private nonisolated static func flattenPanels(_ doc: DashboardDocument?) -> [GrafanaPanel] {
        guard let panels = doc?.panels else { return [] }
        var flat: [GrafanaPanel] = []
        flat.reserveCapacity(panels.count)
        for p in panels {
            flat.append(p)
            if let nested = p.panels {
                flat.append(contentsOf: nested)
            }
        }
        return flat
    }

    private func isCompactSingleStat(_ panel: GrafanaPanel, data: [Int: PanelRenderData]) -> Bool {
        guard panel.type == "stat" else { return false }
        if case .stat(let items) = data[panel.id], items.count > 1 {
            return false
        }
        if data[panel.id] == nil, (panel.gridPos?.w ?? 0) >= 8,
           panel.targets?.first?.expr != nil
        {
            return false
        }
        return true
    }

    private func isMultiSeriesStat(_ panel: GrafanaPanel, data: [Int: PanelRenderData]) -> Bool {
        panel.type == "stat" && !isCompactSingleStat(panel, data: data)
    }

    private func isVisualCard(_ panel: GrafanaPanel) -> Bool {
        ["timeseries", "barchart", "gauge", "bargauge", "piechart"].contains(panel.type)
    }

    private func buildSections(panels: [GrafanaPanel], data: [Int: PanelRenderData]) -> [SectionGroup] {
        var groups: [SectionGroup] = []
        var currentTitle: String? = nil
        var currentPanels: [GrafanaPanel] = []

        func flush() {
            guard !currentPanels.isEmpty else { return }
            var blocks: [LayoutBlock] = []
            var statBuffer: [GrafanaPanel] = []
            var multiStatBuffer: [GrafanaPanel] = []
            var visualBuffer: [GrafanaPanel] = []

            func flushStats() {
                if !statBuffer.isEmpty {
                    blocks.append(.statGrid(statBuffer))
                    statBuffer = []
                }
            }
            func flushMultiStats() {
                if !multiStatBuffer.isEmpty {
                    if canPairCharts && multiStatBuffer.count > 1 {
                        blocks.append(.widePairGrid(multiStatBuffer))
                    } else {
                        for p in multiStatBuffer { blocks.append(.single(p)) }
                    }
                    multiStatBuffer = []
                }
            }
            func flushVisuals() {
                if !visualBuffer.isEmpty {
                    if canPairCharts && visualBuffer.count > 1 {
                        blocks.append(.widePairGrid(visualBuffer))
                    } else {
                        for p in visualBuffer { blocks.append(.single(p)) }
                    }
                    visualBuffer = []
                }
            }

            let fullWidthIDs = dashboardLayout.fullWidthPanelIDs

            for p in currentPanels {
                let forceFullWidth = fullWidthIDs.contains(p.id)
                if isCompactSingleStat(p, data: data) {
                    flushMultiStats()
                    flushVisuals()
                    statBuffer.append(p)
                } else if !forceFullWidth && canPairCharts && isMultiSeriesStat(p, data: data) {
                    flushStats()
                    flushVisuals()
                    multiStatBuffer.append(p)
                } else if !forceFullWidth && canPairCharts && isVisualCard(p) {
                    flushStats()
                    flushMultiStats()
                    visualBuffer.append(p)
                } else {
                    flushStats()
                    flushMultiStats()
                    flushVisuals()
                    blocks.append(.single(p))
                }
            }
            flushStats()
            flushMultiStats()
            flushVisuals()
            groups.append(SectionGroup(
                id: "sec-\(groups.count)-\(currentTitle ?? "top")",
                title: currentTitle,
                panelCount: currentPanels.count,
                blocks: blocks
            ))
            currentPanels = []
        }

        for panel in panels {
            if panel.type == "row" {
                flush()
                currentTitle = panel.title
            } else {
                currentPanels.append(panel)
            }
        }
        flush()
        return groups
    }

    var body: some View {
        let currentDoc = activeDocument
        let currentPanelData = activePanelData
        let currentSections = buildSections(panels: Self.flattenPanels(currentDoc), data: currentPanelData)

        ScrollView {
            LazyVStack(alignment: .leading, spacing: metrics.gridSpacing + 4) {
                if appState.isRotating && !Self.isTV {
                    RotationStatusBanner()
                }

                // A rotating TV wallboard is only looked at, so it shows panels and nothing else.
                if !(Self.isTV && appState.isRotating) {
                    timeRangeBar

                    if let vars = currentDoc?.templating?.list, !vars.isEmpty {
                        variablesBar(vars)
                    }
                }

                if let errorMessage, currentDoc == nil {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .girafanaCard(tint: .red)
                }

                if (isLoading || !isStateAligned) && currentDoc == nil {
                    GirafanaLoadingView("Loading dashboard…")
                        .frame(maxWidth: .infinity, minHeight: 220)
                } else {
                    ForEach(currentSections) { section in
                        let isCollapsed = section.title.map { dashboardLayout.collapsedSections.contains($0) } ?? false
                        LazyVStack(alignment: .leading, spacing: metrics.gridSpacing) {
                            if let title = section.title, !title.isEmpty {
                                Button {
                                    withAnimation(.easeInOut(duration: 0.18)) {
                                        appState.toggleSectionCollapsed(
                                            dashboardUID: summary.uid,
                                            sectionTitle: title,
                                            serverID: effectiveServerID
                                        )
                                    }
                                } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                                            .font(.system(size: max(10, metrics.badgeFontSize), weight: .semibold))
                                            .foregroundStyle(.secondary)
                                            .frame(width: 14)
                                        Text(title)
                                            .font(.system(size: metrics.sectionHeaderSize, weight: .bold))
                                            .foregroundStyle(.primary)
                                        if isCollapsed {
                                            Text("\(section.panelCount) \(section.panelCount == 1 ? "panel" : "panels")")
                                                .font(.caption2.weight(.semibold))
                                                .padding(.horizontal, 7)
                                                .padding(.vertical, 2)
                                                .background(Color.girafanaTertiaryFill, in: Capsule())
                                                .foregroundStyle(.secondary)
                                        }
                                        Spacer(minLength: 0)
                                    }
                                    .contentShape(Rectangle())
                                    .girafanaTouchArea()
                                }
                                .buttonStyle(.plain)
                                .padding(.top, 8)
                                .padding(.horizontal, 2)
                                .help(isCollapsed ? "Expand section" : "Collapse section")
                                .accessibilityValue(isCollapsed ? "Collapsed" : "Expanded")
                                .accessibilityAddTraits(.isHeader)
                            }
                            if !isCollapsed {
                                ForEach(section.blocks) { block in
                                    switch block {
                                    case .statGrid(let stats):
                                        // A saved column count gives way at accessibility text
                                        // sizes, where fewer tiles fit side by side.
                                        let fixedCols = appState.displayPrefs.columns.fixedCount.map {
                                            dynamicTypeSize.isAccessibilitySize ? min($0, fittingStatColumnCount) : $0
                                        }
                                        let effectiveCols = fixedCols
                                            ?? (stats.count == 6 && statColumnCount == 4 ? 3 : min(statColumnCount, max(2, stats.count)))
                                        let cols = Array(
                                            repeating: GridItem(.flexible(), spacing: metrics.gridSpacing, alignment: .top),
                                            count: effectiveCols
                                        )
                                        LazyVGrid(columns: cols, spacing: metrics.gridSpacing) {
                                            ForEach(stats) { panel in
                                                let pinCfg = makePinConfig(for: panel)
                                                StatPanelCard(
                                                    pinConfig: pinCfg,
                                                    title: panel.displayTitle,
                                                    data: currentPanelData[panel.id],
                                                    metrics: metrics,
                                                    isPinned: appState.isPinned(
                                                        dashboardUID: summary.uid,
                                                        panelID: panel.id,
                                                        serverID: effectiveServerID
                                                    ),
                                                    onTogglePin: { appState.togglePin(pinCfg) }
                                                )
                                                .equatable()
                                                .girafanaTVPanelFocus()
                                            }
                                        }
                                    case .widePairGrid(let widePanels):
                                        let cols = Array(
                                            repeating: GridItem(.flexible(), spacing: metrics.gridSpacing, alignment: .top),
                                            count: wideColumnCount
                                        )
                                        LazyVGrid(columns: cols, spacing: metrics.gridSpacing) {
                                            ForEach(widePanels) { panel in
                                                panelView(panel, data: currentPanelData)
                                                    .girafanaTVPanelFocus()
                                            }
                                        }
                                    case .single(let panel):
                                        panelView(panel, data: currentPanelData)
                                            .girafanaTVPanelFocus()
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, metrics.horizontalInset)
            .padding(.top, 10)
            .padding(.bottom, 32)
        }
        .girafanaWallboardAutoScroll(
            appState.rotationPrefs.scroll,
            deadline: appState.rotationDeadline,
            turn: appState.rotationTurn,
            cycleSeconds: appState.rotationPrefs.interval.rawValue
        )
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { newWidth in
            guard newWidth > 0, abs(newWidth - containerWidth) > 24 else { return }
            containerWidth = newWidth
        }
        .background(Color.girafanaGroupedBackground)
        .modifier(
            ConditionalDashboardNavigationChrome(
                isEnabled: showsNavigationChrome,
                summary: summary,
                serverID: serverID,
                isLoading: isLoading,
                onRefresh: { triggerQueryAll() }
            )
        )
        .refreshable {
            await runLoad(forceRefetch: true)
        }
        .task(id: loadTaskID) {
            guard isActive else { return }
            if showsNavigationChrome, effectiveServerID == appState.activeServerID {
                appState.activeDashboardUID = summary.uid
            }
            await runLoad(forceRefetch: false)
        }
        .onChange(of: isActive) { _, active in
            if !active {
                cancelInFlightTasks()
            }
        }
        .onChange(of: appState.refreshNonce) { _, _ in
            // An automatic refresh (the wallboard's timer, rotating through one dashboard) skips
            // while a load is still running or when a connection change is already triggering a
            // full document reload via `.task(id: loadTaskID)`. If the dashboard document itself
            // is past its TTL, run a full reload so schema edits are picked up on wallboards too.
            guard isActive, !isLoading, isStateAligned else { return }
            let docAge = (documentFetchedAt ?? lastUpdatedAt).map { Date().timeIntervalSince($0) } ?? .infinity
            if document == nil || docAge >= Self.documentRefreshInterval {
                Task { await runLoad(forceRefetch: false) }
            } else {
                triggerQueryAll()
            }
        }
        .onDisappear {
            cancelInFlightTasks()
        }
        .sheet(item: $selectedLog) { entry in
            LogDetailSheet(entry: entry)
        }
        .sheet(item: $selectedTableRow) { row in
            TableRowDetailSheet(inspected: row)
        }
    }

    private func cancelInFlightTasks() {
        activeLoadTask?.cancel()
        activeLoadTask = nil
        activeQueryTask?.cancel()
        activeQueryTask = nil
        variableOptionsTask?.cancel()
        variableOptionsTask = nil
    }

    private var timeRangeBar: some View {
        HStack(spacing: 8) {
            Picker("Time Range", selection: Binding(
                get: { activeTimeRange },
                set: { preset in
                    timeRange = preset
                    appState.setDashboardTimeRange(
                        dashboardUID: summary.uid,
                        timeRange: preset,
                        serverID: effectiveServerID
                    )
                    triggerQueryAll()
                }
            )) {
                ForEach(TimeRangePreset.allCases) { preset in
                    Text(preset.label).tag(preset)
                }
            }
            .modifier(TimeRangePickerStyle(compact: dynamicTypeSize.isAccessibilitySize))
            Spacer(minLength: 0)
            DashboardFreshnessBadge(
                updatedAt: activeLastUpdatedAt,
                isRefreshing: isStateAligned && isRefreshingInBackground,
                refreshFailed: isStateAligned && backgroundRefreshFailed,
                errorDetail: isStateAligned ? errorMessage : nil,
                loadDurationMs: activeLoadDurationMs,
                staleThreshold: Self.staleDisplayThreshold,
                isTV: Self.isTV,
                onRefresh: { triggerQueryAll() }
            )
        }
    }

    @ViewBuilder
    private func variablesBar(_ vars: [TemplateVariable]) -> some View {
        let currentVars = activeVariableValues
        let currentOptions = activeDynamicVariableOptions
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(vars) { v in
                    let options = v.customOptions.isEmpty ? (currentOptions[v.name] ?? []) : v.customOptions
                    if v.type == "textbox" {
                        HStack(spacing: 6) {
                            Image(systemName: "magnifyingglass")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            TextField(v.displayLabel, text: Binding(
                                get: { currentVars[v.name] ?? "" },
                                set: { variableValues[v.name] = $0 }
                            ))
                            .textFieldStyle(.plain)
                            .font(.caption)
                            .girafanaCodeInput()
                            .frame(width: 120)
                            .onSubmit { triggerQueryAll() }
                            if !(currentVars[v.name] ?? "").isEmpty {
                                Button {
                                    variableValues[v.name] = ""
                                    triggerQueryAll()
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .girafanaTouchArea()
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Clear \(v.displayLabel)")
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color.girafanaCardBackground, in: Capsule())
                    } else if !options.isEmpty {
                        let allVal = v.allValue ?? ".+"
                        let curVal = currentVars[v.name] ?? allVal
                        let isAll = curVal == allVal || curVal == "$__all"
                        Menu {
                            if v.includeAll == true {
                                Button("All") {
                                    variableValues[v.name] = allVal
                                    triggerQueryAll()
                                }
                            }
                            ForEach(options, id: \.self) { opt in
                                Button(opt) {
                                    variableValues[v.name] = opt
                                    triggerQueryAll()
                                }
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Text("\(v.displayLabel):")
                                    .foregroundStyle(.secondary)
                                // Primary text: accent text on its own light tint is under 4.5:1.
                                Text(isAll ? "All" : curVal.replacingOccurrences(of: "kb-prd-", with: ""))
                                    .fontWeight(.semibold)
                                    .foregroundStyle(Color.primary)
                                Image(systemName: "chevron.down")
                                    .font(.caption2.weight(.semibold))
                                    .imageScale(.small)
                                    .foregroundStyle(.tertiary)
                            }
                            .font(.caption)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(
                                isAll ? Color.girafanaCardBackground : Color.accentColor.opacity(0.14),
                                in: Capsule()
                            )
                            .girafanaTouchArea()
                        }
                        .girafanaPlainMenu()
                        .tint(isAll ? .primary : .accentColor)
                    }
                }
            }
            // Room inside the clip for the chips' 44 pt touch areas; taken back outside.
            .padding(.vertical, 8)
        }
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .girafanaTrailingFade()
        .clipped()
        .padding(.vertical, -8)
    }

    @ViewBuilder
    private func panelView(_ panel: GrafanaPanel, data currentPanelData: [Int: PanelRenderData]) -> some View {
        let isFullWidth = dashboardLayout.fullWidthPanelIDs.contains(panel.id)
        let canToggleSpan = canPairCharts && (isVisualCard(panel) || isMultiSeriesStat(panel, data: currentPanelData))
        let savedHeight = dashboardLayout.panelHeights[panel.id].map { CGFloat($0) }
        let pinCfg = makePinConfig(for: panel)

        switch panel.type {
        case "timeseries", "barchart":
            TimeSeriesPanelCard(
                pinConfig: pinCfg,
                title: panel.displayTitle,
                data: currentPanelData[panel.id],
                metrics: metrics,
                isPinned: appState.isPinned(dashboardUID: summary.uid, panelID: panel.id, serverID: effectiveServerID),
                customChartHeight: savedHeight,
                onCommitChartHeight: { newHeight in
                    appState.setPanelHeight(
                        dashboardUID: summary.uid,
                        panelID: panel.id,
                        height: newHeight.map(Double.init),
                        serverID: effectiveServerID
                    )
                },
                onTogglePin: { appState.togglePin(pinCfg) }
            )
            .equatable()
            .contextMenu {
                panelLayoutContextMenu(panel: panel, canToggleSpan: canToggleSpan, isFullWidth: isFullWidth, hasCustomHeight: savedHeight != nil, supportsHeight: true)
            }
        case "gauge":
            GaugePanelCard(
                pinConfig: pinCfg,
                title: panel.displayTitle,
                data: currentPanelData[panel.id],
                metrics: metrics,
                isPinned: appState.isPinned(dashboardUID: summary.uid, panelID: panel.id, serverID: effectiveServerID),
                onTogglePin: { appState.togglePin(pinCfg) }
            )
            .equatable()
            .contextMenu {
                if canToggleSpan {
                    panelLayoutContextMenu(panel: panel, canToggleSpan: true, isFullWidth: isFullWidth, hasCustomHeight: false, supportsHeight: false)
                }
            }
        case "bargauge":
            BarGaugePanelCard(
                pinConfig: pinCfg,
                title: panel.displayTitle,
                data: currentPanelData[panel.id],
                metrics: metrics,
                isPinned: appState.isPinned(dashboardUID: summary.uid, panelID: panel.id, serverID: effectiveServerID),
                onTogglePin: { appState.togglePin(pinCfg) }
            )
            .equatable()
            .contextMenu {
                if canToggleSpan {
                    panelLayoutContextMenu(panel: panel, canToggleSpan: true, isFullWidth: isFullWidth, hasCustomHeight: false, supportsHeight: false)
                }
            }
        case "piechart":
            PieChartPanelCard(
                pinConfig: pinCfg,
                title: panel.displayTitle,
                data: currentPanelData[panel.id],
                metrics: metrics,
                isPinned: appState.isPinned(dashboardUID: summary.uid, panelID: panel.id, serverID: effectiveServerID),
                onTogglePin: { appState.togglePin(pinCfg) }
            )
            .equatable()
            .contextMenu {
                if canToggleSpan {
                    panelLayoutContextMenu(panel: panel, canToggleSpan: true, isFullWidth: isFullWidth, hasCustomHeight: false, supportsHeight: false)
                }
            }
        case "logs":
            LogsPanelCard(
                title: panel.displayTitle,
                data: currentPanelData[panel.id],
                metrics: metrics,
                onSelect: { selectedLog = $0 }
            )
        case "table":
            TablePanelCard(
                title: panel.displayTitle,
                data: currentPanelData[panel.id],
                metrics: metrics,
                layout: appState.tableLayout(dashboardUID: summary.uid, panelID: panel.id, serverID: effectiveServerID),
                onUpdateLayout: { mutate in
                    appState.updateTableLayout(dashboardUID: summary.uid, panelID: panel.id, serverID: effectiveServerID, mutate)
                },
                onResetLayout: {
                    appState.resetTableLayout(dashboardUID: summary.uid, panelID: panel.id, serverID: effectiveServerID)
                },
                onSelectRow: { cols, cells in
                    selectedTableRow = InspectedTableRow(panelTitle: panel.displayTitle, columns: cols, cells: cells)
                }
            )
        default:
            StatPanelCard(
                pinConfig: pinCfg,
                title: panel.displayTitle,
                data: currentPanelData[panel.id],
                metrics: metrics,
                isPinned: appState.isPinned(dashboardUID: summary.uid, panelID: panel.id, serverID: effectiveServerID),
                onTogglePin: { appState.togglePin(pinCfg) }
            )
            .equatable()
            .contextMenu {
                if canToggleSpan {
                    panelLayoutContextMenu(panel: panel, canToggleSpan: true, isFullWidth: isFullWidth, hasCustomHeight: false, supportsHeight: false)
                }
            }
        }
    }

    @ViewBuilder
    private func panelLayoutContextMenu(
        panel: GrafanaPanel,
        canToggleSpan: Bool,
        isFullWidth: Bool,
        hasCustomHeight: Bool,
        supportsHeight: Bool
    ) -> some View {
        if canToggleSpan {
            Button {
                appState.togglePanelFullWidth(dashboardUID: summary.uid, panelID: panel.id, serverID: effectiveServerID)
            } label: {
                Label(
                    isFullWidth ? "Return to Grid Width" : "Expand to Full Width",
                    systemImage: isFullWidth ? "rectangle.split.2x1" : "arrow.left.and.right.square"
                )
            }
        }
        if supportsHeight {
            Menu("Chart Height") {
                Button("Compact (160 pt)") {
                    appState.setPanelHeight(dashboardUID: summary.uid, panelID: panel.id, height: 160, serverID: effectiveServerID)
                }
                Button("Standard (Auto)") {
                    appState.setPanelHeight(dashboardUID: summary.uid, panelID: panel.id, height: nil, serverID: effectiveServerID)
                }
                Button("Tall (300 pt)") {
                    appState.setPanelHeight(dashboardUID: summary.uid, panelID: panel.id, height: 300, serverID: effectiveServerID)
                }
                Button("Extra Tall (400 pt)") {
                    appState.setPanelHeight(dashboardUID: summary.uid, panelID: panel.id, height: 400, serverID: effectiveServerID)
                }
            }
            if hasCustomHeight {
                Button("Reset Chart Height") {
                    appState.setPanelHeight(dashboardUID: summary.uid, panelID: panel.id, height: nil, serverID: effectiveServerID)
                }
            }
        }
    }

    private func makePinConfig(for panel: GrafanaPanel) -> PinnedPanelConfig {
        let liveTitle = appState.dashboards.first(where: { $0.uid == summary.uid })?.title
            ?? activeDocument?.title
            ?? summary.title
        return PinnedPanelConfig(
            serverID: effectiveServerID,
            serverName: targetServer?.displayName,
            dashboardUID: summary.uid,
            dashboardTitle: liveTitle.isEmpty ? summary.title : liveTitle,
            panelID: panel.id,
            panelTitle: panel.displayTitle,
            timeRange: activeTimeRange
        )
    }

    private func triggerQueryAll() {
        // Without an aligned document (load failed, or server connection changed) there are no
        // trusted panels to query, so reload the dashboard definition under the active connection.
        guard document != nil, isStateAligned else {
            Task { await runLoad(forceRefetch: true) }
            return
        }
        // A load still running (the first one, or pull to refresh) would query with the old
        // settings; it stops, like an earlier query does.
        activeLoadTask?.cancel()
        activeLoadTask = nil
        activeQueryTask?.cancel()
        loadGeneration += 1
        let gen = loadGeneration
        let expectedRevision = currentConnectionRevision
        activeQueryTask = Task {
            await queryAll(
                generation: gen,
                existingClient: nil,
                pendingDocument: nil,
                pendingVariables: nil,
                pendingDocumentFetchedAt: nil,
                expectedRevision: expectedRevision
            )
        }
    }

    /// Loads the dashboard as the one load in flight: a newer load or query stops it, and so does
    /// whatever awaits it (the view going away, pull to refresh ending).
    private func runLoad(forceRefetch: Bool) async {
        activeLoadTask?.cancel()
        let task = Task { await loadDashboard(forceRefetch: forceRefetch) }
        activeLoadTask = task
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func applyCachedSnapshot(
        _ cached: CachedDashboardState,
        serverID: UUID?,
        connectionRevision: Int,
        savedTimeRange: TimeRangePreset
    ) {
        document = cached.document
        loadedDashboardUID = summary.uid
        loadedServerID = serverID
        loadedConnectionRevision = connectionRevision
        panelData = cached.panelData
        variableValues = cached.variableValues
        dynamicVariableOptions = cached.dynamicVariableOptions
        loadDurationMs = cached.loadDurationMs
        lastUpdatedAt = cached.updatedAt
        documentFetchedAt = cached.documentFetchedAt
        committedSnapshot = cached
        timeRange = savedTimeRange
        errorMessage = nil
        backgroundRefreshFailed = false
    }

    private func loadDashboard(forceRefetch: Bool) async {
        activeQueryTask?.cancel()
        activeQueryTask = nil
        variableOptionsTask?.cancel()
        variableOptionsTask = nil

        loadGeneration += 1
        let gen = loadGeneration
        let currentServerID = effectiveServerID
        let expectedRevision = currentConnectionRevision
        let targetUID = summary.uid
        let savedTimeRange = appState.dashboardLayout(for: targetUID, serverID: currentServerID).timeRange ?? .h6
        let switchingDashboard = loadedDashboardUID != targetUID
            || loadedServerID != currentServerID
            || loadedConnectionRevision != expectedRevision
        var needsDocumentFetch = forceRefetch
        var preserveUserVariables = false

        if switchingDashboard {
            selectedLog = nil
            selectedTableRow = nil
            stagedVariableOptions = nil
            backgroundRefreshFailed = false
            // L1 synchronous RAM hit (0 ms); otherwise try L2 FIFO encrypted disk cache before network.
            let cached: CachedDashboardState?
            if let ramHit = appState.cachedDashboard(for: targetUID, serverID: currentServerID) {
                cached = ramHit
            } else {
                cached = await appState.loadCachedDashboard(for: targetUID, serverID: currentServerID)
                guard !Task.isCancelled,
                      loadGeneration == gen,
                      currentConnectionRevision == expectedRevision
                else { return }
            }

            if let cached {
                applyCachedSnapshot(
                    cached,
                    serverID: currentServerID,
                    connectionRevision: expectedRevision,
                    savedTimeRange: savedTimeRange
                )
                let now = Date()
                let panelAge = now.timeIntervalSince(cached.updatedAt)
                let docAge = now.timeIntervalSince(cached.documentFetchedAt)
                if !forceRefetch,
                   !appState.isRotating,
                   !cached.needsRevalidation,
                   cached.timeRange == savedTimeRange,
                   panelAge < Self.cacheFreshnessInterval,
                   docAge < Self.documentRefreshInterval
                {
                    isLoading = false
                    isRefreshingInBackground = false
                    return
                }
                if forceRefetch || docAge >= Self.documentRefreshInterval {
                    needsDocumentFetch = true
                    preserveUserVariables = true
                }
            } else {
                document = nil
                loadedDashboardUID = targetUID
                loadedServerID = currentServerID
                loadedConnectionRevision = expectedRevision
                panelData = [:]
                variableValues = [:]
                dynamicVariableOptions = [:]
                loadDurationMs = nil
                lastUpdatedAt = nil
                documentFetchedAt = nil
                committedSnapshot = nil
                timeRange = savedTimeRange
                needsDocumentFetch = true
            }
        } else if !forceRefetch, document != nil {
            let now = Date()
            let rangeChanged = timeRange != savedTimeRange
            let docAge = (documentFetchedAt ?? lastUpdatedAt).map { now.timeIntervalSince($0) } ?? .infinity
            if rangeChanged {
                timeRange = savedTimeRange
                if docAge >= Self.documentRefreshInterval {
                    needsDocumentFetch = true
                    preserveUserVariables = true
                }
            } else if !appState.isRotating,
                      committedSnapshot?.needsRevalidation != true,
                      let updatedAt = lastUpdatedAt,
                      now.timeIntervalSince(updatedAt) < Self.cacheFreshnessInterval,
                      docAge < Self.documentRefreshInterval
            {
                return
            } else if docAge >= Self.documentRefreshInterval {
                needsDocumentFetch = true
                preserveUserVariables = true
            }
        } else {
            needsDocumentFetch = true
            preserveUserVariables = (document != nil)
        }

        let hasVisibleCache = document != nil && !panelData.isEmpty
        isLoading = true
        isRefreshingInBackground = hasVisibleCache
        backgroundRefreshFailed = false
        if !hasVisibleCache {
            errorMessage = nil
        }
        defer {
            if loadGeneration == gen {
                isLoading = false
                isRefreshingInBackground = false
            }
        }
        do {
            let client = try await appState.makeClientAsync(for: currentServerID)
            guard !Task.isCancelled,
                  loadGeneration == gen,
                  currentConnectionRevision == expectedRevision
            else { return }

            var pendingDoc: DashboardDocument?
            var pendingVars: [String: String]?
            var pendingDocFetchedAt: Date?

            if document == nil || needsDocumentFetch {
                let existingVars = preserveUserVariables ? variableValues : [:]
                let existingOptions = preserveUserVariables ? dynamicVariableOptions : [:]
                let fetched = try await Task.detached(priority: .userInitiated) { () async throws -> (
                    document: DashboardDocument,
                    variables: [String: String],
                    lokiVars: [(String, String)],
                    fetchedAt: Date
                ) in
                    let doc = try await client.fetchDashboard(uid: targetUID)
                    var nextVars: [String: String] = [:]
                    for v in doc.templating?.list ?? [] {
                        if let kept = existingVars[v.name] {
                            nextVars[v.name] = kept
                        } else if v.type == "textbox" {
                            nextVars[v.name] = v.current?.value?.stringValue ?? ""
                        } else if v.includeAll == true {
                            nextVars[v.name] = v.allValue ?? ".+"
                        } else if let cur = v.current?.value?.stringValue {
                            nextVars[v.name] = cur
                        }
                    }
                    let lokiVars = (doc.templating?.list ?? []).compactMap { v -> (String, String)? in
                        guard let label = v.lokiLabelName else { return nil }
                        return (v.name, label)
                    }
                    return (doc, nextVars, lokiVars, Date())
                }.value
                guard !Task.isCancelled,
                      loadGeneration == gen,
                      currentConnectionRevision == expectedRevision
                else { return }

                if hasVisibleCache {
                    // Hold the refreshed document & variables until panel queries finish so
                    // on-screen state and cached snapshots never mix a new schema with old data.
                    pendingDoc = fetched.document
                    pendingVars = fetched.variables
                    pendingDocFetchedAt = fetched.fetchedAt
                } else {
                    if document != fetched.document {
                        document = fetched.document
                    }
                    loadedDashboardUID = targetUID
                    loadedServerID = currentServerID
                    loadedConnectionRevision = expectedRevision
                    documentFetchedAt = fetched.fetchedAt
                    if variableValues != fetched.variables {
                        variableValues = fetched.variables
                    }
                    if !preserveUserVariables && !dynamicVariableOptions.isEmpty {
                        dynamicVariableOptions = [:]
                    } else if preserveUserVariables && dynamicVariableOptions.isEmpty && !existingOptions.isEmpty {
                        dynamicVariableOptions = existingOptions
                    }
                }

                // Populate Loki label picker options concurrently off the main thread so a slow
                // or unreachable Loki endpoint never blocks panel data or the UI thread.
                let lokiUID = targetServer?.defaultLokiUID
                    ?? (currentServerID == appState.activeServerID ? appState.lokiDatasources.first?.uid : nil)
                if let lokiUID, !fetched.lokiVars.isEmpty {
                    let queryVars = fetched.lokiVars
                    let targetDoc = fetched.document
                    variableOptionsTask = Task.detached(priority: .utility) {
                        var collected: [String: [String]] = [:]
                        await withTaskGroup(of: (String, [String]).self) { group in
                            for (varName, label) in queryVars {
                                group.addTask {
                                    let vals = (try? await client.lokiLabelValues(datasourceUID: lokiUID, label: label, range: .h24)) ?? []
                                    return (varName, vals)
                                }
                            }
                            for await (varName, vals) in group where !vals.isEmpty {
                                collected[varName] = vals
                            }
                        }
                        guard !Task.isCancelled, !collected.isEmpty else { return }
                        let finalOptions = collected
                        await MainActor.run {
                            guard loadGeneration == gen,
                                  currentConnectionRevision == expectedRevision
                            else { return }
                            if document == targetDoc {
                                // The document is already visible on screen: update dropdown options
                                // and patch the committed snapshot if it matches this document.
                                if dynamicVariableOptions != finalOptions {
                                    dynamicVariableOptions = finalOptions
                                }
                                if var committed = committedSnapshot,
                                   committed.serverID == currentServerID,
                                   committed.dashboardUID == targetUID,
                                   committed.document == targetDoc
                                {
                                    committed.dynamicVariableOptions = finalOptions
                                    committedSnapshot = committed
                                    appState.cacheDashboard(committed, expectedRevision: expectedRevision)
                                }
                            } else {
                                // Stage options with the pending document so visible state isn't
                                // updated before the new document and panel data commit together.
                                stagedVariableOptions = (document: targetDoc, options: finalOptions)
                            }
                        }
                    }
                }
            }
            guard !Task.isCancelled,
                  loadGeneration == gen,
                  currentConnectionRevision == expectedRevision
            else { return }
            await queryAll(
                generation: gen,
                existingClient: client,
                pendingDocument: pendingDoc,
                pendingVariables: pendingVars,
                pendingDocumentFetchedAt: pendingDocFetchedAt,
                expectedRevision: expectedRevision
            )
        } catch {
            guard !Task.isCancelled,
                  loadGeneration == gen,
                  currentConnectionRevision == expectedRevision
            else { return }
            if document != nil && !panelData.isEmpty {
                // Keep showing the cached dashboard and flag it as stale instead of blanking out.
                backgroundRefreshFailed = true
                errorMessage = error.localizedDescription
            } else {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func commitSnapshot(
        document: DashboardDocument,
        panelData: [Int: PanelRenderData],
        variableValues: [String: String],
        timeRange: TimeRangePreset,
        loadDurationMs: Int?,
        updatedAt: Date,
        documentFetchedAt: Date,
        expectedRevision: Int,
        needsRevalidation: Bool = false
    ) {
        guard isStateAligned, currentConnectionRevision == expectedRevision else { return }
        let snapshot = CachedDashboardState(
            serverID: effectiveServerID,
            dashboardUID: summary.uid,
            document: document,
            panelData: panelData,
            variableValues: variableValues,
            dynamicVariableOptions: dynamicVariableOptions,
            timeRange: timeRange,
            loadDurationMs: loadDurationMs,
            updatedAt: updatedAt,
            documentFetchedAt: documentFetchedAt,
            connectionHash: appState.resolvedConnectionHash(for: effectiveServerID),
            needsRevalidation: needsRevalidation
        )
        committedSnapshot = snapshot
        appState.cacheDashboard(snapshot, expectedRevision: expectedRevision)
    }

    private func queryAll(
        generation: Int,
        existingClient: GrafanaClient?,
        pendingDocument: DashboardDocument?,
        pendingVariables: [String: String]?,
        pendingDocumentFetchedAt: Date?,
        expectedRevision: Int
    ) async {
        let effectiveDoc = pendingDocument ?? document
        let effectiveVars = pendingVariables ?? variableValues
        let panels = Self.flattenPanels(effectiveDoc)
        guard !panels.isEmpty else {
            if loadGeneration == generation, currentConnectionRevision == expectedRevision {
                let now = Date()
                if let pendingDocument { document = pendingDocument }
                if let pendingVariables { variableValues = pendingVariables }
                if let pendingDocumentFetchedAt { documentFetchedAt = pendingDocumentFetchedAt }
                lastUpdatedAt = now
                backgroundRefreshFailed = false
                errorMessage = nil
                if let doc = document {
                    commitSnapshot(
                        document: doc,
                        panelData: panelData,
                        variableValues: variableValues,
                        timeRange: timeRange,
                        loadDurationMs: loadDurationMs,
                        updatedAt: now,
                        documentFetchedAt: documentFetchedAt ?? now,
                        expectedRevision: expectedRevision
                    )
                }
                isLoading = false
                isRefreshingInBackground = false
            }
            return
        }
        let hasVisibleCache = !panelData.isEmpty
        isLoading = true
        isRefreshingInBackground = hasVisibleCache
        backgroundRefreshFailed = false
        defer {
            if loadGeneration == generation {
                isLoading = false
                isRefreshingInBackground = false
            }
        }
        let started = Date()
        let selectedTimeRange = timeRange
        do {
            let client: GrafanaClient
            if let existingClient {
                client = existingClient
            } else {
                client = try await appState.makeClientAsync(for: effectiveServerID)
            }
            guard !Task.isCancelled,
                  loadGeneration == generation,
                  currentConnectionRevision == expectedRevision
            else { return }

            let results: [Int: PanelRenderData]
            if hasVisibleCache {
                // Cached panels are already rendered at 120fps: fetch and parse everything off the
                // main thread and apply a single atomic update once complete.
                results = await Task.detached(priority: .userInitiated) {
                    await client.queryPanels(
                        panels,
                        timeRange: selectedTimeRange,
                        variables: effectiveVars,
                        onBatch: nil
                    )
                }.value
            } else {
                // Cold load: stream progressively with a background coalescer so panels appear
                // quickly without flooding `@MainActor` with back-to-back layout passes.
                let coalescer = PanelBatchCoalescer { merged in
                    await MainActor.run {
                        guard loadGeneration == generation,
                              currentConnectionRevision == expectedRevision
                        else { return }
                        var updated = panelData
                        var changed = false
                        for (panelID, renderData) in merged where updated[panelID] != renderData {
                            updated[panelID] = renderData
                            changed = true
                        }
                        if changed {
                            panelData = updated
                        }
                    }
                }
                results = await Task.detached(priority: .userInitiated) {
                    await client.queryPanels(
                        panels,
                        timeRange: selectedTimeRange,
                        variables: effectiveVars
                    ) { batch in
                        await coalescer.enqueue(batch)
                    }
                }.value
                await coalescer.cancel()
            }

            guard !Task.isCancelled,
                  loadGeneration == generation,
                  currentConnectionRevision == expectedRevision
            else { return }

            let durationMs = Int(Date().timeIntervalSince(started) * 1000)
            let queryableIDs = DashboardRefreshMerge.queryablePanelIDs(in: panels)

            if hasVisibleCache {
                let inputsChanged = (pendingDocument != nil && pendingDocument != document)
                    || (pendingVariables != nil && pendingVariables != variableValues)
                    || (committedSnapshot != nil && committedSnapshot?.timeRange != selectedTimeRange)
                let outcome = DashboardRefreshMerge.merge(
                    existing: panelData,
                    incoming: results,
                    queryableIDs: queryableIDs,
                    inputsChanged: inputsChanged
                )

                if outcome.failed {
                    // Partial or full failure: keep cached values for failed panels, never rewrite
                    // if all real queries failed or if the document/variables changed, and flag Stale.
                    if outcome.shouldCommit, panelData != outcome.merged {
                        panelData = outcome.merged
                        if let doc = document, let previousUpdatedAt = lastUpdatedAt {
                            commitSnapshot(
                                document: doc,
                                panelData: outcome.merged,
                                variableValues: variableValues,
                                timeRange: timeRange,
                                loadDurationMs: loadDurationMs,
                                updatedAt: previousUpdatedAt,
                                documentFetchedAt: documentFetchedAt ?? previousUpdatedAt,
                                expectedRevision: expectedRevision,
                                needsRevalidation: committedSnapshot?.needsRevalidation ?? false
                            )
                        }
                    }
                    backgroundRefreshFailed = true
                    errorMessage = outcome.firstError
                } else {
                    // Full success: atomically commit document, variables, staged options, panels, and timestamp.
                    let now = Date()
                    if let pendingDocument, document != pendingDocument {
                        document = pendingDocument
                    }
                    if let pendingVariables, variableValues != pendingVariables {
                        variableValues = pendingVariables
                    }
                    if let pendingDocumentFetchedAt {
                        documentFetchedAt = pendingDocumentFetchedAt
                    }
                    if let staged = stagedVariableOptions, staged.document == document {
                        dynamicVariableOptions = staged.options
                        stagedVariableOptions = nil
                    }
                    if panelData != outcome.merged {
                        panelData = outcome.merged
                    }
                    loadDurationMs = durationMs
                    lastUpdatedAt = now
                    backgroundRefreshFailed = false
                    errorMessage = nil
                    if let doc = document {
                        commitSnapshot(
                            document: doc,
                            panelData: outcome.merged,
                            variableValues: variableValues,
                            timeRange: timeRange,
                            loadDurationMs: durationMs,
                            updatedAt: now,
                            documentFetchedAt: documentFetchedAt ?? now,
                            expectedRevision: expectedRevision
                        )
                    }
                }
            } else {
                let now = Date()
                if panelData != results {
                    panelData = results
                }
                loadDurationMs = durationMs
                let queryableResults = queryableIDs.compactMap { results[$0] }
                let anyRealSuccess = queryableIDs.isEmpty || queryableResults.contains { value in
                    if case .error = value { return false }
                    return true
                }
                let firstError: String? = queryableResults.compactMap { value in
                    if case .error(let msg) = value { return msg }
                    return nil
                }.first

                if !queryableIDs.isEmpty && !anyRealSuccess {
                    // All real queries errored on a cold load: show the errors without poisoning the cache.
                    backgroundRefreshFailed = true
                    errorMessage = firstError
                } else {
                    lastUpdatedAt = now
                    backgroundRefreshFailed = (firstError != nil)
                    errorMessage = firstError
                    if let doc = document {
                        commitSnapshot(
                            document: doc,
                            panelData: results,
                            variableValues: variableValues,
                            timeRange: timeRange,
                            loadDurationMs: durationMs,
                            updatedAt: now,
                            documentFetchedAt: documentFetchedAt ?? now,
                            expectedRevision: expectedRevision
                        )
                    }
                }
            }
        } catch {
            guard !Task.isCancelled,
                  loadGeneration == generation,
                  currentConnectionRevision == expectedRevision
            else { return }
            if hasVisibleCache {
                backgroundRefreshFailed = true
            }
            errorMessage = error.localizedDescription
        }
    }
}

/// Pure merge logic for stale-while-revalidate dashboard refreshes. Tracks real queryable panels
/// separately from queryless static panels so static `.empty` panels never mask a total query
/// failure, and refuses to mix partial results across changed document/variable inputs.
struct DashboardRefreshMergeResult {
    let merged: [Int: PanelRenderData]
    let failed: Bool
    let shouldCommit: Bool
    let firstError: String?
}

enum DashboardRefreshMerge {
    static func queryablePanelIDs(in panels: [GrafanaPanel]) -> Set<Int> {
        var ids = Set<Int>()
        for panel in panels where panel.type != "row" {
            guard let targets = panel.targets else { continue }
            let hasRealQuery = targets.contains { target in
                guard target.hide != true else { return false }
                guard (target.datasource ?? panel.datasource)?.uid != nil else { return false }
                return target.rawSql != nil || target.expr != nil
            }
            if hasRealQuery {
                ids.insert(panel.id)
            }
        }
        return ids
    }

    static func merge(
        existing: [Int: PanelRenderData],
        incoming: [Int: PanelRenderData],
        queryableIDs: Set<Int>,
        inputsChanged: Bool
    ) -> DashboardRefreshMergeResult {
        var merged = existing
        var realSucceeded = 0
        var realFailed = 0
        var firstError: String?

        for (panelID, newData) in incoming {
            let isQueryable = queryableIDs.contains(panelID)
            if case .error(let msg) = newData {
                if isQueryable { realFailed += 1 }
                if firstError == nil { firstError = msg }
                if let prior = existing[panelID], case .error = prior {
                    merged[panelID] = newData
                } else if existing[panelID] == nil {
                    merged[panelID] = newData
                }
            } else {
                if isQueryable { realSucceeded += 1 }
                merged[panelID] = newData
            }
        }

        if realFailed > 0 {
            // Never mix partial results into a different document/variable set, and never rewrite
            // the cache when every real query failed (even if static queryless panels returned .empty).
            if inputsChanged || realSucceeded == 0 {
                return DashboardRefreshMergeResult(
                    merged: existing,
                    failed: true,
                    shouldCommit: false,
                    firstError: firstError
                )
            }
            return DashboardRefreshMergeResult(
                merged: merged,
                failed: true,
                shouldCommit: true,
                firstError: firstError
            )
        }

        return DashboardRefreshMergeResult(
            merged: incoming,
            failed: false,
            shouldCommit: true,
            firstError: nil
        )
    }
}

/// Coalesces rapid progressive panel query chunks on a background actor so cold dashboard loads
/// deliver the very first batch immediately (0 ms) and fold subsequent bursts into ~90 ms ticks,
/// keeping the main UI thread smooth at 120 fps.
private actor PanelBatchCoalescer {
    private var pending: [Int: PanelRenderData] = [:]
    private var flushTask: Task<Void, Never>?
    private var hasDeliveredInitial = false
    private let deliver: @Sendable ([Int: PanelRenderData]) async -> Void

    init(deliver: @escaping @Sendable ([Int: PanelRenderData]) async -> Void) {
        self.deliver = deliver
    }

    func enqueue(_ batch: [Int: PanelRenderData]) async {
        for (k, v) in batch {
            pending[k] = v
        }
        if !hasDeliveredInitial {
            hasDeliveredInitial = true
            let immediate = pending
            pending.removeAll(keepingCapacity: true)
            await deliver(immediate)
            return
        }
        guard flushTask == nil else { return }
        flushTask = Task {
            try? await Task.sleep(for: .milliseconds(90))
            guard !Task.isCancelled else { return }
            await self.flush()
        }
    }

    private func flush() async {
        flushTask = nil
        guard !pending.isEmpty else { return }
        let batch = pending
        pending.removeAll(keepingCapacity: true)
        await deliver(batch)
    }

    func cancel() {
        flushTask?.cancel()
        flushTask = nil
        pending.removeAll()
    }
}

/// Isolated freshness/staleness pill for `timeRangeBar`. Uses its own `TimelineView` so relative
/// age ticks ("2m ago" → "3m ago") never invalidate `DashboardDetailView` or re-render charts.
private struct DashboardFreshnessBadge: View {
    let updatedAt: Date?
    let isRefreshing: Bool
    let refreshFailed: Bool
    let errorDetail: String?
    let loadDurationMs: Int?
    let staleThreshold: TimeInterval
    let isTV: Bool
    let onRefresh: () -> Void

    var body: some View {
        if let updatedAt {
            TimelineView(.periodic(from: .now, by: 30)) { context in
                badgeBody(now: context.date, updatedAt: updatedAt)
            }
        } else if let ms = loadDurationMs {
            Text("\(ms) ms")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .fixedSize()
        }
    }

    @ViewBuilder
    private func badgeBody(now: Date, updatedAt: Date) -> some View {
        let age = max(0, now.timeIntervalSince(updatedAt))
        let isStale = refreshFailed || age >= staleThreshold
        let ageText = Self.formatAge(age)

        if isRefreshing {
            HStack(spacing: 5) {
                GirafanaSpinner(size: 10, lineWidth: 1.6)
                Text(age >= staleThreshold ? "Updating · \(ageText)" : "Updating")
                    .font(.caption2.weight(.medium).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .background(Color.girafanaTertiaryFill, in: Capsule())
            .fixedSize()
            .accessibilityLabel("Updating dashboard data")
        } else if isStale {
            let tint: Color = refreshFailed ? SemanticColor.orange.swiftUIColor : .secondary
            let label = HStack(spacing: 4) {
                Image(systemName: refreshFailed ? "clock.badge.exclamationmark" : "clock.arrow.circlepath")
                    .font(.caption2.weight(.semibold))
                Text("Stale · \(ageText)")
                    .font(.caption2.weight(.semibold).monospacedDigit())
            }
            .foregroundStyle(refreshFailed ? tint : .primary)
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .background(
                refreshFailed ? tint.opacity(0.14) : Color.girafanaTertiaryFill,
                in: Capsule()
            )
            .fixedSize()

            if isTV {
                label
            } else {
                Button(action: onRefresh) {
                    label
                }
                .buttonStyle(.plain)
                .help(
                    refreshFailed
                        ? "Showing cached data (\(errorDetail ?? "refresh failed")) — click to retry"
                        : "Showing cached data from \(ageText) — click to refresh"
                )
                .accessibilityLabel("Stale data from \(ageText). Refresh dashboard.")
            }
        } else if let ms = loadDurationMs {
            Text("\(ms) ms")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .fixedSize()
        }
    }

    private static func formatAge(_ seconds: TimeInterval) -> String {
        let s = Int(seconds)
        if s < 60 { return "just now" }
        let minutes = s / 60
        if minutes < 60 { return "\(minutes)m ago" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours)h ago" }
        return "\(hours / 24)d ago"
    }
}

/// Isolated subview so per-second `rotationSecondsRemaining` ticks only re-render this banner
/// instead of re-evaluating every chart and panel in `DashboardDetailView`.
private struct RotationStatusBanner: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Circle()
                    .fill(appState.isRotationPaused ? SemanticColor.orange.swiftUIColor : SemanticColor.green.swiftUIColor)
                    .frame(width: 8, height: 8)

                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(appState.isRotationPaused ? "Rotation Paused" : "Auto-Rotating")
                            .font(.caption.weight(.semibold))
                        if let pos = appState.rotationCurrentPosition {
                            Text("\(pos.index)/\(pos.total)")
                                .font(.caption2.weight(.semibold).monospacedDigit())
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(Color.accentColor.opacity(0.15), in: Capsule())
                                // Primary text: accent text on its own light tint is under 4.5:1.
                                .foregroundStyle(Color.primary)
                        }
                    }
                    Text("Next dashboard in \(appState.rotationSecondsRemaining)s")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 6)

                HStack(spacing: 8) {
                    Button {
                        appState.advanceRotation(step: -1)
                    } label: {
                        Image(systemName: "backward.end.fill")
                            .font(.caption)
                            .girafanaTouchArea()
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Previous Dashboard")

                    Button {
                        appState.togglePauseRotation()
                    } label: {
                        Image(systemName: appState.isRotationPaused ? "play.fill" : "pause.fill")
                            .font(.caption)
                            .foregroundStyle(Color.accentColor)
                            .girafanaTouchArea()
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(appState.isRotationPaused ? "Resume Rotation" : "Pause Rotation")

                    Button {
                        appState.advanceRotation(step: 1)
                    } label: {
                        Image(systemName: "forward.end.fill")
                            .font(.caption)
                            .girafanaTouchArea()
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Next Dashboard")

                    Menu {
                        ForEach(RotationInterval.allCases) { interval in
                            Button(interval.longLabel) {
                                appState.setRotationInterval(interval)
                            }
                        }
                    } label: {
                        Text(appState.rotationPrefs.interval.label)
                            .font(.caption2.weight(.semibold).monospacedDigit())
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Color.girafanaTertiaryFill, in: Capsule())
                            .girafanaTouchArea()
                    }
                    .girafanaPlainMenu()
                    .accessibilityLabel("Rotation Interval")
                    .accessibilityValue(appState.rotationPrefs.interval.longLabel)

                    Button {
                        appState.stopRotation()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .girafanaTouchArea()
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Stop Rotation")
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)

            ZStack(alignment: .leading) {
                Rectangle().fill(Color.accentColor.opacity(0.14))
                Rectangle()
                    .fill(Color.accentColor)
                    .scaleEffect(x: max(0.001, appState.rotationProgress), y: 1, anchor: .leading)
                    .animation(.linear(duration: 0.9), value: appState.rotationSecondsRemaining)
            }
            .frame(height: 2.5)
        }
        .background(Color.girafanaCardBackground, in: .girafanaCard)
        .clipShape(.girafanaCard)
    }
}

/// Six segments at accessibility text sizes don't fit; there the picker is a menu that names the
/// chosen range.
private struct TimeRangePickerStyle: ViewModifier {
    let compact: Bool

    func body(content: Content) -> some View {
        if compact {
            content
                .pickerStyle(.menu)
                .fixedSize()
        } else {
            content
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 440)
        }
    }
}

private struct ConditionalDashboardNavigationChrome: ViewModifier {
    let isEnabled: Bool
    let summary: DashboardSummary
    let serverID: UUID?
    let isLoading: Bool
    let onRefresh: () -> Void

    func body(content: Content) -> some View {
        if isEnabled {
            content.modifier(
                DashboardNavigationChrome(
                    summary: summary,
                    serverID: serverID,
                    isLoading: isLoading,
                    onRefresh: onRefresh,
                    titleMenuDashboards: [],
                    onSelectDashboard: nil
                )
            )
        } else {
            content
        }
    }
}

private struct DashboardNavigationChrome: ViewModifier {
    let summary: DashboardSummary
    let serverID: UUID?
    let isLoading: Bool
    let onRefresh: () -> Void
    let titleMenuDashboards: [DashboardSummary]
    let onSelectDashboard: ((DashboardSummary) -> Void)?

    @Environment(AppState.self) private var appState
    @Environment(PurchaseManager.self) private var purchases
    @Environment(\.girafanaUsesTabBar) private var usesTabBar

    /// The toolbar follows the app's layout, not the width: beside the sidebar it has Pin to
    /// Sidebar and the separate controls; under the tab bar one menu.
    private var usesSidebarLayout: Bool {
        #if os(iOS)
        return !usesTabBar
        #else
        return true
        #endif
    }

    private var effectiveServerID: UUID? {
        serverID ?? appState.activeServerID
    }

    private var targetServer: ServerProfile? {
        if let id = effectiveServerID {
            return appState.servers.first(where: { $0.id == id })
        }
        return appState.activeServer
    }

    private var isPinnedToSidebar: Bool {
        appState.isDashboardPinned(uid: summary.uid, serverID: effectiveServerID)
    }

    func body(content: Content) -> some View {
        content
            .navigationTitle(summary.title)
            #if os(macOS)
            .navigationSubtitle(
                (serverID != nil && appState.hasMultipleServers)
                    ? (targetServer?.displayName ?? "")
                    : ""
            )
            #endif
            .girafanaInlineTitle()
            .girafanaHideCompactTabBar(isCompact: !usesSidebarLayout)
            #if os(iOS)
            .modifier(
                DashboardTitleMenuModifier(
                    dashboards: titleMenuDashboards,
                    favorites: appState.favorites,
                    activeUID: summary.uid,
                    onSelect: onSelectDashboard
                )
            )
            #endif
            #if !os(tvOS)
            .toolbar {
                if usesSidebarLayout {
                    ToolbarItemGroup(placement: .girafanaTrailing) {
                        Button {
                            appState.togglePinDashboard(summary, serverID: effectiveServerID)
                        } label: {
                            Label(
                                isPinnedToSidebar ? "Unpin from Sidebar" : "Pin to Sidebar",
                                systemImage: isPinnedToSidebar ? "pin.fill" : "pin"
                            )
                            .foregroundStyle(isPinnedToSidebar ? Color.accentColor : .primary)
                        }
                        .help(isPinnedToSidebar ? "Unpin dashboard from sidebar" : "Pin dashboard to sidebar")

                        Menu {
                            displayOptionsMenuContent
                        } label: {
                            Label("Display Options", systemImage: "textformat.size")
                        }
                        .help("Display size, density, columns, and theme")

                        Button(action: toggleRotationHere) {
                            Label(
                                appState.isRotating ? "Stop Rotation" : "Start Rotation",
                                systemImage: appState.isRotating ? "stop.circle.fill" : "play.rectangle"
                            )
                            .foregroundStyle(appState.isRotating ? Color.accentColor : .primary)
                        }
                        .help(appState.isRotating ? "Stop automatic rotation" : "Start automatic dashboard rotation")
                    }
                } else {
                    // iPhone: one menu, so the dashboard's title keeps the room it needs.
                    ToolbarItem(placement: .girafanaTrailing) {
                        Menu {
                            Button(action: toggleRotationHere) {
                                Label(
                                    appState.isRotating ? "Stop Rotation" : "Start Rotation",
                                    systemImage: appState.isRotating ? "stop.circle" : "play.rectangle"
                                )
                            }
                            Divider()
                            displayOptionsMenuContent
                        } label: {
                            Label("Dashboard Options", systemImage: "ellipsis")
                        }
                    }
                }

                #if os(macOS)
                if #available(macOS 26.0, *) {
                    ToolbarSpacer(.fixed, placement: .girafanaTrailing)
                }

                ToolbarItem(placement: .girafanaTrailing) {
                    GirafanaRefreshButton(isLoading: isLoading, restartsWhileLoading: true, help: "Refresh dashboard") {
                        onRefresh()
                    }
                }
                #endif
            }
            #endif
    }

    private func toggleRotationHere() {
        if appState.isRotating || appState.canUseWallboardRotation(isPro: purchases.isPro) {
            if !appState.isRotating, let sid = effectiveServerID, sid != appState.activeServerID {
                Task {
                    await appState.switchServer(to: sid, pendingDashboardUID: summary.uid)
                    appState.startRotation()
                }
            } else {
                if !appState.isRotating {
                    appState.activeDashboardUID = summary.uid
                }
                appState.toggleRotation()
            }
        } else {
            appState.presentPaywall(for: .wallboardRotation)
        }
    }

    @ViewBuilder
    private var displayOptionsMenuContent: some View {
        Menu("Text Size (\(appState.displayPrefs.scale.rawValue))") {
            ForEach(DisplayScale.allCases) { scale in
                Button {
                    var prefs = appState.displayPrefs
                    prefs.scale = scale
                    appState.updateDisplayPreferences(prefs)
                } label: {
                    HStack {
                        Text(scale.rawValue)
                        if appState.displayPrefs.scale == scale { Image(systemName: "checkmark") }
                    }
                }
            }
        }

        Menu("Density (\(appState.displayPrefs.density.rawValue))") {
            ForEach(DashboardDensity.allCases) { density in
                Button {
                    var prefs = appState.displayPrefs
                    prefs.density = density
                    appState.updateDisplayPreferences(prefs)
                } label: {
                    HStack {
                        Text(density.rawValue)
                        if appState.displayPrefs.density == density { Image(systemName: "checkmark") }
                    }
                }
            }
        }

        Menu("Columns (\(appState.displayPrefs.columns.rawValue))") {
            ForEach(ColumnOverride.allCases) { col in
                Button {
                    var prefs = appState.displayPrefs
                    prefs.columns = col
                    appState.updateDisplayPreferences(prefs)
                } label: {
                    HStack {
                        Text(col.rawValue)
                        if appState.displayPrefs.columns == col { Image(systemName: "checkmark") }
                    }
                }
            }
        }

        Menu("Appearance (\(appState.displayPrefs.appearance.rawValue))") {
            ForEach(AppearanceMode.allCases) { mode in
                Button {
                    var prefs = appState.displayPrefs
                    prefs.appearance = mode
                    appState.updateDisplayPreferences(prefs)
                } label: {
                    HStack {
                        Text(mode.rawValue)
                        if appState.displayPrefs.appearance == mode { Image(systemName: "checkmark") }
                    }
                }
            }
        }

        Divider()

        Toggle("Stat Sparklines", isOn: Binding(
            get: { appState.displayPrefs.showStatSparklines },
            set: { newVal in
                var prefs = appState.displayPrefs
                prefs.showStatSparklines = newVal
                appState.updateDisplayPreferences(prefs)
            }
        ))

        if appState.hasCustomizedDashboardLayout(for: summary.uid, serverID: effectiveServerID) {
            Divider()
            Button(role: .destructive) {
                appState.resetDashboardLayout(for: summary.uid, serverID: effectiveServerID)
            } label: {
                Label("Reset Dashboard Layout", systemImage: "arrow.counterclockwise")
            }
        }
    }
}

#if os(iOS)
private struct DashboardTitleMenuModifier: ViewModifier {
    let dashboards: [DashboardSummary]
    let favorites: Set<String>
    let activeUID: String
    let onSelect: ((DashboardSummary) -> Void)?

    private var favoriteDashboards: [DashboardSummary] {
        dashboards.filter { favorites.contains($0.uid) }
    }

    private var otherDashboards: [DashboardSummary] {
        dashboards.filter { !favorites.contains($0.uid) }
    }

    func body(content: Content) -> some View {
        if dashboards.count > 1, let onSelect {
            content.toolbarTitleMenu {
                let favs = favoriteDashboards
                let others = otherDashboards
                if !favs.isEmpty {
                    Section("Favorites") {
                        ForEach(favs) { dash in
                            menuButton(for: dash, onSelect: onSelect)
                        }
                    }
                }
                if !others.isEmpty {
                    if !favs.isEmpty {
                        Section("All Dashboards") {
                            ForEach(others) { dash in
                                menuButton(for: dash, onSelect: onSelect)
                            }
                        }
                    } else {
                        ForEach(others) { dash in
                            menuButton(for: dash, onSelect: onSelect)
                        }
                    }
                }
            }
        } else {
            content
        }
    }

    private func menuButton(for dash: DashboardSummary, onSelect: @escaping (DashboardSummary) -> Void) -> some View {
        Button {
            onSelect(dash)
        } label: {
            HStack {
                Text(dash.title)
                if dash.uid == activeUID {
                    Image(systemName: "checkmark")
                }
            }
        }
    }
}

/// Horizontal dashboard pager for iPhone and iPad: swipes between dashboards in list order
/// (favorites first, then the rest) and offers a title-bar menu to jump straight to any dashboard.
/// Only the visible dashboard queries Grafana; recently visited dashboards stay cached in memory.
struct DashboardPagerView: View {
    let initialSummary: DashboardSummary
    @Environment(AppState.self) private var appState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var scrolledUID: String?
    /// Last settled UID, so selection haptics fire on real page turns and not on initial appear.
    @State private var settledUID: String?
    @State private var selectionFeedbackCount = 0

    init(initialSummary: DashboardSummary) {
        self.initialSummary = initialSummary
        _scrolledUID = State(initialValue: initialSummary.uid)
        _settledUID = State(initialValue: initialSummary.uid)
    }

    private var pages: [DashboardSummary] {
        let ordered = appState.orderedDashboards
        if !ordered.isEmpty {
            return ordered
        }
        return [initialSummary]
    }

    private var activeSummary: DashboardSummary {
        if let uid = scrolledUID, let match = pages.first(where: { $0.uid == uid }) {
            return match
        }
        if let uid = appState.activeDashboardUID, let match = pages.first(where: { $0.uid == uid }) {
            return match
        }
        return pages.first(where: { $0.uid == initialSummary.uid }) ?? pages.first ?? initialSummary
    }

    private var activeIndex: Int? {
        pages.firstIndex(where: { $0.uid == activeSummary.uid })
    }

    var body: some View {
        let currentPages = pages
        let currentActive = activeSummary
        let currentIndex = activeIndex

        ScrollView(.horizontal) {
            LazyHStack(spacing: 0) {
                ForEach(currentPages, id: \.uid) { dash in
                    DashboardDetailView(
                        summary: dash,
                        serverID: appState.activeServerID,
                        isActive: dash.uid == currentActive.uid,
                        showsNavigationChrome: false,
                        initialSnapshot: appState.cachedDashboard(for: dash.uid, serverID: appState.activeServerID),
                        initialConnectionRevision: appState.connectionRevision(for: appState.activeServerID)
                    )
                    .containerRelativeFrame(.horizontal)
                    .id(dash.uid)
                }
            }
            .scrollTargetLayout()
        }
        .scrollIndicators(.hidden)
        .scrollTargetBehavior(.paging)
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .scrollDisabled(currentPages.count <= 1)
        .scrollPosition(id: $scrolledUID)
        .id(appState.activeServerID)
        .background(Color.girafanaGroupedBackground)
        .modifier(
            DashboardNavigationChrome(
                summary: currentActive,
                serverID: appState.activeServerID,
                isLoading: false,
                onRefresh: {},
                titleMenuDashboards: currentPages,
                onSelectDashboard: selectDashboard(_:)
            )
        )
        .sensoryFeedback(.selection, trigger: selectionFeedbackCount)
        .accessibilityAction(named: "Previous Dashboard") {
            if let idx = currentIndex, idx > 0 {
                selectDashboard(currentPages[idx - 1])
            }
        }
        .accessibilityAction(named: "Next Dashboard") {
            if let idx = currentIndex, idx + 1 < currentPages.count {
                selectDashboard(currentPages[idx + 1])
            }
        }
        .onAppear {
            let targetUID = currentActive.uid
            if scrolledUID != targetUID {
                scrolledUID = targetUID
            }
            settledUID = targetUID
            if appState.activeDashboardUID != targetUID {
                appState.activeDashboardUID = targetUID
            }
            appState.setLastSelectedDashboardUID(targetUID)
        }
        .onChange(of: scrolledUID) { _, newUID in
            guard let uid = newUID, currentPages.contains(where: { $0.uid == uid }) else { return }
            let changed = settledUID != nil && settledUID != uid
            settledUID = uid
            if appState.activeDashboardUID != uid {
                appState.activeDashboardUID = uid
                appState.setLastSelectedDashboardUID(uid)
                if appState.isRotating {
                    appState.rotationSecondsRemaining = appState.rotationPrefs.interval.rawValue
                }
            }
            if changed {
                selectionFeedbackCount += 1
            }
        }
        .onChange(of: appState.activeDashboardUID) { _, newUID in
            guard let uid = newUID,
                  uid != scrolledUID,
                  pages.contains(where: { $0.uid == uid })
            else { return }
            jump(to: uid)
        }
        .onChange(of: appState.activeServerID) { _, _ in
            scrolledUID = nil
            settledUID = nil
        }
        .onChange(of: currentPages.map(\.uid)) { _, newUIDs in
            guard !newUIDs.isEmpty else { return }
            if let uid = scrolledUID, newUIDs.contains(uid) {
                return
            }
            let targetUID = activeSummary.uid
            settledUID = targetUID
            scrolledUID = targetUID
        }
    }

    private func selectDashboard(_ dash: DashboardSummary) {
        guard dash.uid != activeSummary.uid else { return }
        appState.activeDashboardUID = dash.uid
        appState.setLastSelectedDashboardUID(dash.uid)
        if appState.isRotating {
            appState.rotationSecondsRemaining = appState.rotationPrefs.interval.rawValue
        }
        jump(to: dash.uid)
    }

    private func jump(to targetUID: String) {
        let currentIndex = scrolledUID.flatMap { id in pages.firstIndex(where: { $0.uid == id }) }
        let targetIndex = pages.firstIndex(where: { $0.uid == targetUID })
        let isAdjacent: Bool = {
            guard let currentIndex, let targetIndex else { return false }
            return abs(targetIndex - currentIndex) == 1
        }()
        settledUID = targetUID
        if isAdjacent && !reduceMotion {
            withAnimation(.snappy(duration: 0.28)) {
                scrolledUID = targetUID
            }
        } else {
            scrolledUID = targetUID
        }
    }
}
#endif
