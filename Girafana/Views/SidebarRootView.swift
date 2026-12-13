import SwiftUI

/// The app's frame on Mac and on iPad at regular width: one sidebar with a section per server
/// (Dashboards, Alerts, Logs and that server's pinned dashboards) and the chosen screen beside
/// it. iPhone uses a tab bar instead (`RootView`). On iPad, Settings is the sidebar's last row;
/// on Mac it is the app's Settings window (⌘,).
struct SidebarRootView: View {
    @Environment(AppState.self) private var appState
    @Environment(PurchaseManager.self) private var purchases
    #if os(macOS)
    @Environment(\.openSettings) private var openSettings
    #endif
    @State private var showingAddServer = false
    #if os(iOS)
    @State private var columnVisibility: NavigationSplitViewVisibility = .automatic
    @State private var rootWidth: CGFloat = 0
    @State private var detailWidth: CGFloat = 0
    @State private var isLandscape = true
    #endif

    private enum Item: Hashable {
        case dashboards(UUID)
        case alerts(UUID)
        case logs(UUID)
        case pinnedDashboard(String)
        case settings
    }

    private var selection: Binding<Item?> {
        Binding(
            get: {
                switch appState.selectedTab {
                case .dashboards:
                    return appState.activeServerID.map { .dashboards($0) }
                case .alerts:
                    return appState.activeServerID.map { .alerts($0) }
                case .logs:
                    return appState.activeServerID.map { .logs($0) }
                case .pinnedDashboard(let id):
                    return .pinnedDashboard(id)
                case .settings:
                    return .settings
                }
            },
            set: { newItem in
                guard let newItem else { return }
                #if os(iOS)
                closeOverlayingColumns()
                #endif
                switch newItem {
                case .dashboards(let serverID):
                    appState.selectServerAndTab(serverID: serverID, tab: .dashboards)
                case .alerts(let serverID):
                    appState.selectServerAndTab(serverID: serverID, tab: .alerts)
                case .logs(let serverID):
                    appState.selectServerAndTab(serverID: serverID, tab: .logs)
                case .pinnedDashboard(let id):
                    appState.selectedTab = .pinnedDashboard(id)
                case .settings:
                    appState.selectedTab = .settings
                }
            }
        )
    }

    var body: some View {
        splitView
            #if os(macOS)
            // Everything that asks for Settings ("Manage Servers…", "Notification Settings…")
            // sets the Settings tab; on Mac that opens the Settings window and keeps the screen.
            .onChange(of: appState.selectedTab) { oldTab, newTab in
                if newTab == .settings {
                    appState.selectedTab = oldTab == .settings ? .dashboards : oldTab
                    openSettings()
                }
            }
            #endif
            .sheet(isPresented: $showingAddServer) {
                ServerEditorSheet(editing: nil)
                    .environment(appState)
                    .environment(purchases)
            }
    }

    @ViewBuilder
    private var splitView: some View {
        #if os(iOS)
        Group {
            if appState.selectedTab == .dashboards {
                // Sidebar, dashboard list, dashboard: the system places the list beside the
                // dashboard when there is room and slides it over the dashboard when not.
                NavigationSplitView(columnVisibility: $columnVisibility) {
                    sidebar
                } content: {
                    DashboardsView(layout: .listColumn, onPick: closeOverlayingColumns)
                        .navigationSplitViewColumnWidth(min: 300, ideal: 340, max: 420)
                } detail: {
                    DashboardDetailColumn()
                        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { detailWidth = $0 }
                }
            } else {
                NavigationSplitView(columnVisibility: $columnVisibility) {
                    sidebar
                } detail: {
                    detail
                        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { detailWidth = $0 }
                }
            }
        }
        // Portrait: the sidebar and the dashboard list slide over the screen and close after a
        // pick. Landscape: they sit beside it.
        .modifier(SplitStyle(slidesOver: !isLandscape))
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { rootWidth = $0 }
        .onGeometryChange(for: Bool.self) { $0.size.width > $0.size.height } action: { landscape in
            isLandscape = landscape
            columnVisibility = .automatic
        }
        #else
        NavigationSplitView { sidebar } detail: { detail }
        #endif
    }

    #if os(iOS)
    /// After a pick, close the columns that slide over the screen (iPad portrait). Columns that
    /// sit beside the screen leave it narrower than the window, so they stay.
    private func closeOverlayingColumns() {
        if rootWidth > 0, detailWidth >= rootWidth - 2 {
            // Animated, so the columns slide away also when the pick swaps the split layout.
            withAnimation { columnVisibility = .detailOnly }
        }
    }
    #endif

