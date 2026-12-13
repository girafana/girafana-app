import SwiftUI

struct LogsExplorerView: View {
    @Environment(AppState.self) private var appState
    @Environment(PurchaseManager.self) private var purchases
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    /// Log stream and inspector side by side when the screen is wide enough for both at their
    /// minimum widths (360 + divider + 220); otherwise the list, with the detail as a sheet.
    private var isWideLayout: Bool {
        #if os(macOS)
        return true
        #else
        return horizontalSizeClass == .regular && (rootWidth == 0 || rootWidth >= 590)
        #endif
    }

    @SceneStorage("logs.datasource") private var selectedDatasourceUID: String = ""
    @State private var rootWidth: CGFloat = 0
    // The filters belong to the window, so they survive an iPad window switching between the
    // sidebar and the tab bar (which rebuilds this screen).
    @SceneStorage("logs.level") private var selectedLevel: String = "All"
    @SceneStorage("logs.instance") private var selectedInstance: String = "All"
    @SceneStorage("logs.unit") private var selectedUnit: String = "All"
    @SceneStorage("logs.hideSSH") private var hideSSH: Bool = false
    @SceneStorage("logs.search") private var searchText: String = ""
    @SceneStorage("logs.timeRange") private var timeRange: TimeRangePreset = .h1
    /// The server the saved source and filters belong to. Another server can become active while
    /// this screen is not shown (a switch from Dashboards), so it is checked again on appear.
    @SceneStorage("logs.server") private var filtersServerID: String = ""

    private var isLive: Bool {
        appState.localLayout.logsLiveTailEnabled && appState.canUseLiveTail(isPro: purchases.isPro)
    }

    private var liveTailTaskID: String {
        "\(isLive)-\(appState.activeServerID?.uuidString ?? "none")"
    }

    @State private var levels: [String] = ["error", "warning", "info", "crit"]
    @State private var instances: [String] = []
    @State private var units: [String] = []
    @State private var entries: [LogEntry] = []
    @State private var isLoading = false
    @State private var queryMs: Int?
    @State private var errorMessage: String?
    @State private var inspectedEntry: LogEntry?
    @State private var splitSelectedEntry: LogEntry?
    @State private var copiedSplit = false
    @State private var copiedQuery = false
    @State private var liveInspectorWidth: CGFloat?
    @State private var paneWidth: CGFloat = 0
    @State private var fetchGeneration = 0
    /// The query + range that produced `entries`, to tell "this query is now empty" from "a new query is empty".
    @State private var entriesQueryKey = ""
    @State private var fetchTask: Task<Void, Never>?
    @State private var labelsTask: Task<Void, Never>?

    private var effectiveInspectorWidth: CGFloat {
        let saved = liveInspectorWidth ?? CGFloat(appState.localLayout.logsInspectorWidth ?? LocalLayoutPreferences.defaultLogsInspectorWidth)
        // In a narrow window the log stream keeps at least 360 pt and the inspector gives way,
        // down to 220 pt; the saved width comes back once the window is wide enough again.
        guard paneWidth > 0 else { return saved }
        return min(saved, max(220, paneWidth - 360 - Self.dividerWidth))
    }

    private static let dividerWidth: CGFloat = 9

    /// The widths the divider can set in this window: the saved range, capped so the stream keeps
    /// its 360 pt. When the window leaves no room, the range is a single width and nothing moves.
    private var inspectorWidthRange: ClosedRange<CGFloat> {
        let saved = CGFloat(LocalLayoutPreferences.logsInspectorWidthRange.lowerBound)...CGFloat(LocalLayoutPreferences.logsInspectorWidthRange.upperBound)
        guard paneWidth > 0 else { return saved }
        let upper = min(saved.upperBound, max(220, paneWidth - 360 - Self.dividerWidth))
        return min(saved.lowerBound, upper)...upper
    }

