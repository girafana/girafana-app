import SwiftUI

struct DashboardsView: View {
    /// `.automatic`: the whole screen (a pushed list on iPhone, list pane beside the dashboard on
    /// Mac). `.listColumn`: only the list, as the middle column of the iPad split view; the
    /// dashboard itself is `DashboardDetailColumn`, which follows `activeDashboardUID`.
    enum Layout { case automatic, listColumn }

    var layout: Layout = .automatic
    /// Called after the person picks a dashboard in the list column, so a list that slides over
    /// the dashboard can close again.
    var onPick: (() -> Void)?

    @Environment(AppState.self) private var appState
    @Environment(PurchaseManager.self) private var purchases
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.girafanaUsesTabBar) private var usesTabBar
    @State private var searchText = ""
    @State private var navPath: [DashboardSummary] = []
    @State private var splitSelectionUID: String?
    @State private var showingConnectServer = false
    @State private var liveSidebarWidth: CGFloat?
    @State private var paneWidth: CGFloat = 0
    @State private var demoRowWidth: CGFloat = 0

    private var effectiveSidebarWidth: CGFloat {
        let saved = liveSidebarWidth ?? CGFloat(appState.localLayout.dashboardSidebarWidth ?? LocalLayoutPreferences.defaultDashboardSidebarWidth)
        // In a narrow window the dashboard keeps at least 420 pt and the list gives way, down
        // to 160 pt; the saved width comes back once the window is wide enough again.
        guard paneWidth > 0 else { return saved }
        return min(saved, max(160, paneWidth - 420))
    }

    private var isWideLayout: Bool {
        #if os(macOS)
        return true
        #else
        // Under the tab bar the list pushes the dashboard, also on a wide iPhone in landscape.
        return layout == .listColumn || !usesTabBar
        #endif
    }

    private var filtered: [DashboardSummary] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return appState.dashboards }
        return appState.dashboards.filter {
            $0.title.localizedCaseInsensitiveContains(q)
                || ($0.tags ?? []).contains(where: { $0.localizedCaseInsensitiveContains(q) })
        }
    }

    private var favoriteDashboards: [DashboardSummary] {
        filtered.filter { appState.favorites.contains($0.uid) }
    }

    private var otherDashboards: [DashboardSummary] {
        filtered.filter { !appState.favorites.contains($0.uid) }
    }

    private var hostDisplay: String {
        appState.activeServer?.hostDisplay ?? appState.config?.baseURL ?? ""
    }

    private var serverSubtitle: String {
        guard let active = appState.activeServer else { return hostDisplay }
        if appState.hasMultipleServers && active.displayName != active.hostDisplay {
            return "\(active.displayName) · \(active.hostDisplay)"
        }
        return hostDisplay
    }

    var body: some View {
        Group {
            if layout == .listColumn {
                NavigationStack {
                    dashboardListPane
                        .girafanaTabRoot("Dashboards")
                        .searchable(text: $searchText, prompt: "Search dashboards")
                }
            } else if isWideLayout {
                // Mac and iPad: the app's sidebar lists the servers, so the dashboards are a
                // list pane beside the open dashboard, not a second sidebar. A nested
                // NavigationSplitView would add its own sidebar toggle (and on macOS it loops
                // AppKit's split view constraints).
                NavigationStack {
                    HStack(spacing: 0) {
                        dashboardListPane
                            .frame(width: effectiveSidebarWidth)
                            .frame(maxHeight: .infinity)
                        GirafanaSplitDivider(
                            currentWidth: effectiveSidebarWidth,
                            range: CGFloat(LocalLayoutPreferences.dashboardSidebarWidthRange.lowerBound)...CGFloat(LocalLayoutPreferences.dashboardSidebarWidthRange.upperBound),
                            isTrailingPane: false,
                            accessibilityName: String(localized: "Dashboard List Width"),
                            onLiveWidthChange: { liveSidebarWidth = $0 },
                            onCommitWidth: { appState.setDashboardSidebarWidth(Double($0)) },
                            onResetWidth: { appState.setDashboardSidebarWidth(nil) }
                        )
                        Group {
                            if let selected = selectedSplitDashboard ?? defaultDashboard {
                                DashboardDetailView(
                                    summary: selected,
                                    initialSnapshot: appState.cachedDashboard(for: selected.uid),
                                    initialConnectionRevision: appState.connectionRevision(for: appState.activeServerID)
                                )
                            } else {
                                ContentUnavailableView(
                                    "Select a Dashboard",
                                    systemImage: "rectangle.grid.2x2",
                                    description: Text("Choose a Grafana dashboard from the list.")
                                )
                                .navigationTitle("Dashboards")
                            }
                        }
                        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
                    }
                    .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { paneWidth = $0 }
                    .searchable(text: $searchText, prompt: "Search dashboards")
                }
            } else {
                NavigationStack(path: $navPath) {
                    List {
                        dashboardListContent(isSplit: false)
                    }
                    .girafanaTabRoot("Dashboards")
                    .searchable(text: $searchText, prompt: "Search dashboards")
                    .refreshable { await appState.refreshAll() }
                    .toolbar {
                        ToolbarItem(placement: .girafanaTrailing) {
                            rotationToolbarControl
                        }
                    }
                    .navigationDestination(for: DashboardSummary.self) { summary in
                        #if os(iOS)
                        DashboardPagerView(initialSummary: summary)
                        #else
                        DashboardDetailView(summary: summary)
                        #endif
                    }
                }
            }
        }
        .onChange(of: appState.activeServerID) { _, _ in
            splitSelectionUID = defaultDashboard?.uid
            if isWideLayout {
                appState.activeDashboardUID = splitSelectionUID
            }
            navPath = []
            searchText = ""
        }
        .onChange(of: splitSelectionUID) { _, newUID in
            guard let uid = newUID else { return }
            let picked = uid != appState.activeDashboardUID
            appState.activeDashboardUID = uid
            appState.setLastSelectedDashboardUID(uid)
            if picked { onPick?() }
        }
        .onChange(of: appState.activeDashboardUID) { _, uid in
            // Rotation, keyboard shortcuts, and the dashboard pager move the active dashboard;
            // keep the list's selection synced on both Mac and iPad.
            guard isWideLayout, let uid, splitSelectionUID != uid else { return }
            if appState.dashboards.contains(where: { $0.uid == uid }) {
                splitSelectionUID = uid
            }
        }
        .onChange(of: navPath) { _, newPath in
            if let last = newPath.last {
                appState.activeDashboardUID = last.uid
                appState.setLastSelectedDashboardUID(last.uid)
            } else if !isWideLayout && appState.isRotating {
                appState.stopRotation()
            }
        }
        .onChange(of: appState.pendingDashboardUID) { _, uid in
            openPendingDashboard(uid)
        }
        .onChange(of: appState.dashboards) { _, _ in
            if splitSelectionUID == nil || !appState.dashboards.contains(where: { $0.uid == splitSelectionUID }) {
                splitSelectionUID = defaultDashboard?.uid
                if isWideLayout {
                    appState.activeDashboardUID = splitSelectionUID
                }
            }
            openPendingDashboard(appState.pendingDashboardUID)
        }
        .onAppear {
            if splitSelectionUID == nil {
                splitSelectionUID = defaultDashboard?.uid
                if isWideLayout {
                    appState.activeDashboardUID = splitSelectionUID
                }
            }
            openPendingDashboard(appState.pendingDashboardUID)
        }
        .sheet(isPresented: $showingConnectServer) {
            ServerEditorSheet(editing: nil)
                .environment(appState)
                .environment(purchases)
        }
    }

    private var rotationToolbarControl: some View {
        Menu {
            if appState.isRotating {
                Button {
                    appState.togglePauseRotation()
                } label: {
                    Label(
                        appState.isRotationPaused ? "Resume Rotation" : "Pause Rotation",
                        systemImage: appState.isRotationPaused ? "play.fill" : "pause.fill"
                    )
                }
                Button {
                    appState.advanceRotation(step: 1)
                } label: {
                    Label("Next Dashboard", systemImage: "forward.end.fill")
                }
                Button(role: .destructive) {
                    appState.stopRotation()
                } label: {
                    Label("Stop Rotation", systemImage: "stop.circle")
                }
                Divider()
            } else {
                Button {
                    if appState.canUseWallboardRotation(isPro: purchases.isPro) {
                        appState.startRotation()
                    } else {
                        appState.presentPaywall(for: .wallboardRotation)
                    }
                } label: {
                    Label(
                        appState.canUseWallboardRotation(isPro: purchases.isPro)
                            ? "Start Rotating (\(appState.rotationPrefs.interval.label))"
                            : "Start Rotating (Pro)",
                        systemImage: "play.fill"
                    )
                }
                .disabled(appState.dashboards.isEmpty)
                Divider()
            }

            Menu("Interval (\(appState.rotationPrefs.interval.label))") {
                ForEach(RotationInterval.allCases) { interval in
                    Button {
                        appState.setRotationInterval(interval)
                    } label: {
                        HStack {
                            Text(interval.longLabel)
                            if appState.rotationPrefs.interval == interval {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: GirafanaSpacing.xxs) {
                Image(systemName: appState.isRotating ? "repeat.circle.fill" : "play.rectangle")
                    .foregroundStyle(appState.isRotating ? Color.accentColor : .primary)
                if appState.isRotating {
                    Text("\(appState.rotationSecondsRemaining)s")
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(Color.accentColor)
                }
            }
        } primaryAction: {
            if appState.isRotating || appState.canUseWallboardRotation(isPro: purchases.isPro) {
                appState.toggleRotation()
            } else {
                appState.presentPaywall(for: .wallboardRotation)
            }
        }
        .disabled(appState.dashboards.isEmpty)
        .help("Automatic dashboard rotation")
        .accessibilityLabel("Automatic dashboard rotation")
        .accessibilityValue(appState.isRotating ? "\(appState.rotationSecondsRemaining)s" : "")
    }

    private var selectedSplitDashboard: DashboardSummary? {
        guard let uid = splitSelectionUID else { return nil }
        return appState.dashboards.first(where: { $0.uid == uid })
    }

    private var defaultDashboard: DashboardSummary? {
        if let savedUID = appState.lastSelectedDashboardUID(),
           let match = appState.dashboards.first(where: { $0.uid == savedUID })
        {
            return match
        }
        return favoriteDashboards.first ?? appState.dashboards.first
    }

    private func openPendingDashboard(_ uid: String?) {
        guard let uid, !uid.isEmpty else { return }
        if let target = appState.dashboards.first(where: { $0.uid == uid }) {
            appState.activeDashboardUID = target.uid
            appState.setLastSelectedDashboardUID(target.uid)
            if isWideLayout {
                splitSelectionUID = target.uid
            } else if navPath.isEmpty {
                navPath = [target]
            }
            appState.pendingDashboardUID = nil
        }
    }

    /// The dashboard list beside the open dashboard on Mac and iPad. `List(selection:)` handles
    /// selection natively via each dashboard's stable `uid` (matching `DashboardSummary.ID`).
    private var dashboardListPane: some View {
        List(selection: $splitSelectionUID) {
            dashboardListContent(isSplit: true)
        }
        #if os(macOS)
        .listStyle(.inset)
        #else
        .listStyle(.insetGrouped)
        .girafanaAccentFill()
        #endif
        .refreshable { await appState.refreshAll() }
    }

    @ViewBuilder
    private func dashboardListContent(isSplit: Bool) -> some View {
        let currentFiltered = filtered
        let favs = currentFiltered.filter { appState.favorites.contains($0.uid) }
        let others = currentFiltered.filter { !appState.favorites.contains($0.uid) }
        let pinnedUIDs = appState.pinnedDashboardUIDsForActiveServer

        if let err = appState.lastError {
            Section {
                Label(err, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
        }

        // On iPad and Mac the sidebar's Alerts row already carries the firing count.
        if searchText.isEmpty && (appState.isDemoActive || !isSplit) {
            Section {
                if appState.isDemoActive {
                    demoModeRow
                }
                if !isSplit {
                    Button {
                        appState.selectedTab = .alerts
                    } label: {
                        clusterStatusRow
                    }
                    .buttonStyle(.plain)
                }
            }
        }

        if !favs.isEmpty {
            Section("Favorites") {
                ForEach(favs) { dash in
                    dashboardRow(dash, isSplit: isSplit, isPinned: pinnedUIDs.contains(dash.uid))
                }
            }
        }

        Section(favs.isEmpty ? "Dashboards" : "All Dashboards") {
            if appState.isLoadingDashboards && appState.dashboards.isEmpty {
                HStack(spacing: GirafanaSpacing.m) {
                    GirafanaSpinner(size: 15, lineWidth: 2)
                    Text("Loading dashboards…")
                        .foregroundStyle(.secondary)
                }
            } else if others.isEmpty && favs.isEmpty {
                ContentUnavailableView("No Dashboards", systemImage: "rectangle.grid.2x2")
            } else {
                ForEach(others) { dash in
                    dashboardRow(dash, isSplit: isSplit, isPinned: pinnedUIDs.contains(dash.uid))
                }
            }
        }
    }

    private var demoModeRow: some View {
        let action: (title: String, run: () -> Void) = appState.realServerCount > 0
            ? ("Exit Demo", { Task { await appState.exitDemoMode() } })
            : ("Connect", { showingConnectServer = true })
        let text = VStack(alignment: .leading, spacing: GirafanaSpacing.xxxs) {
            Text("Offline Demo Mode")
                .font(.subheadline.weight(.semibold))
            Text(appState.realServerCount > 0 ? "Previewing sample data · Your servers are untouched" : "Sample data · Connect your server anytime")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        let button = Button(action.title, action: action.run)
            .buttonStyle(.borderedProminent)
            .girafanaAccentFill()
            .controlSize(.small)

        // In a narrow list column or at accessibility text sizes the button goes under the
        // text instead of squeezing it.
        return Group {
            if dynamicTypeSize.isAccessibilitySize || (demoRowWidth > 0 && demoRowWidth < 300) {
                HStack(alignment: .top, spacing: GirafanaSpacing.m) {
                    statusTile(systemImage: "sparkles", tint: .teal)
                    VStack(alignment: .leading, spacing: GirafanaSpacing.s) {
                        text
                        button
                    }
                    Spacer(minLength: 0)
                }
            } else {
                HStack(spacing: GirafanaSpacing.m) {
                    statusTile(systemImage: "sparkles", tint: .teal)
                    text
                    Spacer(minLength: 4)
                    button
                }
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { demoRowWidth = $0 }
        .padding(.vertical, GirafanaSpacing.xxs)
    }

    private func statusTile(systemImage: String, tint: Color) -> some View {
        GirafanaIconTile(systemImage: systemImage, tint: tint)
    }

    private var clusterStatusRow: some View {
        let firing = appState.activeServerFiringCount
        let otherAlerts = appState.otherServersWithAlerts
        let isClear = firing == 0 && otherAlerts.isEmpty
        let tint: Color = isClear ? SemanticColor.green.swiftUIColor : SemanticColor.red.swiftUIColor

        return HStack(spacing: GirafanaSpacing.m) {
            statusTile(systemImage: isClear ? "checkmark.shield.fill" : "bell.badge.fill", tint: tint)

            VStack(alignment: .leading, spacing: GirafanaSpacing.xxxs) {
                if firing > 0 {
                    Text("\(firing) Active \(firing == 1 ? "Alert" : "Alerts")")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                } else if let firstOther = otherAlerts.first {
                    Text("\(firstOther.firingCount) Alert\(firstOther.firingCount == 1 ? "" : "s") on \(firstOther.server.displayName)")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? 3 : 1)
                } else {
                    Text("All Systems Clear")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                }
                Text("\(serverSubtitle) · \(appState.datasources.count) sources")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? 3 : 1)
            }

            Spacer(minLength: 4)

            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, GirafanaSpacing.xxs)
    }

    @ViewBuilder
    private func dashboardRow(_ dash: DashboardSummary, isSplit: Bool, isPinned: Bool) -> some View {
        let isFav = appState.favorites.contains(dash.uid)
        let isSelected = isSplit && splitSelectionUID == dash.uid
        let rowContent = DashboardRowContent(
            dash: dash,
            iconName: dash.iconName,
            isFavorite: isFav,
            isPinned: isPinned,
            isSplit: isSplit,
            isSelected: isSelected
        )

        Group {
            if isSplit {
                // Let List(selection:) handle selection natively without a macOS TapGesture
                // intercepting NSTableView clicks. On iPad portrait (`onPick != nil`), re-tapping
                // the already-selected row still dismisses the overlaying column.
                #if os(iOS)
                if let onPick {
                    rowContent
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                        .simultaneousGesture(TapGesture().onEnded {
                            if splitSelectionUID == dash.uid { onPick() }
                        })
                } else {
                    rowContent
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                #else
                rowContent
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                #endif
            } else {
                NavigationLink(value: dash) {
                    rowContent
                }
            }
        }
        .swipeActions(edge: .leading) {
            Button {
                appState.toggleFavorite(uid: dash.uid)
            } label: {
                Label(
                    isFav ? "Unfavorite" : "Favorite",
                    systemImage: isFav ? "star.slash" : "star.fill"
                )
            }
            .tint(.orange)
        }
        .swipeActions(edge: .trailing) {
            if isWideLayout {
                Button {
                    appState.togglePinDashboard(dash)
                } label: {
                    Label(
                        isPinned ? "Unpin" : "Pin",
                        systemImage: isPinned ? "pin.slash" : "pin.fill"
                    )
                }
                .tint(Color.accentColor)
            }
        }
        .contextMenu {
            if isWideLayout {
                Button {
                    appState.togglePinDashboard(dash)
                } label: {
                    Label(
                        isPinned ? "Unpin from Sidebar" : "Pin to Sidebar",
                        systemImage: isPinned ? "pin.slash" : "pin.fill"
                    )
                }
            }
            Button {
                appState.toggleFavorite(uid: dash.uid)
            } label: {
                Label(
                    isFav ? "Remove from Favorites" : "Add to Favorites",
                    systemImage: isFav ? "star.slash" : "star.fill"
                )
            }
            Button {
                if appState.canUseWallboardRotation(isPro: purchases.isPro) {
                    appState.activeDashboardUID = dash.uid
                    appState.startRotation()
                } else {
                    appState.presentPaywall(for: .wallboardRotation)
                }
            } label: {
                Label("Start Rotation Here", systemImage: "play.rectangle")
            }
        }
        .tag(dash.uid)
    }
}

private struct DashboardRowContent: View {
    @Environment(\.backgroundProminence) private var backgroundProminence
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let dash: DashboardSummary
    let iconName: String
    let isFavorite: Bool
    let isPinned: Bool
    let isSplit: Bool
    let isSelected: Bool

    private var isProminent: Bool {
        isSelected || backgroundProminence == .increased
    }

    var body: some View {
        HStack(spacing: GirafanaSpacing.m) {
            ZStack {
                RoundedRectangle.girafanaTile
                    .fill(
                        isProminent
                            ? AnyShapeStyle(HierarchicalShapeStyle.primary.opacity(0.2))
                            : AnyShapeStyle(Color.accentColor.opacity(0.12))
                    )
                    .frame(width: 36, height: 36)
                Image(systemName: iconName)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(
                        isProminent
                            ? AnyShapeStyle(HierarchicalShapeStyle.primary)
                            : AnyShapeStyle(Color.accentColor)
                    )
            }

            VStack(alignment: .leading, spacing: GirafanaSpacing.xxs) {
                HStack(spacing: GirafanaSpacing.xs) {
                    Text(dash.title)
                        .font(.body.weight(.medium))
                        .lineLimit(isSplit || dynamicTypeSize.isAccessibilitySize ? 3 : 1)
                    if isFavorite {
                        Image(systemName: "star.fill")
                            .font(.caption2)
                            .foregroundStyle(
                                isProminent
                                    ? AnyShapeStyle(HierarchicalShapeStyle.primary)
                                    : AnyShapeStyle(Color.orange)
                            )
                    }
                    if isPinned {
                        Image(systemName: "pin.fill")
                            .font(.caption2)
                            .foregroundStyle(
                                isProminent
                                    ? AnyShapeStyle(HierarchicalShapeStyle.primary)
                                    : AnyShapeStyle(Color.accentColor)
                            )
                    }
                }
                if let tags = dash.tags, !tags.isEmpty {
                    GirafanaFlowLayout(spacing: GirafanaSpacing.xs, lineSpacing: GirafanaSpacing.xxs) {
                        ForEach(tags.prefix(3), id: \.self) { tag in
                            Text(tag)
                                .font(.caption2.weight(.medium))
                                .lineLimit(1)
                                .girafanaPillPadding(.small)
                                .background(
                                    // On the selected row's accent fill a darker pill keeps the
                                    // white tag text readable; a lighter one drops it to 3:1.
                                    isProminent
                                        ? AnyShapeStyle(Color.black.opacity(0.22))
                                        : AnyShapeStyle(Color.girafanaTertiaryFill),
                                    in: Capsule()
                                )
                                .foregroundStyle(
                                    isProminent
                                        ? AnyShapeStyle(HierarchicalShapeStyle.primary)
                                        : AnyShapeStyle(HierarchicalShapeStyle.secondary)
                                )
                        }
                    }
                }
            }
        }
        .padding(.vertical, GirafanaSpacing.xxs)
    }
}

/// The dashboard column of the iPad split view: the active dashboard (the one picked in the list
/// column, or the one rotation moved to), else the last one opened, a favorite or the first.
struct DashboardDetailColumn: View {
    @Environment(AppState.self) private var appState

    private var summary: DashboardSummary? {
        let dashboards = appState.orderedDashboards
        if let uid = appState.activeDashboardUID, let match = dashboards.first(where: { $0.uid == uid }) {
            return match
        }
        if let saved = appState.lastSelectedDashboardUID(), let match = dashboards.first(where: { $0.uid == saved }) {
            return match
        }
        return dashboards.first
    }

    var body: some View {
        NavigationStack {
            if let summary {
                #if os(iOS)
                DashboardPagerView(initialSummary: summary)
                #else
                DashboardDetailView(summary: summary)
                #endif
            } else {
                ContentUnavailableView(
                    "Select a Dashboard",
                    systemImage: "rectangle.grid.2x2",
                    description: Text("Choose a Grafana dashboard from the list.")
                )
            }
        }
    }
}