    private var sidebar: some View {
        List(selection: selection) {
            ForEach(appState.servers) { server in
                serverSection(server)
            }
            #if os(iOS)
            Section {
                Label("Settings", systemImage: "gearshape")
                    .tag(Item.settings)
            }
            #endif
        }
        .listStyle(.sidebar)
        #if os(iOS)
        .girafanaAccentFill()
        #endif
        .navigationTitle("Girafana")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    if appState.canAddAnotherRealServer(isPro: purchases.isPro) {
                        showingAddServer = true
                    } else {
                        appState.presentPaywall(for: .unlimitedServers)
                    }
                } label: {
                    Label(
                        appState.canAddAnotherRealServer(isPro: purchases.isPro) ? "Add Grafana Server" : "Add Grafana Server (Pro)",
                        systemImage: "plus"
                    )
                }
                .help("Add Grafana Server")
            }
        }
        #if os(macOS)
        .navigationSplitViewColumnWidth(min: 200, ideal: 240, max: 300)
        #else
        .navigationSplitViewColumnWidth(min: 260, ideal: 300, max: 360)
        #endif
    }

    @ViewBuilder
    private var detail: some View {
        switch appState.selectedTab {
        case .dashboards:
            DashboardsView()
        case .alerts:
            AlertsView()
        case .logs:
            LogsExplorerView()
        case .settings:
            #if os(macOS)
            DashboardsView()
            #else
            SettingsView()
            #endif
        case .pinnedDashboard(let pinID):
            if let pinned = appState.pinnedDashboard(id: pinID) {
                let summary = appState.resolvedDashboardSummary(for: pinned)
                NavigationStack {
                    DashboardDetailView(
                        summary: summary,
                        serverID: pinned.serverID,
                        initialSnapshot: appState.cachedDashboard(for: summary.uid, serverID: pinned.serverID),
                        initialConnectionRevision: appState.connectionRevision(for: pinned.serverID)
                    )
                }
            } else {
                DashboardsView()
            }
        }
    }

    @ViewBuilder
    private func serverSection(_ server: ServerProfile) -> some View {
        let serverFiring = appState.firingCount(for: server.id)

        Section {
            Label("Dashboards", systemImage: "rectangle.grid.2x2")
                .tag(Item.dashboards(server.id))

            HStack(spacing: GirafanaSpacing.s) {
                Label("Alerts", systemImage: "bell.badge")
                Spacer(minLength: 4)
                if serverFiring > 0 {
                    Text("\(serverFiring)")
                        .font(.caption.weight(.bold).monospacedDigit())
                        .foregroundStyle(.white)
                        .padding(.horizontal, GirafanaSpacing.xs)
                        .frame(minWidth: 19, minHeight: 17)
                        .background(SemanticColor.red.swiftUIColor, in: Capsule())
                        .accessibilityHidden(true)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityValue(serverFiring > 0 ? "\(serverFiring) firing" : "")
            .tag(Item.alerts(server.id))

            Label("Logs", systemImage: "text.alignleft")
                .tag(Item.logs(server.id))

            ForEach(appState.pinnedDashboards(for: server.id)) { pinned in
                pinnedRow(pinned)
                    .tag(Item.pinnedDashboard(pinned.id))
            }
        } header: {
            HStack(spacing: GirafanaSpacing.xs) {
                ServerIdentityBadge(server: server, size: 16)
                Text(server.displayName)
                    .lineLimit(2)
                    .truncationMode(.tail)
            }
            .help(server.hostDisplay)
        }
    }

    @ViewBuilder
    private func pinnedRow(_ pinned: PinnedDashboardConfig) -> some View {
        let server = pinned.serverID.flatMap { sid in appState.servers.first(where: { $0.id == sid }) }
        let serverLabel = server?.displayName ?? pinned.serverName
        let tooltip = (appState.hasMultipleServers && serverLabel != nil)
            ? "\(pinned.dashboardTitle) · \(serverLabel!)"
            : pinned.dashboardTitle
        let index = appState.pinnedDashboards.firstIndex(where: { $0.id == pinned.id })
        let canMoveUp = (index ?? 0) > 0
        let canMoveDown = index.map { $0 < appState.pinnedDashboards.count - 1 } ?? false

        Label {
            Text(pinned.dashboardTitle)
                .lineLimit(1)
                .truncationMode(.tail)
        } icon: {
            Image(systemName: pinned.iconName)
        }
        .help(tooltip)
        .contextMenu {
            Button {
                appState.openPinnedDashboardInList(pinned)
            } label: {
                Label("Open in Dashboards", systemImage: "rectangle.grid.2x2")
            }

            if canMoveUp {
                Button {
                    appState.movePinnedDashboard(id: pinned.id, by: -1)
                } label: {
                    Label("Move Up", systemImage: "arrow.up")
                }
            }

            if canMoveDown {
                Button {
                    appState.movePinnedDashboard(id: pinned.id, by: 1)
                } label: {
                    Label("Move Down", systemImage: "arrow.down")
                }
            }

            Divider()

            Button(role: .destructive) {
                appState.removePinnedDashboard(id: pinned.id)
            } label: {
                Label("Unpin from Sidebar", systemImage: "pin.slash")
            }
        }
    }
}

#if os(iOS)
private struct SplitStyle: ViewModifier {
    let slidesOver: Bool

    func body(content: Content) -> some View {
        if slidesOver {
            content.navigationSplitViewStyle(.prominentDetail)
        } else {
            content.navigationSplitViewStyle(.balanced)
        }
    }
}
#endif