    /// The saved source, else the server's default, else its first Loki source; each only while
    /// the server's latest list of sources still has it. Before the list has loaded, the saved and
    /// default ones are trusted; once it has loaded without any Loki source, there is none.
    private var activeDatasourceUID: String? {
        let loki = appState.lokiDatasources
        let listLoaded = !appState.datasources.isEmpty
        func usable(_ uid: String) -> Bool {
            !listLoaded || loki.contains(where: { $0.uid == uid })
        }
        if !selectedDatasourceUID.isEmpty, usable(selectedDatasourceUID) {
            return selectedDatasourceUID
        }
        if let defaultUID = appState.config?.defaultLokiUID, usable(defaultUID) {
            return defaultUID
        }
        return loki.first?.uid
    }

    /// How to get going without a Loki source: pull to refresh on iOS, the Refresh button on Mac.
    private static var noSourceHint: String {
        #if os(macOS)
        "Add a Loki datasource in Grafana and refresh from the toolbar."
        #else
        "Add a Loki datasource in Grafana and pull to refresh."
        #endif
    }

    /// Pull to refresh on iOS and the Refresh button on Mac: without a Loki source, look for one
    /// again first (one may have been added), then query.
    private func refreshLogs() async {
        if activeDatasourceUID == nil {
            await appState.refreshAll()
        }
        await fetchLogs()
    }

    private var activeDatasourceName: String {
        guard let uid = activeDatasourceUID else { return "Source" }
        return appState.lokiDatasources.first(where: { $0.uid == uid })?.name ?? "Source"
    }

    private var hasActiveFilters: Bool {
        selectedLevel != "All" || selectedInstance != "All" || selectedUnit != "All" || hideSSH || !searchText.isEmpty
    }

    private var activeLevelTint: Color {
        switch selectedLevel.lowercased() {
        case "error", "err", "crit", "critical", "fatal", "emerg", "alert", "panic":
            return SemanticColor.red.swiftUIColor
        case "warn", "warning":
            return SemanticColor.orange.swiftUIColor
        default:
            return .accentColor
        }
    }

