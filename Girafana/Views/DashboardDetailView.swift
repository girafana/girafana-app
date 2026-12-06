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

    @State private var refreshState: DashboardRefreshState
    @State private var loadedDashboardUID: String?
    @State private var loadedServerID: UUID?
    @State private var loadedConnectionRevision: Int?
    @State private var selectedLog: LogEntry?
    @State private var selectedTableRow: InspectedTableRow?
    @State private var containerWidth: CGFloat = 390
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
        _refreshState = State(initialValue: DashboardRefreshState(initialSnapshot: initialSnapshot))
        _loadedDashboardUID = State(initialValue: initialSnapshot?.dashboardUID)
        _loadedServerID = State(initialValue: initialSnapshot?.serverID)
        _loadedConnectionRevision = State(initialValue: initialSnapshot != nil ? (initialConnectionRevision ?? 0) : nil)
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

    private var resolvedLokiUID: String? {
        targetServer?.defaultLokiUID
            ?? (effectiveServerID == appState.activeServerID ? appState.lokiDatasources.first?.uid : nil)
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
        isStateAligned ? refreshState.document : fallbackSnapshot?.document
    }

    private var activePanelData: [Int: PanelRenderData] {
        isStateAligned ? refreshState.panelData : (fallbackSnapshot?.panelData ?? [:])
    }

    private var activeTimeRange: TimeRangePreset {
        if isStateAligned { return refreshState.timeRange }
        return dashboardLayout.timeRange ?? fallbackSnapshot?.timeRange ?? .h6
    }

    private var activeVariableValues: [String: String] {
        isStateAligned ? refreshState.variableValues : (fallbackSnapshot?.variableValues ?? [:])
    }

    private var activeDynamicVariableOptions: [String: [String]] {
        isStateAligned ? refreshState.dynamicVariableOptions : (fallbackSnapshot?.dynamicVariableOptions ?? [:])
    }

    private var activeLastUpdatedAt: Date? {
        isStateAligned ? refreshState.lastUpdatedAt : fallbackSnapshot?.updatedAt
    }

    private var activeLoadDurationMs: Int? {
        isStateAligned ? refreshState.loadDurationMs : fallbackSnapshot?.loadDurationMs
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

                if let errorMessage = refreshState.errorMessage, currentDoc == nil {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .girafanaCard(tint: .red)
                }

                if (refreshState.isLoading || !isStateAligned) && currentDoc == nil {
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
                isLoading: refreshState.isLoading,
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
        .onChange(of: resolvedLokiUID) { _, newUID in
            // Datasource discovery can finish after the dashboard is already open; once a Loki UID
            // arrives, populate any pending Loki template variable dropdowns immediately.
            guard isActive,
                  newUID != nil,
                  isStateAligned,
                  refreshState.needsVariableOptionsRestart,
                  variableOptionsTask == nil,
                  let doc = refreshState.document
            else { return }
            startVariableOptionsLookup(
                for: doc,
                authenticatedClient: nil,
                serverID: effectiveServerID,
                targetUID: summary.uid,
                expectedRevision: currentConnectionRevision
            )
        }
        .onChange(of: appState.refreshNonce) { _, _ in
            // An automatic refresh (the wallboard's timer, rotating through one dashboard) skips
            // while a load is still running or when a connection change is already triggering a
            // full document reload via `.task(id: loadTaskID)`. If the dashboard document itself
            // is past its TTL, run a full reload so schema edits are picked up on wallboards too.
            guard isActive, !refreshState.isLoading, isStateAligned else { return }
            let docAge = (refreshState.documentFetchedAt ?? refreshState.lastUpdatedAt)
                .map { Date().timeIntervalSince($0) } ?? .infinity
            if refreshState.document == nil || docAge >= Self.documentRefreshInterval {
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
        // Bump generations and clear loading flags immediately so any already-scheduled MainActor
        // callback is dropped and a retained pager page never stays stuck on "Updating".
        refreshState.cancelAllInFlight()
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
                    refreshState.selectTimeRange(preset)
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
                isRefreshing: isStateAligned && refreshState.isRefreshingInBackground,
                refreshFailed: isStateAligned && refreshState.backgroundRefreshFailed,
                errorDetail: isStateAligned ? refreshState.errorMessage : nil,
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
                                set: { newValue in
                                    guard newValue != (refreshState.variableValues[v.name] ?? "") else { return }
                                    refreshState.selectVariable(name: v.name, value: newValue)
                                }
                            ))
                            .textFieldStyle(.plain)
                            .font(.caption)
                            .girafanaCodeInput()
                            .frame(width: 120)
                            .onSubmit { triggerQueryAll() }
                            if !(currentVars[v.name] ?? "").isEmpty {
                                Button {
                                    refreshState.selectVariable(name: v.name, value: "")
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
                                    refreshState.selectVariable(name: v.name, value: allVal)
                                    triggerQueryAll()
                                }
                            }
                            ForEach(options, id: \.self) { opt in
                                Button(opt) {
                                    refreshState.selectVariable(name: v.name, value: opt)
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
        // Without an aligned document — OR while the visible snapshot is redacted and still needs
        // a live document fetch (e.g. stripped textbox default) — never run panel-only queries;
        // restart a full live document load instead so queries never run with a broadened filter.
        guard refreshState.canRunPanelOnlyQuery(isStateAligned: isStateAligned) else {
            Task { await runLoad(forceRefetch: true) }
            return
        }
        // A load still running (the first one, or pull to refresh) would query with the old
        // settings; it stops, like an earlier query does. Bumping ONLY `loadGeneration` keeps any
        // pending document-level Loki variable-options lookup alive across time-range changes.
        activeLoadTask?.cancel()
        activeLoadTask = nil
        activeQueryTask?.cancel()
        let gen = refreshState.beginQueryGeneration()
        let expectedRevision = currentConnectionRevision
        if refreshState.needsVariableOptionsRestart,
           variableOptionsTask == nil,
           resolvedLokiUID != nil,
           let doc = refreshState.document
        {
            startVariableOptionsLookup(
                for: doc,
                authenticatedClient: nil,
                serverID: effectiveServerID,
                targetUID: summary.uid,
                expectedRevision: expectedRevision
            )
        }
        activeQueryTask = Task {
            await queryAll(
                generation: gen,
                existingClient: nil,
                pendingDocument: nil,
                pendingVariables: nil,
                pendingDocumentFetchedAt: nil,
                pendingDocumentConnectionHash: nil,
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
        loadedDashboardUID = summary.uid
        loadedServerID = serverID
        loadedConnectionRevision = connectionRevision
        refreshState.applyCachedSnapshot(cached, savedTimeRange: savedTimeRange)
    }

    private nonisolated static func fetchDashboardPreparation(
        client: GrafanaClient,
        targetUID: String,
        existingVars: [String: String]
    ) async throws -> (
        document: DashboardDocument,
        variables: [String: String],
        lokiVars: [(String, String)],
        fetchedAt: Date
    ) {
        let doc = try await client.fetchDashboard(uid: targetUID)
        let nextVars = DashboardRefreshState.resolvedVariables(for: doc, preserving: existingVars)
        let lokiVars = (doc.templating?.list ?? []).compactMap { v -> (String, String)? in
            guard let label = v.lokiLabelName else { return nil }
            return (v.name, label)
        }
        return (doc, nextVars, lokiVars, Date())
    }

    nonisolated static func fetchVariableOptions(
        queryVars: [(String, String)],
        fetchLabelValues: @escaping @Sendable (String) async throws -> [String]
    ) async -> (options: [String: [String]], allSucceeded: Bool) {
        var collected: [String: [String]] = [:]
        var allSucceeded = true
        await withTaskGroup(of: (String, [String], Bool).self) { group in
            for (varName, label) in queryVars {
                group.addTask {
                    guard !Task.isCancelled else { return (varName, [], false) }
                    do {
                        let vals = try await fetchLabelValues(label)
                        return (varName, vals, true)
                    } catch {
                        return (varName, [], false)
                    }
                }
            }
            for await (varName, vals, succeeded) in group {
                if !succeeded {
                    allSucceeded = false
                }
                if !vals.isEmpty {
                    collected[varName] = vals
                }
            }
        }
        return (collected, allSucceeded)
    }

    private nonisolated static func fetchVariableOptions(
        client: GrafanaClient,
        lokiUID: String,
        queryVars: [(String, String)]
    ) async -> (options: [String: [String]], allSucceeded: Bool) {
        await fetchVariableOptions(queryVars: queryVars) { label in
            try await client.lokiLabelValues(datasourceUID: lokiUID, label: label, range: .h24)
        }
    }

    private func startVariableOptionsLookup(
        for targetDoc: DashboardDocument,
        authenticatedClient: AuthenticatedGrafanaClient?,
        serverID: UUID?,
        targetUID: String,
        expectedRevision: Int
    ) {
        let lokiVars = (targetDoc.templating?.list ?? []).compactMap { v -> (String, String)? in
            guard let label = v.lokiLabelName else { return nil }
            return (v.name, label)
        }
        variableOptionsTask?.cancel()
        variableOptionsTask = nil
        let optionsGen = refreshState.beginVariableOptionsGeneration()

        guard !lokiVars.isEmpty else {
            // Document genuinely has no Loki variables: mark options loaded and clear any stale ones.
            if let updatedSnapshot = refreshState.applyVariableOptionsResult(
                for: targetDoc,
                options: [:],
                complete: true,
                serverID: serverID,
                dashboardUID: targetUID
            ) {
                appState.cacheDashboard(
                    updatedSnapshot,
                    expectedRevision: expectedRevision,
                    expectedConnectionHash: authenticatedClient?.connectionHash
                )
            }
            return
        }

        let lokiUID = targetServer?.defaultLokiUID
            ?? (serverID == appState.activeServerID ? appState.lokiDatasources.first?.uid : nil)
        guard let lokiUID else {
            // Datasource discovery has not provided a Loki UID yet: leave `variableOptionsLoaded`
            // false so `.onChange(of: resolvedLokiUID)`, a later refresh, or reopening restarts it.
            refreshState.markVariableOptionsIncomplete(for: targetDoc)
            return
        }

        variableOptionsTask = Task {
            defer {
                if refreshState.shouldAcceptVariableOptions(generation: optionsGen) {
                    variableOptionsTask = nil
                }
            }
            let resolved: AuthenticatedGrafanaClient
            if let authenticatedClient {
                resolved = authenticatedClient
            } else {
                guard let fresh = try? await appState.makeClientWithHashAsync(for: serverID) else {
                    refreshState.markVariableOptionsIncomplete(for: targetDoc)
                    return
                }
                resolved = fresh
            }
            guard !Task.isCancelled,
                  refreshState.documentConnectionHash == nil || refreshState.documentConnectionHash == resolved.connectionHash
            else { return }
            var result = await Self.fetchVariableOptions(
                client: resolved.client,
                lokiUID: lokiUID,
                queryVars: lokiVars
            )
            guard !Task.isCancelled,
                  refreshState.shouldAcceptVariableOptions(generation: optionsGen),
                  currentConnectionRevision == expectedRevision,
                  refreshState.documentConnectionHash == nil || refreshState.documentConnectionHash == resolved.connectionHash
            else { return }
            if let updatedSnapshot = refreshState.applyVariableOptionsResult(
                for: targetDoc,
                options: result.options,
                complete: result.allSucceeded,
                serverID: serverID,
                dashboardUID: targetUID
            ) {
                appState.cacheDashboard(
                    updatedSnapshot,
                    expectedRevision: expectedRevision,
                    expectedConnectionHash: resolved.connectionHash
                )
            }

            // If any label endpoint timed out or errored, keep `variableOptionsLoaded = false` and
            // run one short automatic retry so an open dashboard recovers without user intervention.
            if !result.allSucceeded {
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled,
                      refreshState.shouldAcceptVariableOptions(generation: optionsGen),
                      currentConnectionRevision == expectedRevision,
                      refreshState.documentConnectionHash == nil || refreshState.documentConnectionHash == resolved.connectionHash
                else { return }
                result = await Self.fetchVariableOptions(
                    client: resolved.client,
                    lokiUID: lokiUID,
                    queryVars: lokiVars
                )
                guard !Task.isCancelled,
                      refreshState.shouldAcceptVariableOptions(generation: optionsGen),
                      currentConnectionRevision == expectedRevision,
                      refreshState.documentConnectionHash == nil || refreshState.documentConnectionHash == resolved.connectionHash
                else { return }
                if let updatedSnapshot = refreshState.applyVariableOptionsResult(
                    for: targetDoc,
                    options: result.options,
                    complete: result.allSucceeded,
                    serverID: serverID,
                    dashboardUID: targetUID
                ) {
                    appState.cacheDashboard(
                        updatedSnapshot,
                        expectedRevision: expectedRevision,
                        expectedConnectionHash: resolved.connectionHash
                    )
                }
            }
        }
    }

    private func loadDashboard(forceRefetch: Bool) async {
        activeQueryTask?.cancel()
        activeQueryTask = nil

        let gen = refreshState.beginQueryGeneration()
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
            variableOptionsTask?.cancel()
            variableOptionsTask = nil
            _ = refreshState.beginVariableOptionsGeneration()
            selectedLog = nil
            selectedTableRow = nil
            // L1 synchronous RAM hit (0 ms, active server only); otherwise verify credentials &
            // check L1/L2 FIFO encrypted disk cache asynchronously off `@MainActor`.
            let cached: CachedDashboardState?
            if let ramHit = appState.cachedDashboard(for: targetUID, serverID: currentServerID) {
                cached = ramHit
            } else {
                cached = await appState.loadCachedDashboard(for: targetUID, serverID: currentServerID)
                guard !Task.isCancelled,
                      refreshState.loadGeneration == gen,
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
                let decision = refreshState.evaluateFreshness(
                    savedTimeRange: savedTimeRange,
                    cachedTimeRange: cached.timeRange,
                    forceRefetch: forceRefetch,
                    isRotating: appState.isRotating,
                    cacheFreshnessInterval: Self.cacheFreshnessInterval,
                    documentRefreshInterval: Self.documentRefreshInterval
                )
                if decision.isFresh {
                    if refreshState.needsVariableOptionsRestart, let doc = refreshState.document, variableOptionsTask == nil {
                        startVariableOptionsLookup(
                            for: doc,
                            authenticatedClient: nil,
                            serverID: currentServerID,
                            targetUID: targetUID,
                            expectedRevision: expectedRevision
                        )
                    }
                    refreshState.finishLoading(generation: gen)
                    return
                }
                needsDocumentFetch = needsDocumentFetch || decision.needsDocumentFetch
                preserveUserVariables = decision.preserveUserVariables
            } else {
                loadedDashboardUID = targetUID
                loadedServerID = currentServerID
                loadedConnectionRevision = expectedRevision
                refreshState.resetForColdLoad(savedTimeRange: savedTimeRange)
                needsDocumentFetch = true
            }
        } else if !forceRefetch, refreshState.document != nil {
            let rangeChanged = refreshState.timeRange != savedTimeRange
            if rangeChanged {
                refreshState.selectTimeRange(savedTimeRange)
            }
            let decision = refreshState.evaluateFreshness(
                savedTimeRange: savedTimeRange,
                cachedTimeRange: rangeChanged ? nil : refreshState.timeRange,
                forceRefetch: forceRefetch,
                isRotating: appState.isRotating,
                cacheFreshnessInterval: Self.cacheFreshnessInterval,
                documentRefreshInterval: Self.documentRefreshInterval
            )
            if decision.isFresh {
                if refreshState.needsVariableOptionsRestart, let doc = refreshState.document, variableOptionsTask == nil {
                    startVariableOptionsLookup(
                        for: doc,
                        authenticatedClient: nil,
                        serverID: currentServerID,
                        targetUID: targetUID,
                        expectedRevision: expectedRevision
                    )
                }
                refreshState.finishLoading(generation: gen)
                return
            }
            needsDocumentFetch = needsDocumentFetch || decision.needsDocumentFetch
            preserveUserVariables = decision.preserveUserVariables
        } else {
            needsDocumentFetch = true
            preserveUserVariables = (refreshState.document != nil && refreshState.committedSnapshot?.needsRevalidation != true)
        }

        let hasVisibleCache = refreshState.hasVisibleCache
        refreshState.beginLoading(hasVisibleCache: hasVisibleCache)
        defer {
            refreshState.finishLoading(generation: gen)
        }
        do {
            let authenticated = try await appState.makeClientWithHashAsync(for: currentServerID)
            let client = authenticated.client
            let clientHash = authenticated.connectionHash
            guard !Task.isCancelled,
                  refreshState.loadGeneration == gen,
                  currentConnectionRevision == expectedRevision
            else { return }
            if let verifiedHash = appState.resolvedConnectionHash(for: currentServerID),
               verifiedHash != clientHash
            {
                if currentServerID == appState.activeServerID {
                    Task { await appState.refreshActiveServerConnectionHashIfNeeded() }
                } else if let currentServerID {
                    appState.reconcileInactiveServerConnectionHash(for: currentServerID, observedHash: clientHash)
                }
                return
            }
            if let currentServerID,
               currentServerID != appState.activeServerID,
               appState.resolvedConnectionHash(for: currentServerID) == nil
            {
                appState.reconcileInactiveServerConnectionHash(for: currentServerID, observedHash: clientHash)
                if currentConnectionRevision != expectedRevision {
                    return
                }
            }

            if refreshState.requiresFullReloadForIdentityMismatch(
                clientConnectionHash: clientHash,
                hasPendingDocument: needsDocumentFetch || refreshState.document == nil
            ) {
                refreshState.resetForColdLoad(savedTimeRange: savedTimeRange)
                refreshState.beginLoading(hasVisibleCache: false)
                needsDocumentFetch = true
                preserveUserVariables = false
            }

            var pendingDoc: DashboardDocument?
            var pendingVars: [String: String]?
            var pendingDocFetchedAt: Date?
            var pendingDocConnectionHash: String?

            if refreshState.document == nil || needsDocumentFetch {
                let existingVars = refreshState.preservedVariablesForDocumentFetch(
                    preserveAllWhenClean: preserveUserVariables
                )
                let fetched = try await Self.fetchDashboardPreparation(
                    client: client,
                    targetUID: targetUID,
                    existingVars: existingVars
                )
                guard !Task.isCancelled,
                      refreshState.loadGeneration == gen,
                      currentConnectionRevision == expectedRevision
                else { return }

                if refreshState.hasVisibleCache {
                    // Hold the refreshed document & variables until panel queries finish so
                    // on-screen state and cached snapshots never mix a new schema with old data.
                    pendingDoc = fetched.document
                    pendingVars = fetched.variables
                    pendingDocFetchedAt = fetched.fetchedAt
                    pendingDocConnectionHash = clientHash
                } else {
                    loadedDashboardUID = targetUID
                    loadedServerID = currentServerID
                    loadedConnectionRevision = expectedRevision
                    refreshState.applyColdDocument(
                        fetched.document,
                        variables: fetched.variables,
                        fetchedAt: fetched.fetchedAt,
                        connectionHash: clientHash,
                        preserveMatchingOptions: preserveUserVariables
                    )
                }

                // Populate Loki label picker options concurrently off the main thread under its
                // own document-scoped generation so time-range/panel refreshes don't discard it.
                startVariableOptionsLookup(
                    for: fetched.document,
                    authenticatedClient: authenticated,
                    serverID: currentServerID,
                    targetUID: targetUID,
                    expectedRevision: expectedRevision
                )
            } else if refreshState.needsVariableOptionsRestart,
                      let doc = refreshState.document,
                      variableOptionsTask == nil
            {
                startVariableOptionsLookup(
                    for: doc,
                    authenticatedClient: authenticated,
                    serverID: currentServerID,
                    targetUID: targetUID,
                    expectedRevision: expectedRevision
                )
            }
            guard !Task.isCancelled,
                  refreshState.loadGeneration == gen,
                  currentConnectionRevision == expectedRevision
            else { return }
            await queryAll(
                generation: gen,
                existingClient: authenticated,
                pendingDocument: pendingDoc,
                pendingVariables: pendingVars,
                pendingDocumentFetchedAt: pendingDocFetchedAt,
                pendingDocumentConnectionHash: pendingDocConnectionHash,
                expectedRevision: expectedRevision
            )
        } catch {
            guard !Task.isCancelled,
                  refreshState.loadGeneration == gen,
                  currentConnectionRevision == expectedRevision
            else { return }
            if refreshState.hasVisibleCache {
                // Keep showing the cached dashboard and flag it as stale instead of blanking out.
                refreshState.backgroundRefreshFailed = true
                refreshState.errorMessage = error.localizedDescription
            } else {
                refreshState.errorMessage = error.localizedDescription
            }
        }
    }

    private func queryAll(
        generation: Int,
        existingClient: AuthenticatedGrafanaClient?,
        pendingDocument: DashboardDocument?,
        pendingVariables: [String: String]?,
        pendingDocumentFetchedAt: Date?,
        pendingDocumentConnectionHash: String?,
        expectedRevision: Int
    ) async {
        guard let request = refreshState.makeQueryRequest(
            pendingDocument: pendingDocument,
            pendingVariables: pendingVariables,
            pendingDocumentFetchedAt: pendingDocumentFetchedAt,
            pendingDocumentConnectionHash: pendingDocumentConnectionHash
        ) else {
            return
        }
        let panels = Self.flattenPanels(request.inputs.document)
        guard !panels.isEmpty else {
            if !Task.isCancelled,
               refreshState.loadGeneration == generation,
               currentConnectionRevision == expectedRevision
            {
                let snapshot = refreshState.applyEmptyPanelsRefresh(
                    request: request,
                    serverID: effectiveServerID,
                    dashboardUID: summary.uid
                )
                if isStateAligned, currentConnectionRevision == expectedRevision {
                    appState.cacheDashboard(
                        snapshot,
                        expectedRevision: expectedRevision,
                        expectedConnectionHash: existingClient?.connectionHash
                    )
                }
                refreshState.finishLoading(generation: generation)
            }
            return
        }

        let hasVisibleCache = request.hadVisibleCache
        refreshState.beginLoading(hasVisibleCache: hasVisibleCache)
        defer {
            refreshState.finishLoading(generation: generation)
        }
        let started = Date()
        do {
            let authenticated: AuthenticatedGrafanaClient
            if let existingClient {
                authenticated = existingClient
            } else {
                authenticated = try await appState.makeClientWithHashAsync(for: effectiveServerID)
            }
            let client = authenticated.client
            let clientHash = authenticated.connectionHash
            guard !Task.isCancelled,
                  refreshState.loadGeneration == generation,
                  currentConnectionRevision == expectedRevision
            else { return }
            if let verifiedHash = appState.resolvedConnectionHash(for: effectiveServerID),
               verifiedHash != clientHash
            {
                if effectiveServerID == appState.activeServerID {
                    Task { await appState.refreshActiveServerConnectionHashIfNeeded() }
                } else if let targetServerID = effectiveServerID {
                    appState.reconcileInactiveServerConnectionHash(for: targetServerID, observedHash: clientHash)
                }
                return
            }
            if refreshState.requiresFullReloadForIdentityMismatch(
                clientConnectionHash: clientHash,
                hasPendingDocument: pendingDocument != nil
            ) {
                // Credentials/identity changed since the loaded document was fetched (for example,
                // an inactive pinned dashboard whose Keychain token or headers rotated via iCloud).
                // Never run panel queries with the old document or variables; do a clean full reload.
                if effectiveServerID == appState.activeServerID {
                    Task { await appState.refreshActiveServerConnectionHashIfNeeded() }
                } else if let targetServerID = effectiveServerID {
                    appState.reconcileInactiveServerConnectionHash(for: targetServerID, observedHash: clientHash)
                }
                if currentConnectionRevision == expectedRevision {
                    let savedTimeRange = appState.dashboardLayout(
                        for: summary.uid,
                        serverID: effectiveServerID
                    ).timeRange ?? refreshState.timeRange
                    refreshState.resetForColdLoad(savedTimeRange: savedTimeRange)
                    Task { await runLoad(forceRefetch: true) }
                }
                return
            }

            let results: [Int: PanelRenderData]
            if hasVisibleCache {
                // Cached panels are already rendered at 120fps: fetch and parse off `@MainActor`
                // on `GrafanaClient`'s actor with full structured cancellation propagation.
                results = await client.queryPanels(
                    panels,
                    timeRange: request.inputs.timeRange,
                    variables: request.inputs.variables,
                    onBatch: nil
                )
            } else {
                // Cold load: stream progressively with a background coalescer so panels appear
                // quickly without flooding `@MainActor` with back-to-back layout passes.
                let coalescer = PanelBatchCoalescer { merged in
                    await MainActor.run {
                        guard !Task.isCancelled,
                              refreshState.loadGeneration == generation,
                              currentConnectionRevision == expectedRevision
                        else { return }
                        var updated = refreshState.panelData
                        var changed = false
                        for (panelID, renderData) in merged where updated[panelID] != renderData {
                            updated[panelID] = renderData
                            changed = true
                        }
                        if changed {
                            refreshState.panelData = updated
                        }
                    }
                }
                results = await withTaskCancellationHandler {
                    await client.queryPanels(
                        panels,
                        timeRange: request.inputs.timeRange,
                        variables: request.inputs.variables
                    ) { batch in
                        await coalescer.enqueue(batch)
                    }
                } onCancel: {
                    Task { await coalescer.cancel() }
                }
                await coalescer.cancel()
            }

            guard !Task.isCancelled,
                  refreshState.loadGeneration == generation,
                  currentConnectionRevision == expectedRevision
            else { return }

            let durationMs = Int(Date().timeIntervalSince(started) * 1000)
            if let snapshot = refreshState.applyQueryResults(
                results,
                for: request,
                panels: panels,
                serverID: effectiveServerID,
                dashboardUID: summary.uid,
                durationMs: durationMs
            ), isStateAligned, currentConnectionRevision == expectedRevision {
                appState.cacheDashboard(
                    snapshot,
                    expectedRevision: expectedRevision,
                    expectedConnectionHash: clientHash
                )
            }
        } catch {
            guard !Task.isCancelled,
                  refreshState.loadGeneration == generation,
                  currentConnectionRevision == expectedRevision
            else { return }
            if hasVisibleCache {
                refreshState.backgroundRefreshFailed = true
            }
            refreshState.errorMessage = error.localizedDescription
        }
    }
}

/// Exact `(document, variables, timeRange)` inputs that produced a dashboard's rendered panel data.
struct DashboardQueryInputs: Equatable, Sendable {
    let document: DashboardDocument
    let variables: [String: String]
    let timeRange: TimeRangePreset
}

/// Captured inputs for a single in-flight panel query pass.
struct DashboardRefreshRequest: Equatable, Sendable {
    let inputs: DashboardQueryInputs
    let documentFetchedAt: Date?
    let documentConnectionHash: String?
    let hadVisibleCache: Bool
}

/// Authoritative refresh/picker state machine shared by `DashboardDetailView` and unit tests.
/// Tracks the exact `displayedInputs` that produced `panelData` separately from the live picker
/// selections (`variableValues`, `timeRange`) so partial failures after a picker change never mix
/// metrics from two variable or time-range selections.
struct DashboardRefreshState {
    var document: DashboardDocument?
    var panelData: [Int: PanelRenderData] = [:]
    var displayedInputs: DashboardQueryInputs?
    var timeRange: TimeRangePreset = .h6
    var variableValues: [String: String] = [:]
    /// Variable names explicitly edited by the user in this session (via textbox typing/clearing or
    /// dropdown selection) so a revalidation full document fetch preserves those edits without
    /// preserving untouched redacted cached values.
    var userEditedVariableNames: Set<String> = []
    var dynamicVariableOptions: [String: [String]] = [:]
    var stagedVariableOptions: (document: DashboardDocument, options: [String: [String]], complete: Bool)?
    var loadDurationMs: Int?
    var lastUpdatedAt: Date?
    var documentFetchedAt: Date?
    /// Effective credential+endpoint hash under which `document` was fetched.
    var documentConnectionHash: String?
    var committedSnapshot: CachedDashboardState?
    var isLoading = false
    var isRefreshingInBackground = false
    var loadGeneration = 0
    /// Independent generation for document-level Loki variable-options lookups so panel/time-range
    /// refreshes (`beginQueryGeneration`) never discard a pending dropdown-options fetch.
    var variableOptionsGeneration = 0
    /// True once Loki variable options have finished loading for `document` (or when `document` has
    /// no Loki variables). If `false`, reopening a fresh snapshot restarts the options lookup.
    var variableOptionsLoaded = true
    var backgroundRefreshFailed = false
    var errorMessage: String?

    struct FreshnessDecision: Equatable {
        let isFresh: Bool
        let needsDocumentFetch: Bool
        let preserveUserVariables: Bool
    }

    init(initialSnapshot: CachedDashboardState? = nil) {
        self.document = initialSnapshot?.document
        self.panelData = initialSnapshot?.panelData ?? [:]
        if let snap = initialSnapshot {
            self.displayedInputs = DashboardQueryInputs(
                document: snap.document,
                variables: snap.variableValues,
                timeRange: snap.timeRange
            )
            self.variableOptionsLoaded = snap.variableOptionsLoaded
        } else {
            self.displayedInputs = nil
            self.variableOptionsLoaded = true
        }
        self.timeRange = initialSnapshot?.timeRange ?? .h6
        self.variableValues = initialSnapshot?.variableValues ?? [:]
        self.dynamicVariableOptions = initialSnapshot?.dynamicVariableOptions ?? [:]
        self.loadDurationMs = initialSnapshot?.loadDurationMs
        self.lastUpdatedAt = initialSnapshot?.updatedAt
        self.documentFetchedAt = initialSnapshot?.documentFetchedAt
        self.documentConnectionHash = initialSnapshot?.connectionHash
        self.committedSnapshot = initialSnapshot
    }

    var hasVisibleCache: Bool {
        document != nil && !panelData.isEmpty && displayedInputs != nil
    }

    var needsVariableOptionsRestart: Bool {
        guard let doc = document else { return false }
        return !variableOptionsLoaded && !DashboardRefreshMerge.lokiLabelsByVariable(in: doc).isEmpty
    }

    /// True only when panel-only queries can safely run against `document` (aligned state AND
    /// not holding a disk-redacted snapshot that requires fetching the live document first).
    func canRunPanelOnlyQuery(isStateAligned: Bool) -> Bool {
        guard document != nil, isStateAligned else { return false }
        guard committedSnapshot?.needsRevalidation != true else { return false }
        return true
    }

    /// True when a panel-only query (without a freshly fetched pending document) would run under a
    /// different connection identity than the loaded `document` was fetched under.
    func requiresFullReloadForIdentityMismatch(
        clientConnectionHash: String,
        hasPendingDocument: Bool
    ) -> Bool {
        guard !hasPendingDocument else { return false }
        guard let loadedHash = documentConnectionHash else { return true }
        return loadedHash != clientConnectionHash
    }

    /// Returns the variables to preserve across a full document fetch:
    /// - While a disk-redacted snapshot (`needsRevalidation == true`) is showing, keeps ONLY the
    ///   variables the user explicitly changed during this session (`userEditedVariableNames`),
    ///   never keeping untouched redacted cached values.
    /// - Otherwise, keeps all current `variableValues` when `preserveAllWhenClean` is `true`.
    func preservedVariablesForDocumentFetch(preserveAllWhenClean: Bool) -> [String: String] {
        if committedSnapshot?.needsRevalidation == true {
            guard !userEditedVariableNames.isEmpty else { return [:] }
            var kept: [String: String] = [:]
            for name in userEditedVariableNames {
                if let value = variableValues[name] {
                    kept[name] = value
                }
            }
            return kept
        }
        guard preserveAllWhenClean else { return [:] }
        return variableValues
    }

    /// Computes initial variable values for a freshly fetched `DashboardDocument`, keeping any
    /// `existingVars` entries while filling unpreserved variables from the live document defaults.
    static func resolvedVariables(
        for document: DashboardDocument,
        preserving existingVars: [String: String]
    ) -> [String: String] {
        var nextVars: [String: String] = [:]
        for v in document.templating?.list ?? [] {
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
        return nextVars
    }

    /// Evaluates whether the currently displayed/cached snapshot is fresh enough to skip network
    /// revalidation. Redacted snapshots (`needsRevalidation == true`, e.g. stripped textbox defaults
    /// or Loki logs) always require fetching the live document first without preserving redacted
    /// empty textbox inputs.
    func evaluateFreshness(
        savedTimeRange: TimeRangePreset,
        cachedTimeRange: TimeRangePreset?,
        forceRefetch: Bool,
        isRotating: Bool,
        cacheFreshnessInterval: TimeInterval,
        documentRefreshInterval: TimeInterval,
        now: Date = Date()
    ) -> FreshnessDecision {
        let needsReval = committedSnapshot?.needsRevalidation == true
        let docAge = (documentFetchedAt ?? lastUpdatedAt).map { now.timeIntervalSince($0) } ?? .infinity
        let panelAge = lastUpdatedAt.map { now.timeIntervalSince($0) } ?? .infinity
        let rangeMatches = cachedTimeRange == savedTimeRange

        if !forceRefetch,
           !isRotating,
           !needsReval,
           rangeMatches,
           panelAge < cacheFreshnessInterval,
           docAge < documentRefreshInterval
        {
            return FreshnessDecision(isFresh: true, needsDocumentFetch: false, preserveUserVariables: true)
        }
        if needsReval {
            // Redacted snapshots stripped textbox defaults/values: refetch live document first so
            // queries run with the real dashboard defaults instead of a broadened empty filter.
            return FreshnessDecision(isFresh: false, needsDocumentFetch: true, preserveUserVariables: false)
        }
        if forceRefetch || docAge >= documentRefreshInterval {
            return FreshnessDecision(isFresh: false, needsDocumentFetch: true, preserveUserVariables: true)
        }
        return FreshnessDecision(isFresh: false, needsDocumentFetch: false, preserveUserVariables: true)
    }

    mutating func beginQueryGeneration() -> Int {
        loadGeneration += 1
        return loadGeneration
    }

    mutating func beginVariableOptionsGeneration() -> Int {
        variableOptionsGeneration += 1
        return variableOptionsGeneration
    }

    func shouldAcceptVariableOptions(generation: Int) -> Bool {
        variableOptionsGeneration == generation
    }

    mutating func beginLoading(hasVisibleCache: Bool) {
        isLoading = true
        isRefreshingInBackground = hasVisibleCache
        backgroundRefreshFailed = false
        if !hasVisibleCache {
            errorMessage = nil
        }
    }

    mutating func finishLoading(generation: Int) {
        guard loadGeneration == generation else { return }
        isLoading = false
        isRefreshingInBackground = false
    }

    mutating func cancelAllInFlight() {
        loadGeneration += 1
        variableOptionsGeneration += 1
        isLoading = false
        isRefreshingInBackground = false
    }

    mutating func applyCachedSnapshot(_ cached: CachedDashboardState, savedTimeRange: TimeRangePreset) {
        document = cached.document
        panelData = cached.panelData
        displayedInputs = DashboardQueryInputs(
            document: cached.document,
            variables: cached.variableValues,
            timeRange: cached.timeRange
        )
        variableValues = cached.variableValues
        userEditedVariableNames.removeAll()
        dynamicVariableOptions = cached.dynamicVariableOptions
        stagedVariableOptions = nil
        loadDurationMs = cached.loadDurationMs
        lastUpdatedAt = cached.updatedAt
        documentFetchedAt = cached.documentFetchedAt
        documentConnectionHash = cached.connectionHash
        committedSnapshot = cached
        variableOptionsLoaded = cached.variableOptionsLoaded
        timeRange = savedTimeRange
        errorMessage = nil
        backgroundRefreshFailed = false
    }

    mutating func resetForColdLoad(savedTimeRange: TimeRangePreset) {
        document = nil
        panelData = [:]
        displayedInputs = nil
        variableValues = [:]
        userEditedVariableNames.removeAll()
        dynamicVariableOptions = [:]
        stagedVariableOptions = nil
        loadDurationMs = nil
        lastUpdatedAt = nil
        documentFetchedAt = nil
        documentConnectionHash = nil
        committedSnapshot = nil
        variableOptionsLoaded = false
        timeRange = savedTimeRange
        backgroundRefreshFailed = false
        errorMessage = nil
    }

    mutating func applyColdDocument(
        _ newDocument: DashboardDocument,
        variables: [String: String],
        fetchedAt: Date,
        connectionHash: String? = nil,
        preserveMatchingOptions: Bool
    ) {
        let previousDoc = document
        if document != newDocument {
            document = newDocument
        }
        documentFetchedAt = fetchedAt
        documentConnectionHash = connectionHash
        if variableValues != variables {
            variableValues = variables
        }
        variableOptionsLoaded = DashboardRefreshMerge.lokiLabelsByVariable(in: newDocument).isEmpty
        if preserveMatchingOptions {
            dynamicVariableOptions = DashboardRefreshMerge.reconciledDynamicVariableOptions(
                previousDocument: previousDoc,
                newDocument: newDocument,
                previousOptions: dynamicVariableOptions,
                stagedOptions: nil
            )
        } else if !dynamicVariableOptions.isEmpty {
            dynamicVariableOptions = [:]
        }
    }

    mutating func selectVariable(name: String, value: String) {
        variableValues[name] = value
        userEditedVariableNames.insert(name)
    }

    mutating func selectTimeRange(_ preset: TimeRangePreset) {
        timeRange = preset
    }

    func makeQueryRequest(
        pendingDocument: DashboardDocument?,
        pendingVariables: [String: String]?,
        pendingDocumentFetchedAt: Date?,
        pendingDocumentConnectionHash: String? = nil
    ) -> DashboardRefreshRequest? {
        guard let requestDoc = pendingDocument ?? document else { return nil }
        let requestVars = pendingVariables ?? variableValues
        let requestTimeRange = timeRange
        return DashboardRefreshRequest(
            inputs: DashboardQueryInputs(
                document: requestDoc,
                variables: requestVars,
                timeRange: requestTimeRange
            ),
            documentFetchedAt: pendingDocumentFetchedAt ?? documentFetchedAt,
            documentConnectionHash: pendingDocumentConnectionHash ?? documentConnectionHash,
            hadVisibleCache: hasVisibleCache
        )
    }

    mutating func markVariableOptionsIncomplete(for targetDoc: DashboardDocument) {
        guard !DashboardRefreshMerge.lokiLabelsByVariable(in: targetDoc).isEmpty else { return }
        if document == targetDoc {
            variableOptionsLoaded = false
            if committedSnapshot?.document == targetDoc {
                committedSnapshot?.variableOptionsLoaded = false
            }
        } else if stagedVariableOptions?.document == targetDoc {
            stagedVariableOptions = nil
        }
    }

    @discardableResult
    mutating func applyVariableOptionsResult(
        for targetDoc: DashboardDocument,
        options: [String: [String]],
        complete: Bool = true,
        serverID: UUID?,
        dashboardUID: String
    ) -> CachedDashboardState? {
        let cleaned = DashboardRefreshMerge.reconciledDynamicVariableOptions(
            previousDocument: nil,
            newDocument: targetDoc,
            previousOptions: [:],
            stagedOptions: options
        )
        if document == targetDoc {
            if complete {
                variableOptionsLoaded = true
                if dynamicVariableOptions != cleaned {
                    dynamicVariableOptions = cleaned
                }
            } else {
                variableOptionsLoaded = false
                if !cleaned.isEmpty {
                    var merged = dynamicVariableOptions
                    for (name, vals) in cleaned {
                        merged[name] = vals
                    }
                    if dynamicVariableOptions != merged {
                        dynamicVariableOptions = merged
                    }
                }
            }
            if var committed = committedSnapshot,
               committed.serverID == serverID,
               committed.dashboardUID == dashboardUID,
               committed.document == targetDoc
            {
                let changed = committed.dynamicVariableOptions != dynamicVariableOptions
                    || committed.variableOptionsLoaded != variableOptionsLoaded
                committed.dynamicVariableOptions = dynamicVariableOptions
                committed.variableOptionsLoaded = variableOptionsLoaded
                committedSnapshot = committed
                return (complete || changed) ? committed : nil
            }
            return nil
        } else {
            stagedVariableOptions = (document: targetDoc, options: cleaned, complete: complete)
            return nil
        }
    }

    @discardableResult
    mutating func applyEmptyPanelsRefresh(
        request: DashboardRefreshRequest,
        serverID: UUID?,
        dashboardUID: String,
        now: Date = Date()
    ) -> CachedDashboardState {
        let previousDoc = document
        let matchingStaged = (stagedVariableOptions?.document == request.inputs.document)
            ? stagedVariableOptions
            : nil
        let hasLokiVars = !DashboardRefreshMerge.lokiLabelsByVariable(in: request.inputs.document).isEmpty
        if !hasLokiVars || matchingStaged?.complete == true {
            variableOptionsLoaded = true
        } else if matchingStaged != nil || previousDoc != request.inputs.document {
            variableOptionsLoaded = false
        }
        if let staged = matchingStaged, !staged.complete {
            var base = DashboardRefreshMerge.reconciledDynamicVariableOptions(
                previousDocument: previousDoc,
                newDocument: request.inputs.document,
                previousOptions: dynamicVariableOptions,
                stagedOptions: nil
            )
            for (name, vals) in staged.options {
                base[name] = vals
            }
            dynamicVariableOptions = base
        } else {
            dynamicVariableOptions = DashboardRefreshMerge.reconciledDynamicVariableOptions(
                previousDocument: previousDoc,
                newDocument: request.inputs.document,
                previousOptions: dynamicVariableOptions,
                stagedOptions: matchingStaged?.options
            )
        }
        if matchingStaged != nil {
            stagedVariableOptions = nil
        }
        document = request.inputs.document
        variableValues = request.inputs.variables
        userEditedVariableNames.removeAll()
        timeRange = request.inputs.timeRange
        panelData = [:]
        displayedInputs = request.inputs
        documentFetchedAt = request.documentFetchedAt ?? now
        documentConnectionHash = request.documentConnectionHash
        lastUpdatedAt = now
        backgroundRefreshFailed = false
        errorMessage = nil

        let snapshot = CachedDashboardState(
            serverID: serverID,
            dashboardUID: dashboardUID,
            document: request.inputs.document,
            panelData: [:],
            variableValues: request.inputs.variables,
            dynamicVariableOptions: dynamicVariableOptions,
            timeRange: request.inputs.timeRange,
            loadDurationMs: loadDurationMs,
            updatedAt: now,
            documentFetchedAt: documentFetchedAt ?? now,
            connectionHash: documentConnectionHash,
            variableOptionsLoaded: variableOptionsLoaded
        )
        committedSnapshot = snapshot
        return snapshot
    }

    @discardableResult
    mutating func applyQueryResults(
        _ results: [Int: PanelRenderData],
        for request: DashboardRefreshRequest,
        panels: [GrafanaPanel],
        serverID: UUID?,
        dashboardUID: String,
        durationMs: Int,
        now: Date = Date()
    ) -> CachedDashboardState? {
        let queryableIDs = DashboardRefreshMerge.queryablePanelIDs(in: panels)

        if request.hadVisibleCache {
            let inputsChanged = (displayedInputs != request.inputs)
            let outcome = DashboardRefreshMerge.merge(
                existing: panelData,
                incoming: results,
                queryableIDs: queryableIDs,
                inputsChanged: inputsChanged
            )

            if outcome.failed {
                backgroundRefreshFailed = true
                errorMessage = outcome.firstError
                if outcome.shouldCommit, panelData != outcome.merged {
                    panelData = outcome.merged
                    if let disp = displayedInputs, let previousUpdatedAt = lastUpdatedAt {
                        let snapshot = CachedDashboardState(
                            serverID: serverID,
                            dashboardUID: dashboardUID,
                            document: disp.document,
                            panelData: outcome.merged,
                            variableValues: disp.variables,
                            dynamicVariableOptions: dynamicVariableOptions,
                            timeRange: disp.timeRange,
                            loadDurationMs: loadDurationMs,
                            updatedAt: previousUpdatedAt,
                            documentFetchedAt: documentFetchedAt ?? previousUpdatedAt,
                            connectionHash: documentConnectionHash,
                            needsRevalidation: committedSnapshot?.needsRevalidation ?? false,
                            variableOptionsLoaded: variableOptionsLoaded
                        )
                        committedSnapshot = snapshot
                        return snapshot
                    }
                }
                return nil
            } else {
                let previousDoc = document
                let matchingStaged = (stagedVariableOptions?.document == request.inputs.document)
                    ? stagedVariableOptions
                    : nil
                let hasLokiVars = !DashboardRefreshMerge.lokiLabelsByVariable(in: request.inputs.document).isEmpty
                if !hasLokiVars || matchingStaged?.complete == true {
                    variableOptionsLoaded = true
                } else if matchingStaged != nil || previousDoc != request.inputs.document {
                    variableOptionsLoaded = false
                }
                let nextOptions: [String: [String]]
                if let staged = matchingStaged, !staged.complete {
                    var base = DashboardRefreshMerge.reconciledDynamicVariableOptions(
                        previousDocument: previousDoc,
                        newDocument: request.inputs.document,
                        previousOptions: dynamicVariableOptions,
                        stagedOptions: nil
                    )
                    for (name, vals) in staged.options {
                        base[name] = vals
                    }
                    nextOptions = base
                } else {
                    nextOptions = DashboardRefreshMerge.reconciledDynamicVariableOptions(
                        previousDocument: previousDoc,
                        newDocument: request.inputs.document,
                        previousOptions: dynamicVariableOptions,
                        stagedOptions: matchingStaged?.options
                    )
                }
                if dynamicVariableOptions != nextOptions {
                    dynamicVariableOptions = nextOptions
                }
                if matchingStaged != nil {
                    stagedVariableOptions = nil
                }
                if document != request.inputs.document {
                    document = request.inputs.document
                }
                if variableValues != request.inputs.variables {
                    variableValues = request.inputs.variables
                }
                userEditedVariableNames.removeAll()
                if timeRange != request.inputs.timeRange {
                    timeRange = request.inputs.timeRange
                }
                if let fetchedAt = request.documentFetchedAt {
                    documentFetchedAt = fetchedAt
                }
                documentConnectionHash = request.documentConnectionHash
                if panelData != outcome.merged {
                    panelData = outcome.merged
                }
                displayedInputs = request.inputs
                loadDurationMs = durationMs
                lastUpdatedAt = now
                backgroundRefreshFailed = false
                errorMessage = nil

                let snapshot = CachedDashboardState(
                    serverID: serverID,
                    dashboardUID: dashboardUID,
                    document: request.inputs.document,
                    panelData: outcome.merged,
                    variableValues: request.inputs.variables,
                    dynamicVariableOptions: dynamicVariableOptions,
                    timeRange: request.inputs.timeRange,
                    loadDurationMs: durationMs,
                    updatedAt: now,
                    documentFetchedAt: documentFetchedAt ?? now,
                    connectionHash: documentConnectionHash,
                    variableOptionsLoaded: variableOptionsLoaded
                )
                committedSnapshot = snapshot
                return snapshot
            }
        } else {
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
                backgroundRefreshFailed = true
                errorMessage = firstError
                return nil
            } else {
                let hasLokiVars = !DashboardRefreshMerge.lokiLabelsByVariable(in: request.inputs.document).isEmpty
                if let staged = stagedVariableOptions, staged.document == request.inputs.document {
                    dynamicVariableOptions = staged.options
                    stagedVariableOptions = nil
                    variableOptionsLoaded = !hasLokiVars || staged.complete
                } else if !hasLokiVars {
                    variableOptionsLoaded = true
                }
                document = request.inputs.document
                variableValues = request.inputs.variables
                userEditedVariableNames.removeAll()
                timeRange = request.inputs.timeRange
                displayedInputs = request.inputs
                documentConnectionHash = request.documentConnectionHash
                lastUpdatedAt = now
                backgroundRefreshFailed = (firstError != nil)
                errorMessage = firstError

                let snapshot = CachedDashboardState(
                    serverID: serverID,
                    dashboardUID: dashboardUID,
                    document: request.inputs.document,
                    panelData: results,
                    variableValues: request.inputs.variables,
                    dynamicVariableOptions: dynamicVariableOptions,
                    timeRange: request.inputs.timeRange,
                    loadDurationMs: durationMs,
                    updatedAt: now,
                    documentFetchedAt: documentFetchedAt ?? now,
                    connectionHash: documentConnectionHash,
                    variableOptionsLoaded: variableOptionsLoaded
                )
                committedSnapshot = snapshot
                return snapshot
            }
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
    static func lokiLabelsByVariable(in document: DashboardDocument) -> [String: String] {
        var map: [String: String] = [:]
        for v in document.templating?.list ?? [] {
            if let label = v.lokiLabelName {
                map[v.name] = label
            }
        }
        return map
    }

    /// Reconciles dynamic Loki variable dropdown options when a document commits.
    /// - If `stagedOptions` is non-nil (lookup for `newDocument` already completed, even if empty),
    ///   uses only those results so failed/empty lookups clear stale options.
    /// - Otherwise (lookup still in flight), preserves only options whose variable still exists
    ///   with the exact same Loki label query, dropping removed or changed-label variables.
    static func reconciledDynamicVariableOptions(
        previousDocument: DashboardDocument?,
        newDocument: DashboardDocument,
        previousOptions: [String: [String]],
        stagedOptions: [String: [String]]?
    ) -> [String: [String]] {
        let newLabels = lokiLabelsByVariable(in: newDocument)
        if let stagedOptions {
            return stagedOptions.filter { key, vals in
                newLabels[key] != nil && !vals.isEmpty
            }
        }
        let oldLabels = previousDocument.map(lokiLabelsByVariable(in:)) ?? [:]
        var kept: [String: [String]] = [:]
        for (varName, newLabel) in newLabels {
            if oldLabels[varName] == newLabel, let existing = previousOptions[varName], !existing.isEmpty {
                kept[varName] = existing
            }
        }
        return kept
    }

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
actor PanelBatchCoalescer {
    private var pending: [Int: PanelRenderData] = [:]
    private var flushTask: Task<Void, Never>?
    private var hasDeliveredInitial = false
    private var isCancelled = false
    private let waitForFlush: @Sendable () async -> Void
    private let deliver: @Sendable ([Int: PanelRenderData]) async -> Void

    init(
        waitForFlush: @escaping @Sendable () async -> Void = {
            try? await Task.sleep(for: .milliseconds(90))
        },
        deliver: @escaping @Sendable ([Int: PanelRenderData]) async -> Void
    ) {
        self.waitForFlush = waitForFlush
        self.deliver = deliver
    }

    func enqueue(_ batch: [Int: PanelRenderData]) async {
        guard !isCancelled, !Task.isCancelled else { return }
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
        let wait = waitForFlush
        flushTask = Task {
            await wait()
            guard !Task.isCancelled else { return }
            await self.flush()
        }
    }

    private func flush() async {
        flushTask = nil
        guard !isCancelled, !Task.isCancelled, !pending.isEmpty else { return }
        let batch = pending
        pending.removeAll(keepingCapacity: true)
        await deliver(batch)
    }

    func cancel() {
        isCancelled = true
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