    var body: some View {
        NavigationStack {
            // The list stays in place in every state, with loading, empty and error shown over it,
            // so the navigation bar always tracks the same scroll view and its large title.
            Group {
                if isWideLayout {
                    // Dual-pane stream + live JSON inspector on iPad, unfolded iPhone Duo, and macOS
                    HStack(spacing: 0) {
                        logList(isSplit: true)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        // No rows, no inspector: the state over the list gets the whole width.
                        if !entries.isEmpty {
                            GirafanaSplitDivider(
                                currentWidth: effectiveInspectorWidth,
                                range: inspectorWidthRange,
                                isTrailingPane: true,
                                accessibilityName: String(localized: "Inspector Width"),
                                onLiveWidthChange: { liveInspectorWidth = $0 },
                                onCommitWidth: { appState.setLogsInspectorWidth(Double($0)) },
                                onResetWidth: { appState.setLogsInspectorWidth(nil) }
                            )
                            inlineInspectorPane
                                .frame(width: effectiveInspectorWidth)
                                .frame(maxHeight: .infinity)
                                .background(Color.girafanaGroupedBackground)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { paneWidth = $0 }
                } else {
                    logList(isSplit: false)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .overlay { statusOverlay }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { rootWidth = $0 }
            // The filters sit in the list's top safe area, not above it in a VStack, so the
            // navigation bar tracks the list and the large title collapses as it scrolls.
            .safeAreaInset(edge: .top, spacing: 0) {
                VStack(spacing: 0) {
                    filterHeader
                    statusStrip
                    // Above the last good rows; with none, the error fills the screen instead.
                    if let errorMessage, !entries.isEmpty {
                        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(.red)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(GirafanaSpacing.cardPadding)
                            .girafanaCard(tint: .red)
                            .girafanaPageMargins()
                            .padding(.bottom, GirafanaSpacing.s)
                    }
                }
                // Not into the safe area: that would paint over the large title.
                .background(Color.girafanaGroupedBackground, ignoresSafeAreaEdges: [])
            }
            .background(Color.girafanaGroupedBackground)
            .girafanaTabRoot("Logs")
            .searchable(text: $searchText, prompt: "Regex filter (e.g. P0001|rpc_error)")
            .onSubmit(of: .search) {
                triggerFetchLogs()
            }
            .onChange(of: searchText) { oldVal, newVal in
                if !oldVal.isEmpty && newVal.isEmpty {
                    triggerFetchLogs()
                }
            }
            .onChange(of: appState.refreshNonce) { _, _ in
                triggerFetchLogs()
            }
            .onChange(of: appState.activeServerID) { _, _ in
                fetchTask?.cancel()
                labelsTask?.cancel()
                adoptActiveServer()
                queryMs = nil
                entries = []
                instances = []
                units = []
                splitSelectedEntry = nil
                inspectedEntry = nil
                errorMessage = nil
                triggerLoadLabels()
                triggerFetchLogs()
            }
            .onChange(of: appState.datasources) { _, newSources in
                if !newSources.isEmpty && entries.isEmpty && !isLoading {
                    triggerLoadLabels()
                    triggerFetchLogs()
                }
            }
            .toolbar {
                ToolbarItem(placement: .girafanaTrailing) {
                    Button {
                        if isLive || appState.canUseLiveTail(isPro: purchases.isPro) {
                            appState.setLogsLiveTailEnabled(!isLive)
                        } else {
                            appState.presentPaywall(for: .liveTailLogs)
                        }
                    } label: {
                        HStack(spacing: GirafanaSpacing.xs) {
                            Circle()
                                .fill(isLive ? SemanticColor.green.swiftUIColor : Color.secondary.opacity(0.45))
                                .frame(width: 8, height: 8)
                            Text("Live")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(isLive ? SemanticColor.green.swiftUIColor : .primary)
                                .lineLimit(1)
                                .fixedSize()
                            if !isLive && !appState.canUseLiveTail(isPro: purchases.isPro) {
                                Text("PRO")
                                    .font(.caption2.weight(.bold))
                                    .lineLimit(1)
                                    .fixedSize()
                                    .girafanaPillPadding(.small)
                                    .background(Color.accentColor.opacity(0.18), in: Capsule())
                                    // Primary text: accent text on its own light tint is under 4.5:1.
                                    .foregroundStyle(Color.primary)
                            }
                        }
                        .padding(.horizontal, GirafanaSpacing.xxs)
                        .fixedSize()
                    }
                    .accessibilityLabel("Live Tail")
                    .accessibilityValue(isLive ? "On" : "Off")
                }
                #if os(macOS)
                if #available(macOS 26.0, *) {
                    ToolbarSpacer(.fixed, placement: .girafanaTrailing)
                }
                ToolbarItem(placement: .girafanaTrailing) {
                    GirafanaRefreshButton(isLoading: isLoading, help: "Refresh logs") {
                        if activeDatasourceUID == nil {
                            Task { await refreshLogs() }
                        } else {
                            triggerFetchLogs()
                        }
                    }
                }
                #endif
            }
            .task {
                adoptActiveServer()
                if appState.datasources.isEmpty {
                    await appState.refreshAll()
                }
                triggerLoadLabels()
                await fetchLogs()
            }
            .onDisappear {
                fetchTask?.cancel()
                fetchTask = nil
                labelsTask?.cancel()
                labelsTask = nil
            }
            .task(id: liveTailTaskID) {
                guard isLive else { return }
                while !Task.isCancelled && isLive {
                    try? await Task.sleep(for: .seconds(3))
                    if !Task.isCancelled && isLive {
                        await fetchLogs()
                    }
                }
            }
            .sheet(item: $inspectedEntry) { entry in
                LogDetailSheet(entry: entry)
            }
        }
    }

    private func open(_ entry: LogEntry, isSplit: Bool) {
        if isSplit {
            splitSelectedEntry = entry
            copiedSplit = false
        } else {
            inspectedEntry = entry
        }
    }

    /// On iOS the rows sit on the screen's grey, one surface with the filter bar; Mac keeps
    /// the list's own background.
    private static var rowBackground: Color? {
        #if os(iOS)
        Color.clear
        #else
        nil
        #endif
    }

    @ViewBuilder
    private func logList(isSplit: Bool) -> some View {
        let metrics = DisplayMetrics(isWide: isWideLayout, prefs: appState.displayPrefs, dynamicTypeSize: dynamicTypeSize)
        List(entries) { entry in
            let isSelected = isSplit && effectiveSplitEntry?.id == entry.id
            LogRowView(entry: entry, fontSize: metrics.logFontSize)
                .contentShape(Rectangle())
                .listRowBackground(isSelected ? Color.accentColor.opacity(0.12) : Self.rowBackground)
                .onTapGesture { open(entry, isSplit: isSplit) }
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
                .accessibilityAction { open(entry, isSplit: isSplit) }
        }
        .listStyle(.plain)
        #if os(iOS)
        // One surface with the filter bar above it.
        .scrollContentBackground(.hidden)
        #endif
        .refreshable {
            await refreshLogs()
        }
    }

    /// Loading, no source, failure or no results, over the (empty) list. Clear, so a pull to
    /// refresh still reaches the list.
    @ViewBuilder
    private var statusOverlay: some View {
        if activeDatasourceUID == nil {
            ContentUnavailableView(
                "No Loki Datasource",
                systemImage: "text.alignleft",
                description: Text(Self.noSourceHint)
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // Lets the pull reach the list underneath.
            .allowsHitTesting(false)
        } else if entries.isEmpty && (isLoading || (queryMs == nil && errorMessage == nil)) {
            // Until the first query for this server has answered, it is loading, not empty.
            GirafanaLoadingView("Querying Loki…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .allowsHitTesting(false)
        } else if entries.isEmpty, let errorMessage {
            // A failed query is not an empty result: say so, with a way to try again.
            ContentUnavailableView {
                Label("Couldn't Load Logs", systemImage: "exclamationmark.triangle")
            } description: {
                Text(errorMessage)
            } actions: {
                Button("Try Again") { triggerFetchLogs() }
                    .buttonStyle(.bordered)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if entries.isEmpty {
            ContentUnavailableView {
                Label("No Matching Logs", systemImage: "checkmark.circle")
            } description: {
                Text("No log lines match the current filter in the last \(timeRange.label).")
            } actions: {
                HStack(spacing: GirafanaSpacing.m) {
                    if hasActiveFilters {
                        Button("Clear Filters") {
                            resetFilters()
                            triggerFetchLogs()
                        }
                        .buttonStyle(.bordered)
                    }
                    if timeRange == .m15 || timeRange == .h1 || timeRange == .h6 {
                        Button("Try Last 24h") {
                            timeRange = .h24
                            triggerFetchLogs()
                        }
                        .buttonStyle(.bordered)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// The entry the inspector shows and the list highlights: the picked one while it is still
    /// in the results, else the first.
    private var effectiveSplitEntry: LogEntry? {
        if let picked = splitSelectedEntry, entries.contains(where: { $0.id == picked.id }) {
            return picked
        }
        return entries.first
    }

    @ViewBuilder
    private var inlineInspectorPane: some View {
        if let entry = effectiveSplitEntry {
            VStack(spacing: 0) {
                HStack {
                    Text(entry.unit.isEmpty ? "Log Entry" : entry.unit)
                        .font(.headline)
                        .lineLimit(2)
                    Spacer()
                    Button(copiedSplit ? "Copied" : "Copy") {
                        GirafanaClipboard.copy(entry.prettyJSON ?? entry.line)
                        copiedSplit = true
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .girafanaTouchArea()
                }
                .girafanaPageMargins()
                .padding(.top, GirafanaSpacing.m)

                LogEntryDetailList(entry: entry)
                    .scrollContentBackground(.hidden)
            }
        } else {
            ContentUnavailableView("Select a Log", systemImage: "doc.text.magnifyingglass")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// The filter chips scroll; Clear stays in view at the trailing edge.
    private var filterHeader: some View {
        HStack(spacing: 0) {
            filterChips
            if hasActiveFilters {
                clearFiltersButton
                    .padding(.leading, GirafanaSpacing.xxs)
                    .padding(.trailing, GirafanaSpacing.page - GirafanaSpacing.xs)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    /// The filter chips scroll sideways and fade out at the edge; at the largest text sizes they
    /// wrap instead, so none is cut off.
    private var filterChips: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                GirafanaFlowLayout(spacing: GirafanaSpacing.s, lineSpacing: GirafanaSpacing.s) { chipItems }
                    .girafanaPageMargins()
                    .padding(.vertical, GirafanaSpacing.s)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: GirafanaSpacing.s) { chipItems }
                        .girafanaPageMargins()
                        .padding(.vertical, GirafanaSpacing.s)
                }
                .girafanaTrailingFade()
                .clipped()
            }
        }
    }

    @ViewBuilder
    private var chipItems: some View {
        Menu {
            ForEach(TimeRangePreset.allCases) { preset in
                menuOption(preset.label, selected: timeRange == preset) {
                    timeRange = preset
                    triggerFetchLogs()
                }
            }
        } label: {
            filterChip(label: timeRange.label, icon: "clock", active: true, isMenu: true)
        }
        .girafanaPlainMenu()

        Menu {
            menuOption("All Levels", selected: selectedLevel == "All") {
                selectedLevel = "All"
                triggerFetchLogs()
            }
            menuOption("Errors & Critical", selected: selectedLevel == "errors") {
                selectedLevel = "errors"
                triggerFetchLogs()
            }
            Divider()
            ForEach(levels, id: \.self) { lvl in
                menuOption(lvl.uppercased(), selected: selectedLevel == lvl) {
                    selectedLevel = lvl
                    triggerFetchLogs()
                }
            }
        } label: {
            // On iPhone the Errors chip is folded in here, so the chip shows it too.
            let showsErrors = !isWideLayout && selectedLevel == "errors"
            let levelLabel = showsErrors
                ? "Errors"
                : (selectedLevel == "All" || selectedLevel == "errors" ? "Level" : selectedLevel.uppercased())
            let isSpecificLevel = selectedLevel != "All" && selectedLevel != "errors"
            filterChip(
                label: levelLabel,
                icon: showsErrors ? "exclamationmark.octagon" : "exclamationmark.triangle",
                active: isSpecificLevel || showsErrors,
                tint: showsErrors ? SemanticColor.red.swiftUIColor : (isSpecificLevel ? activeLevelTint : .accentColor),
                isMenu: true
            )
        }
        .girafanaPlainMenu()

        Menu {
            menuOption("All Servers", selected: selectedInstance == "All") {
                selectedInstance = "All"
                triggerFetchLogs()
            }
            if !instances.isEmpty {
                Divider()
                ForEach(instances, id: \.self) { inst in
                    menuOption(inst, selected: selectedInstance == inst) {
                        selectedInstance = inst
                        triggerFetchLogs()
                    }
                }
            }
        } label: {
            filterChip(
                label: selectedInstance == "All" ? "Server" : selectedInstance.replacingOccurrences(of: "kb-prd-", with: ""),
                icon: "server.rack",
                active: selectedInstance != "All",
                isMenu: true
            )
        }
        .girafanaPlainMenu()

        Menu {
            menuOption("All Units", selected: selectedUnit == "All") {
                selectedUnit = "All"
                triggerFetchLogs()
            }
            if !units.isEmpty {
                Divider()
                ForEach(units, id: \.self) { unit in
                    menuOption(unit, selected: selectedUnit == unit) {
                        selectedUnit = unit
                        if unit == "ssh" { hideSSH = false }
                        triggerFetchLogs()
                    }
                }
            }
            if !isWideLayout {
                // On iPhone the Hide SSH chip lives here, so the main filters fit.
                Divider()
                Toggle("Hide SSH", isOn: Binding(
                    get: { hideSSH },
                    set: { hide in
                        hideSSH = hide
                        if hide && selectedUnit == "ssh" { selectedUnit = "All" }
                        triggerFetchLogs()
                    }
                ))
            }
        } label: {
            // On iPhone Hide SSH is folded in here, so the chip shows it while no unit is picked.
            let showsHideSSH = !isWideLayout && hideSSH && selectedUnit == "All"
            filterChip(
                label: showsHideSSH ? "Hide SSH" : (selectedUnit == "All" ? "Unit" : selectedUnit),
                icon: showsHideSSH ? "eye.slash" : "cube",
                active: selectedUnit != "All" || showsHideSSH,
                isMenu: true
            )
        }
        .girafanaPlainMenu()

        if appState.lokiDatasources.count > 1 {
            Menu {
                ForEach(appState.lokiDatasources) { ds in
                    menuOption(ds.name, selected: activeDatasourceUID == ds.uid) {
                        selectedDatasourceUID = ds.uid
                        triggerLoadLabels()
                        triggerFetchLogs()
                    }
                }
            } label: {
                filterChip(
                    label: activeDatasourceName,
                    icon: "cylinder",
                    active: !selectedDatasourceUID.isEmpty,
                    isMenu: true
                )
            }
            .girafanaPlainMenu()
        }

        // On iPhone "Errors & Critical" is in the Level menu and Hide SSH in the Unit
        // menu, so the main filters fit the width.
        if isWideLayout {
            Rectangle()
                .fill(Color.primary.opacity(0.12))
                .frame(width: 1, height: 16)
                .padding(.horizontal, GirafanaSpacing.xxxs)

            Button {
                selectedLevel = (selectedLevel == "errors") ? "All" : "errors"
                triggerFetchLogs()
            } label: {
                filterChip(
                    label: "Errors",
                    icon: "exclamationmark.octagon",
                    active: selectedLevel == "errors",
                    tint: SemanticColor.red.swiftUIColor
                )
            }
            .buttonStyle(.plain)

            Button {
                hideSSH.toggle()
                if hideSSH && selectedUnit == "ssh" { selectedUnit = "All" }
                triggerFetchLogs()
            } label: {
                filterChip(
                    label: "Hide SSH",
                    icon: "eye.slash",
                    active: hideSSH
                )
            }
            .buttonStyle(.plain)
        }
    }

    private var clearFiltersButton: some View {
        Button {
            resetFilters()
            triggerFetchLogs()
        } label: {
            HStack(spacing: GirafanaSpacing.xxs) {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.bold))
                Text("Clear")
                    .font(.caption.weight(.medium))
            }
            .padding(.horizontal, GirafanaSpacing.xs)
            .padding(.vertical, GirafanaSpacing.xs)
            .foregroundStyle(.secondary)
            .girafanaTouchArea()
        }
        .buttonStyle(.plain)
        .help("Clear all filters")
        .accessibilityLabel("Clear Filters")
    }

    private var statusStrip: some View {
        let query = buildLogQL()
        let isLarge = dynamicTypeSize.isAccessibilitySize
        // At the largest text sizes the query gets the full width and wraps; the stats go under it.
        let layout = isLarge
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: GirafanaSpacing.xxs))
            : AnyLayout(HStackLayout(spacing: GirafanaSpacing.s))
        return layout {
            Button {
                GirafanaClipboard.copy(query)
                copiedQuery = true
                Task {
                    try? await Task.sleep(for: .seconds(1.5))
                    copiedQuery = false
                }
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: GirafanaSpacing.xs) {
                    Text(query)
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(Color.girafanaSecondaryText)
                        .lineLimit(isLarge ? 4 : 1)
                        .truncationMode(.middle)
                        .multilineTextAlignment(.leading)
                    Image(systemName: copiedQuery ? "checkmark" : "doc.on.doc")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(copiedQuery ? SemanticColor.green.swiftUIColor : Color.girafanaSecondaryText)
                }
                .girafanaTouchArea()
            }
            .buttonStyle(.plain)
            .help(copiedQuery ? "Copied LogQL query" : "Copy LogQL query")
            .accessibilityLabel(copiedQuery ? "Copied LogQL query" : "Copy LogQL query")
            .accessibilityValue(query)

            if !isLarge {
                Spacer(minLength: 8)
            }
            // Keep the last result's stats on screen during a reload (live tail
            // refreshes every few seconds); the spinner is only for the first load.
            if let ms = queryMs {
                Text("\(entries.count) lines · \(ms)ms")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(Color.girafanaSecondaryText)
                    .fixedSize()
            } else if isLoading {
                GirafanaSpinner(size: 12, lineWidth: 1.75)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .girafanaPageMargins()
        .padding(.bottom, GirafanaSpacing.s)
    }

    private func menuOption(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(title)
                if selected {
                    Image(systemName: "checkmark")
                }
            }
        }
    }

    private var chipInactiveBackground: Color {
        #if os(macOS)
        Color.primary.opacity(0.06)
        #else
        Color.girafanaCardBackground
        #endif
    }

    private var chipInactiveBorder: Color {
        #if os(macOS)
        Color.primary.opacity(0.13)
        #else
        Color.primary.opacity(0.08)
        #endif
    }

    private func filterChip(
        label: String,
        icon: String,
        active: Bool,
        tint: Color = .accentColor,
        isMenu: Bool = false
    ) -> some View {
        HStack(spacing: GirafanaSpacing.xs) {
            Image(systemName: icon)
                .font(.caption2.weight(.medium))
                .foregroundStyle(active ? tint : .secondary)
            // The label stays primary: tinted text on its own light tint falls under 4.5:1.
            Text(label)
                .font(.caption.weight(.medium))
                .foregroundStyle(Color.primary)
                .lineLimit(1)
            if isMenu {
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.semibold))
                    .imageScale(.small)
                    .foregroundStyle(active ? tint.opacity(0.8) : .secondary.opacity(0.75))
            }
        }
        .girafanaPillPadding()
        .background(active ? tint.opacity(0.16) : chipInactiveBackground, in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(active ? tint.opacity(0.32) : chipInactiveBorder, lineWidth: 0.75)
        )
        #if os(iOS)
        // A 44 pt tall touch area without making the chip row taller: the row's own vertical
        // padding sits inside its scroll view, so the extra area still receives touches.
        .padding(.vertical, GirafanaSpacing.s)
        .contentShape(Rectangle())
        .padding(.vertical, -8)
        #else
        .contentShape(Capsule())
        #endif
        .accessibilityAddTraits(active && !isMenu ? .isSelected : [])
    }

    /// Drops the saved source and server-specific filters when they were chosen on another server.
    private func adoptActiveServer() {
        let current = appState.activeServerID?.uuidString ?? ""
        guard filtersServerID != current else { return }
        filtersServerID = current
        selectedDatasourceUID = ""
        selectedLevel = "All"
        selectedInstance = "All"
        selectedUnit = "All"
    }

    private func resetFilters() {
        selectedLevel = "All"
        selectedInstance = "All"
        selectedUnit = "All"
        hideSSH = false
        searchText = ""
    }

    private func buildLogQL() -> String {
        var matchers: [String] = []
        var hasPositiveMatcher = false
        if selectedInstance != "All" {
            matchers.append("instance=\"\(escapeLoki(selectedInstance))\"")
            hasPositiveMatcher = true
        }
        if selectedUnit != "All" {
            matchers.append("unit=\"\(escapeLoki(selectedUnit))\"")
            hasPositiveMatcher = true
        } else if hideSSH {
            matchers.append("unit!=\"ssh\"")
        }
        if selectedLevel == "errors" {
            matchers.append("level=~\"error|err|crit|critical|fatal|emerg|alert|panic\"")
            hasPositiveMatcher = true
        } else if selectedLevel != "All" {
            matchers.append("level=\"\(escapeLoki(selectedLevel))\"")
            hasPositiveMatcher = true
        }
        if !hasPositiveMatcher {
            matchers.insert("instance=~\".+\"", at: 0)
        }
        var query = "{\(matchers.joined(separator: ", "))}"
        let needle = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !needle.isEmpty {
            query += " |~ \"\(escapeLoki(needle))\""
        }
        return query
    }

    private func escapeLoki(_ value: String) -> String {
        value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }

    private func triggerLoadLabels() {
        labelsTask?.cancel()
        labelsTask = Task {
            await loadLabels()
        }
    }

    private func triggerFetchLogs() {
        fetchTask?.cancel()
        fetchTask = Task {
            await fetchLogs()
        }
    }

    private func loadLabels() async {
        guard let uid = activeDatasourceUID else { return }
        let serverID = appState.activeServerID
        do {
            let client = try await appState.makeClientAsync(for: serverID)
            guard !Task.isCancelled, appState.activeServerID == serverID else { return }
            async let fetchedInstances = client.lokiLabelValues(datasourceUID: uid, label: "instance", range: .h24)
            async let fetchedUnits = client.lokiLabelValues(datasourceUID: uid, label: "unit", range: .h24)
            async let fetchedLevels = client.lokiLabelValues(datasourceUID: uid, label: "level", range: .h24)
            let (i, u, l) = try await (fetchedInstances, fetchedUnits, fetchedLevels)
            guard !Task.isCancelled, appState.activeServerID == serverID else { return }
            instances = i
            units = u
            if !l.isEmpty { levels = l }
        } catch {
            // Non-fatal: manual search still works.
        }
    }

    private func fetchLogs() async {
        guard let uid = activeDatasourceUID else { return }
        fetchGeneration += 1
        let gen = fetchGeneration
        let serverID = appState.activeServerID
        isLoading = true
        let started = Date()
        defer {
            if fetchGeneration == gen {
                isLoading = false
            }
        }
        do {
            let client = try await appState.makeClientAsync(for: serverID)
            guard !Task.isCancelled, fetchGeneration == gen, appState.activeServerID == serverID else { return }
            let query = buildLogQL()
            let range = timeRange
            let queryKey = "\(uid)|\(range.rawValue)|\(query)"
            var fetched = try await client.lokiQueryRange(datasourceUID: uid, query: query, range: range, limit: 250)
            guard !Task.isCancelled, fetchGeneration == gen, appState.activeServerID == serverID else { return }
            if fetched.isEmpty, !entries.isEmpty, queryKey == entriesQueryKey {
                // The same query had lines a moment ago. Loki now and then answers with nothing
                // for a beat; ask once more before showing an empty, all-clear looking list.
                try await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, fetchGeneration == gen, appState.activeServerID == serverID else { return }
                fetched = try await client.lokiQueryRange(datasourceUID: uid, query: query, range: range, limit: 250)
                guard !Task.isCancelled, fetchGeneration == gen, appState.activeServerID == serverID else { return }
            }
            entriesQueryKey = queryKey
            if fetched != entries {
                entries = fetched
            }
            if let current = splitSelectedEntry, entries.contains(where: { $0.id == current.id }) {
                // Keep current selection when still present in results
            } else {
                splitSelectedEntry = entries.first
                copiedSplit = false
            }
            queryMs = Int(Date().timeIntervalSince(started) * 1000)
            errorMessage = nil
        } catch {
            guard !Task.isCancelled, fetchGeneration == gen, appState.activeServerID == serverID else { return }
            errorMessage = error.localizedDescription
        }
    }
}
