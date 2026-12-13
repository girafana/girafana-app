import SwiftUI

#if os(iOS)
import UIKit

final class GirafanaAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        AlertNotificationManager.shared.configure()
        PushRelayManager.shared.start()
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        PushRelayManager.shared.didRegister(deviceToken: deviceToken)
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        PushRelayManager.shared.didFailToRegister(error)
    }
}
#elseif os(macOS)
import AppKit

final class GirafanaMacAppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        AlertNotificationManager.shared.configure()
        PushRelayManager.shared.start()
    }

    func application(_ application: NSApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        PushRelayManager.shared.didRegister(deviceToken: deviceToken)
    }

    func application(_ application: NSApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        PushRelayManager.shared.didFailToRegister(error)
    }
}
#endif

@main
struct GirafanaApp: App {
    #if os(iOS)
    @UIApplicationDelegateAdaptor(GirafanaAppDelegate.self) private var appDelegate
    #elseif os(macOS)
    @NSApplicationDelegateAdaptor(GirafanaMacAppDelegate.self) private var appDelegate
    #endif

    @State private var appState = AppState()
    @State private var purchaseManager = PurchaseManager.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup("Girafana", id: "main") {
            RootView()
                .environment(appState)
                .environment(purchaseManager)
                .preferredColorScheme(appState.displayPrefs.appearance.colorScheme)
                #if os(macOS)
                .frame(minWidth: 960, minHeight: 600)
                #endif
                .onAppear {
                    purchaseManager.start()
                    appState.startICloudSync()
                    Task { await AlertNotificationManager.shared.reconcileMonitoredServers() }
                    AlertNotificationManager.shared.onRelayPushPresented = {
                        Task { await appState.refreshAlerts(announceNew: false, force: true) }
                    }
                    AlertNotificationManager.shared.onOpenAlertsRequested = { serverID in
                        appState.selectedTab = .alerts
                        if let serverID, appState.activeServerID != serverID {
                            Task { await appState.switchServer(to: serverID) }
                        }
                        #if os(macOS)
                        NSApp.activate(ignoringOtherApps: true)
                        #endif
                    }
                    AlertNotificationManager.shared.onOpenMessageRequested = { url in
                        #if os(macOS)
                        if let url {
                            NSWorkspace.shared.open(url)
                        } else {
                            NSApp.activate(ignoringOtherApps: true)
                        }
                        #else
                        if let url { UIApplication.shared.open(url) }
                        #endif
                    }
                }
                .onOpenURL { url in
                    handleDeepLink(url)
                }
                .onChange(of: scenePhase) { _, phase in
                    switch phase {
                    case .active:
                        PushRelayManager.shared.scheduleRefresh()
                        Task {
                            await appState.syncICloudNow()
                            await appState.refreshActiveServerConnectionHashIfNeeded()
                            if appState.isConfigured {
                                await appState.refreshAlerts(announceNew: true, force: false)
                            } else {
                                await AlertNotificationManager.shared.reconcileMonitoredServers()
                            }
                        }
                    case .background:
                        AlertNotificationManager.shared.scheduleBackgroundCheck()
                    default:
                        break
                    }
                }
        }
        #if os(macOS)
        .defaultSize(width: 1240, height: 820)
        #endif
        .commands {
            CommandMenu("Girafana") {
                Button("Refresh Now") {
                    appState.triggerActiveRefresh()
                }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(!appState.isConfigured)

                if appState.hasMultipleServers {
                    Menu("Switch Server") {
                        ForEach(appState.realServers) { server in
                            Button {
                                Task { await appState.switchServer(to: server.id) }
                            } label: {
                                HStack {
                                    Text(server.displayName)
                                    if server.id == appState.activeServerID {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        }
                    }
                }

                Divider()

                Button(appState.isRotating ? "Stop Dashboard Rotation" : "Start Dashboard Rotation") {
                    if appState.isRotating || appState.canUseWallboardRotation(isPro: purchaseManager.isPro) {
                        appState.toggleRotation()
                    } else {
                        appState.presentPaywall(for: .wallboardRotation)
                    }
                }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(!appState.isConfigured || appState.dashboards.isEmpty)

                if appState.isRotating {
                    Button(appState.isRotationPaused ? "Resume Rotation" : "Pause Rotation") {
                        appState.togglePauseRotation()
                    }
                    .keyboardShortcut("p", modifiers: [.command, .shift])
                }

                Button("Next Dashboard") {
                    appState.advanceRotation(step: 1)
                }
                .keyboardShortcut("]", modifiers: .command)
                .disabled(!appState.isConfigured || appState.dashboards.count < 2)

                Button("Previous Dashboard") {
                    appState.advanceRotation(step: -1)
                }
                .keyboardShortcut("[", modifiers: .command)
                .disabled(!appState.isConfigured || appState.dashboards.count < 2)

                Divider()

                Button("Dashboards") { appState.selectedTab = .dashboards }
                    .keyboardShortcut("1", modifiers: .command)
                Button("Alerts") { appState.selectedTab = .alerts }
                    .keyboardShortcut("2", modifiers: .command)
                Button("Logs") { appState.selectedTab = .logs }
                    .keyboardShortcut("3", modifiers: .command)
                #if !os(macOS)
                Button("Settings") { appState.selectedTab = .settings }
                    .keyboardShortcut("4", modifiers: .command)
                #endif

                if !appState.pinnedDashboards.isEmpty {
                    Divider()
                    ForEach(Array(appState.pinnedDashboards.prefix(5).enumerated()), id: \.element.id) { index, pinned in
                        Button(pinned.dashboardTitle) {
                            appState.selectedTab = .pinnedDashboard(pinned.id)
                        }
                        .keyboardShortcut(KeyEquivalent(Character("\(index + 5)")), modifiers: .command)
                    }
                }
            }
        }

        #if os(macOS)
        Settings {
            SettingsView()
                .environment(appState)
                .environment(purchaseManager)
                .preferredColorScheme(appState.displayPrefs.appearance.colorScheme)
                .frame(minWidth: 560, idealWidth: 640, minHeight: 560, idealHeight: 760)
                .girafanaPaywallSheet()
        }

        MenuBarExtra {
            GirafanaMenuBarView()
                .environment(appState)
                .environment(purchaseManager)
        } label: {
            HStack(spacing: GirafanaSpacing.xxs) {
                Image(systemName: appState.firingAlertCount > 0 ? "bell.badge.fill" : "chart.bar.xaxis")
                if appState.firingAlertCount > 0 {
                    Text("\(appState.firingAlertCount)")
                }
            }
        }
        #endif
    }

    private func handleDeepLink(_ url: URL) {
        guard url.scheme == "girafana" else { return }
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let targetServerID = components?.queryItems?
            .first(where: { $0.name == "server" })?
            .value
            .flatMap(UUID.init(uuidString:))

        if url.host == "pro" {
            appState.presentPaywall(for: .allWidgets)
        } else if url.host == "tv-pair" {
            #if os(iOS)
            // The code an Apple TV shows, scanned with the Camera app. A link can come from
            // anywhere, so it only opens Girafana's own scanner: what it holds is never used.
            appState.paywallRequest = nil
            appState.isSendingToAppleTV = true
            #endif
        } else if url.host == "alerts" {
            appState.selectedTab = .alerts
            if let targetServerID, appState.activeServerID != targetServerID {
                Task { await appState.switchServer(to: targetServerID) }
            }
        } else if url.host == "logs" {
            appState.selectedTab = .logs
            if let targetServerID, appState.activeServerID != targetServerID {
                Task { await appState.switchServer(to: targetServerID) }
            }
        } else if url.host == "dashboard" {
            appState.selectedTab = .dashboards
            let uid = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if let targetServerID, appState.activeServerID != targetServerID {
                Task {
                    await appState.switchServer(to: targetServerID, pendingDashboardUID: uid.isEmpty ? nil : uid)
                }
            } else if !uid.isEmpty {
                appState.pendingDashboardUID = uid
            }
        }
    }
}

#if os(macOS)
struct GirafanaMenuBarView: View {
    @Environment(AppState.self) private var appState
    @Environment(PurchaseManager.self) private var purchases
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let firing = appState.firingAlertCount
        let headerSuffix = appState.hasMultipleServers
            ? " · \(appState.activeServer?.displayName ?? "")"
            : ""
        Text(
            firing == 0
                ? "All Systems Clear (\(appState.alertsSnapshot.rules.count) rules)\(headerSuffix)"
                : "\(firing) Active Alert\(firing == 1 ? "" : "s")"
        )
        .font(.headline)

        if appState.hasMultipleServers {
            Divider()
            Menu("Server: \(appState.activeServer?.displayName ?? "Select")") {
                ForEach(appState.servers) { server in
                    let serverFiring = appState.alertsByServer[server.id]?.firingCount ?? 0
                    Button {
                        Task { await appState.switchServer(to: server.id) }
                    } label: {
                        HStack {
                            Text(serverFiring > 0 ? "\(server.displayName) (\(serverFiring))" : server.displayName)
                            if server.id == appState.activeServerID {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }
        }

        let allAlerts = appState.allActiveAlerts
        if !allAlerts.isEmpty {
            Divider()
            ForEach(Array(allAlerts.prefix(5).enumerated()), id: \.offset) { _, item in
                let prefix = appState.hasMultipleServers ? "[\(item.server.displayName)] " : ""
                Button("\(prefix)\(item.alert.severity.label): \(item.alert.name)") {
                    appState.selectedTab = .alerts
                    if item.server.id != appState.activeServerID {
                        Task { await appState.switchServer(to: item.server.id) }
                    }
                    openMainWindow()
                }
            }
        }

        if !appState.pinnedDashboards.isEmpty {
            Divider()
            ForEach(appState.pinnedDashboards.prefix(6)) { pinned in
                Button {
                    appState.selectedTab = .pinnedDashboard(pinned.id)
                    openMainWindow()
                } label: {
                    Label(pinned.dashboardTitle, systemImage: "pin")
                }
            }
        }

        if !appState.dashboards.isEmpty {
            Divider()
            ForEach(appState.dashboards.prefix(6)) { dash in
                Button(dash.title) {
                    appState.selectedTab = .dashboards
                    appState.pendingDashboardUID = dash.uid
                    openMainWindow()
                }
            }
        }

        Divider()

        Button(appState.isRotating ? "Stop Dashboard Rotation" : "Start Dashboard Rotation (\(appState.rotationPrefs.interval.label))") {
            if appState.isRotating || appState.canUseWallboardRotation(isPro: purchases.isPro) {
                appState.toggleRotation()
                if appState.isRotating { openMainWindow() }
            } else {
                appState.presentPaywall(for: .wallboardRotation)
                openMainWindow()
            }
        }
        .disabled(!appState.isConfigured || appState.dashboards.isEmpty)

        Button("Refresh Now") {
            appState.triggerActiveRefresh()
        }
        .disabled(!appState.isConfigured)

        Button("Open Girafana") {
            openMainWindow()
        }

        Divider()

        Button("Quit Girafana") {
            NSApp.terminate(nil)
        }
        .keyboardShortcut("q")
    }

    private func openMainWindow() {
        openWindow(id: "main")
        NSApp.activate(ignoringOtherApps: true)
    }
}
#endif

struct RootView: View {
    @Environment(AppState.self) private var appState
    @Environment(PurchaseManager.self) private var purchases
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif

    /// Mac and iPad get one sidebar with a section per server; iPhone gets a tab bar.
    private var usesSidebar: Bool {
        #if os(macOS)
        true
        #else
        // A wide iPhone in landscape is regular too, but keeps its tab bar.
        horizontalSizeClass == .regular && UIDevice.current.userInterfaceIdiom == .pad
        #endif
    }

    var body: some View {
        @Bindable var bindableState = appState
        Group {
            if appState.isConfigured {
                Group {
                    if usesSidebar {
                        SidebarRootView()
                    } else {
                        phoneTabView
                    }
                }
                .task {
                    if !appState.hasLiveDashboards || appState.dashboards.isEmpty {
                        await appState.refreshAll()
                    } else {
                        await appState.refreshAlerts(announceNew: false, force: false)
                    }
                }
            } else if appState.isLookingInICloud {
                ICloudLookView()
            } else {
                OnboardingView()
            }
        }
        #if os(iOS)
        .onChange(of: usesSidebar) { _, sidebar in
            guard !sidebar else { return }
            // The window narrowed to the tab bar: keep the open dashboard open, pushed in the
            // Dashboards tab. Pinned dashboards live in the sidebar; the tab bar has no place for
            // one. On the next turn, so the tab bar's Dashboards screen, not the sidebar's list
            // that is going away, opens it.
            let tab = appState.selectedTab
            let activeUID = appState.activeDashboardUID
            if case .pinnedDashboard = tab { appState.selectedTab = .dashboards }
            Task { @MainActor in
                switch tab {
                case .pinnedDashboard(let pinID):
                    if let pinned = appState.pinnedDashboard(id: pinID) {
                        appState.openPinnedDashboardInList(pinned)
                    }
                case .dashboards:
                    if let activeUID { appState.pendingDashboardUID = activeUID }
                default:
                    break
                }
            }
        }
        .onChange(of: appState.selectedTab) { _, tab in
            // A pinned dashboard picked while the tab bar shows (⌘5…⌘9 on an iPhone in landscape
            // or a narrow iPad window): the tab bar has no place for it, so open it in Dashboards.
            guard !usesSidebar, case .pinnedDashboard(let pinID) = tab else { return }
            if let pinned = appState.pinnedDashboard(id: pinID) {
                appState.openPinnedDashboardInList(pinned)
            } else {
                appState.selectedTab = .dashboards
            }
        }
        .sheet(isPresented: $bindableState.isSendingToAppleTV) {
            SendToAppleTVSheet()
                .environment(appState)
        }
        #endif
        .girafanaPaywallSheet()
    }

    @ViewBuilder
    private var phoneTabView: some View {
        @Bindable var bindableState = appState
        TabView(selection: $bindableState.selectedTab) {
            Tab("Dashboards", systemImage: "rectangle.grid.2x2", value: .dashboards) {
                DashboardsView()
            }
            Tab("Alerts", systemImage: "bell.badge", value: .alerts) {
                AlertsView()
            }
            .badge(appState.activeServerFiringCount)
            Tab("Logs", systemImage: "text.alignleft", value: .logs) {
                LogsExplorerView()
            }
            Tab("Settings", systemImage: "gearshape", value: .settings) {
                SettingsView()
            }
        }
        .girafanaMinimizingTabBar()
        .environment(\.girafanaUsesTabBar, true)
    }
}

extension View {
    /// Shows the paywall when something asks for it (`AppState.presentPaywall`). On Mac only
    /// the key window shows it, so an upgrade asked for in the Settings window opens there.
    func girafanaPaywallSheet() -> some View {
        modifier(PaywallSheetModifier())
    }
}

private struct PaywallSheetModifier: ViewModifier {
    @Environment(AppState.self) private var appState
    @Environment(PurchaseManager.self) private var purchases
    #if os(macOS)
    @Environment(\.controlActiveState) private var controlActiveState
    #endif
    /// The request this window shows. It stays until the sheet closes, even when another
    /// window (a StoreKit dialog) becomes key during a purchase.
    @State private var shown: PaywallRequest?

    private var isKeyWindow: Bool {
        #if os(macOS)
        controlActiveState == .key
        #else
        true
        #endif
    }

    private func showIfKey() {
        if shown == nil, isKeyWindow, let request = appState.paywallRequest {
            shown = request
        }
    }

    func body(content: Content) -> some View {
        content
            .onAppear(perform: showIfKey)
            .onChange(of: appState.paywallRequest?.id) { _, request in
                if request == nil {
                    shown = nil
                } else {
                    showIfKey()
                }
            }
            #if os(macOS)
            .onChange(of: controlActiveState) { _, _ in showIfKey() }
            #endif
            .sheet(item: $shown, onDismiss: { appState.paywallRequest = nil }) { req in
                PaywallView(highlightedFeature: req.feature)
                    .environment(purchases)
            }
    }
}

/// Shown on the first start on a device while iCloud brings in the servers from the person's
/// other devices, so they don't start setting up a server that's about to appear.
struct ICloudLookView: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        VStack(spacing: GirafanaSpacing.sectionGap) {
            Image("GiraffeMascot")
                .resizable()
                .scaledToFill()
                .frame(width: 96, height: 96)
                .clipShape(RoundedRectangle.girafanaIcon(size: 96))
                .shadow(color: Color.accentColor.opacity(0.28), radius: 16, y: 8)
                .overlay(
                    RoundedRectangle.girafanaIcon(size: 96)
                        .strokeBorder(.white.opacity(0.16), lineWidth: 1)
                )
                .accessibilityHidden(true)

            VStack(spacing: GirafanaSpacing.m) {
                GirafanaSpinner(size: 28)
                    .accessibilityHidden(true)
                Text("Checking iCloud for Servers…")
                    .font(.headline)
                    .multilineTextAlignment(.center)
                Text("If you use Girafana on another device, your servers will open here in a moment.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)

            Button("Add a Server") {
                appState.finishICloudLook()
            }
            .buttonStyle(.bordered)
        }
        .padding(GirafanaSpacing.xxxl)
        .frame(maxWidth: GirafanaSpacing.readableWidth)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct OnboardingView: View {
    /// A divider between the server fields starts at the field's text, past its 20-pt icon, as a
    /// grouped list's separator does.
    private static let fieldDividerInset = GirafanaSpacing.cardPadding + 20 + GirafanaSpacing.m

    @Environment(AppState.self) private var appState
    @Environment(PurchaseManager.self) private var purchases
    @State private var nameText = ""
    @State private var urlText = ""
    @State private var authMethod: ServerAuthMethod = .bearerToken
    @State private var usernameText = ""
    @State private var tokenText = ""
    @State private var customHeaders: [CustomHTTPHeader] = []
    @State private var allowInvalidTLS = false
    @State private var showAdvancedOptions = false
    @State private var isConnecting = false
    @State private var errorMessage: String?
    @State private var addingDifferentServer = false
    @State private var confirmRemove = false
    /// The server the form's contents were entered for, as the form showed it. If iCloud brings in
    /// another server, or a new address or sign-in method for this one, the form starts over, so
    /// a token never goes somewhere it wasn't typed for.
    @State private var formTarget: SignInTarget?
    /// This device's credentials for that server when the form opened.
    @State private var formStartedFrom: StoredCredentials?

    /// A server from another device that this one has no token or password for (one added on
    /// Apple TV, say). Signing in to it keeps its id and address, so no token ends up with the
    /// wrong server on the device that added it.
    private var serverNeedingSignIn: ServerProfile? {
        guard !addingDifferentServer, let server = appState.activeServer, !server.isDemo, !appState.hasToken
        else { return nil }
        return server
    }

    private var effectiveAuthMethod: ServerAuthMethod {
        serverNeedingSignIn?.authMethod ?? authMethod
    }

    /// The username a password server came with. It stays as it is, because the other devices
    /// pair it with their own password.
    private var fixedUsername: String? {
        guard let server = serverNeedingSignIn, server.authMethod == .basicAuth,
              let username = server.username?.trimmingCharacters(in: .whitespacesAndNewlines),
              !username.isEmpty
        else { return nil }
        return username
    }

    private var canConnect: Bool {
        guard !isConnecting else { return false }
        let hasURL = serverNeedingSignIn != nil || !urlText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard hasURL else { return false }
        switch effectiveAuthMethod {
        case .anonymous:
            return true
        case .bearerToken:
            return !tokenText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .basicAuth:
            return (fixedUsername != nil || !usernameText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                && !tokenText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: GirafanaSpacing.sectionGap) {
                VStack(spacing: GirafanaSpacing.l) {
                    Image("GiraffeMascot")
                        .resizable()
                        .scaledToFill()
                        .frame(width: 96, height: 96)
                        .clipShape(RoundedRectangle.girafanaIcon(size: 96))
                        .shadow(color: Color.accentColor.opacity(0.28), radius: 16, y: 8)
                        .overlay(
                            RoundedRectangle.girafanaIcon(size: 96)
                                .strokeBorder(.white.opacity(0.16), lineWidth: 1)
                        )

                    VStack(spacing: GirafanaSpacing.xs) {
                        Text("Girafana")
                            .font(.system(.largeTitle, design: .rounded, weight: .bold))

                        Text("Native Grafana dashboards, Loki logs, alerts, and Home Screen widgets directly over the API.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, GirafanaSpacing.m)
                    }
                }
                .padding(.top, GirafanaSpacing.xxxl)

                VStack(alignment: .leading, spacing: GirafanaSpacing.l) {
                    if let server = serverNeedingSignIn {
                        VStack(alignment: .leading, spacing: GirafanaSpacing.xxs) {
                            Text("Sign In to \(server.displayName)")
                                .font(.headline)
                            Text("This server was added on another device. Enter a token or password to use it here.")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.horizontal, GirafanaSpacing.xxs)
                    } else {
                        HStack {
                            Text("Grafana Server")
                                .girafanaSectionHeaderStyle()
                            Spacer()
                            Picker("Authentication", selection: $authMethod) {
                                ForEach(ServerAuthMethod.allCases) { method in
                                    Text(method.shortLabel).tag(method)
                                }
                            }
                            .labelsHidden()
                            .pickerStyle(.segmented)
                            // Pin to the control's own size; with a flexible maxWidth the
                            // segmented control re-measured and grew on first selection.
                            .fixedSize()
                        }
                        .padding(.horizontal, GirafanaSpacing.xxs)
                    }

                    VStack(spacing: 0) {
                        if let server = serverNeedingSignIn {
                            // The address is fixed: this sign-in belongs to that server.
                            HStack(spacing: GirafanaSpacing.m) {
                                Image(systemName: "globe")
                                    .foregroundStyle(.secondary)
                                    .frame(width: 20)
                                Text(server.baseURL)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .textSelection(.enabled)
                                Spacer(minLength: 0)
                            }
                            .girafanaCardRowPadding()
                        } else {
                            HStack(spacing: GirafanaSpacing.m) {
                                Image(systemName: "tag")
                                    .foregroundStyle(.secondary)
                                    .frame(width: 20)
                                TextField("Name (optional, e.g. Production)", text: $nameText)
                                    .textFieldStyle(.plain)
                            }
                            .girafanaCardRowPadding()

                            Divider().padding(.leading, Self.fieldDividerInset)

                            HStack(spacing: GirafanaSpacing.m) {
                                Image(systemName: "globe")
                                    .foregroundStyle(.secondary)
                                    .frame(width: 20)
                                TextField("https://grafana.example.com", text: $urlText)
                                    .textFieldStyle(.plain)
                                    .girafanaURLInput()
                                    .onSubmit {
                                        if authMethod == .anonymous && canConnect {
                                            Task { await connect() }
                                        }
                                    }
                            }
                            .girafanaCardRowPadding()
                        }

                        if effectiveAuthMethod != .anonymous {
                            Divider().padding(.leading, Self.fieldDividerInset)

                            if effectiveAuthMethod == .basicAuth {
                                HStack(spacing: GirafanaSpacing.m) {
                                    Image(systemName: "person.fill")
                                        .foregroundStyle(.secondary)
                                        .frame(width: 20)
                                    if let fixedUsername {
                                        Text(fixedUsername)
                                            .foregroundStyle(.secondary)
                                        Spacer(minLength: 0)
                                    } else {
                                        TextField("Username", text: $usernameText)
                                            .textFieldStyle(.plain)
                                            .girafanaCodeInput()
                                    }
                                }
                                .girafanaCardRowPadding()

                                Divider().padding(.leading, Self.fieldDividerInset)
                            }

                            HStack(spacing: GirafanaSpacing.m) {
                                Image(systemName: "key.fill")
                                    .foregroundStyle(.secondary)
                                    .frame(width: 20)
                                SecureField(
                                    effectiveAuthMethod == .basicAuth ? "Password" : "Service Account Token (glsa_...)",
                                    text: $tokenText
                                )
                                .textFieldStyle(.plain)
                                .girafanaCodeInput()
                                .onSubmit {
                                    if canConnect {
                                        Task { await connect() }
                                    }
                                }
                                if tokenText.isEmpty {
                                    Button("Paste") {
                                        if let clip = GirafanaClipboard.read() {
                                            tokenText = clip.trimmingCharacters(in: .whitespacesAndNewlines)
                                        }
                                    }
                                    .buttonStyle(.plain)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(Color.accentColor)
                                }
                            }
                            .girafanaCardRowPadding()
                        }
                    }
                    .girafanaCard()

                    DisclosureGroup(isExpanded: $showAdvancedOptions) {
                        VStack(alignment: .leading, spacing: GirafanaSpacing.m) {
                            Toggle("Trust Self-Signed Certificate", isOn: $allowInvalidTLS)
                                .font(.subheadline)
                                // Signing in leaves the server's own settings as they are.
                                .disabled(serverNeedingSignIn != nil)

                            Divider()

                            HStack {
                                HStack(spacing: GirafanaSpacing.xs) {
                                    Text("Custom HTTP Headers")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                    if !purchases.isPro {
                                        Text("PRO")
                                            .font(.system(.caption2, design: .rounded, weight: .bold))
                                            .girafanaPillPadding(.small)
                                            .background(Color.accentColor.opacity(0.16), in: Capsule())
                                            // Primary text: accent text on its own light tint is under 4.5:1.
                                            .foregroundStyle(Color.primary)
                                    }
                                }
                                Spacer()
                                Button {
                                    if purchases.isPro {
                                        addCloudflareAccessHeaders()
                                    } else {
                                        appState.presentPaywall(for: .customProxyHeaders)
                                    }
                                } label: {
                                    Label("Cloudflare Access", systemImage: "cloud.fill")
                                        .font(.caption2.weight(.semibold))
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                            }

                            ForEach($customHeaders) { $header in
                                CustomHeaderEditorRow(header: $header) {
                                    customHeaders.removeAll { $0.id == header.id }
                                }
                                Divider()
                            }

                            Button {
                                if purchases.isPro {
                                    customHeaders.append(CustomHTTPHeader())
                                } else {
                                    appState.presentPaywall(for: .customProxyHeaders)
                                }
                            } label: {
                                Label("Add Custom Header", systemImage: "plus.circle")
                                    .font(.caption.weight(.semibold))
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(Color.accentColor)
                        }
                        .padding(.top, GirafanaSpacing.m)
                    } label: {
                        let hasAdvancedConfig = allowInvalidTLS || !customHeaders.filter(\.isValid).isEmpty
                        HStack(spacing: GirafanaSpacing.s) {
                            Image(systemName: "network.badge.shield.half.filled")
                                .foregroundStyle(.secondary)
                            Text("Proxy Headers & TLS")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.primary)
                            Text("Configured")
                                .font(.caption2.weight(.semibold))
                                .girafanaPillPadding(.small)
                                .background(Color.accentColor.opacity(0.15), in: Capsule())
                                // Primary text: accent text on its own light tint is under 4.5:1.
                                .foregroundStyle(Color.primary)
                                .opacity(hasAdvancedConfig ? 1 : 0)
                                .accessibilityHidden(!hasAdvancedConfig)
                        }
                        .animation(.easeInOut(duration: 0.15), value: hasAdvancedConfig)
                    }
                    .girafanaCardRowPadding()
                    .girafanaCard()

                    if let errorMessage {
                        HStack(spacing: GirafanaSpacing.s) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.red)
                            Text(errorMessage)
                                .font(.footnote)
                                .foregroundStyle(.red)
                        }
                        .padding(.horizontal, GirafanaSpacing.xxs)
                    }

                    Button {
                        Task { await connect() }
                    } label: {
                        HStack(spacing: GirafanaSpacing.s) {
                            if isConnecting {
                                GirafanaSpinner(size: 14, lineWidth: 2, tint: .white)
                                Text("Connecting…")
                                    .fontWeight(.semibold)
                            } else {
                                Text(serverNeedingSignIn != nil ? "Sign In" : "Connect to Grafana")
                                    .fontWeight(.semibold)
                                Image(systemName: "arrow.right")
                                    .font(.subheadline.weight(.semibold))
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, GirafanaSpacing.xxs)
                    }
                    .buttonStyle(.borderedProminent)
                    .girafanaAccentFill()
                    .controlSize(.large)
                    .disabled(!canConnect)
                    .padding(.top, GirafanaSpacing.xxs)

                    if let server = serverNeedingSignIn {
                        // This server counts toward the free one-server limit, so without Pro the
                        // way to another server is removing this one.
                        let canAddServer = appState.canAddAnotherRealServer(isPro: purchases.isPro)
                        VStack(spacing: GirafanaSpacing.l) {
                            Button(canAddServer ? "Add a Different Server" : "Add Another Server (Pro)") {
                                if canAddServer {
                                    addingDifferentServer = true
                                    resetForm()
                                    formTarget = nil
                                    formStartedFrom = nil
                                } else {
                                    appState.presentPaywall(for: .unlimitedServers)
                                }
                            }
                            .foregroundStyle(Color.accentColor)

                            Button("Remove This Server", role: .destructive) {
                                confirmRemove = true
                            }
                            .foregroundStyle(.red)
                            .confirmationDialog(
                                "Remove \(server.displayName)?",
                                isPresented: $confirmRemove,
                                titleVisibility: .visible
                            ) {
                                Button("Remove from All Devices", role: .destructive) {
                                    resetForm()
                                    Task { await appState.deleteServer(id: server.id) }
                                }
                                Button("Cancel", role: .cancel) {}
                            } message: {
                                Text("This server will be removed from all your devices, including any where you’re signed in.")
                            }
                        }
                        .buttonStyle(.plain)
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .disabled(isConnecting)
                    }

                    Button {
                        Task { await appState.activateDemoServer() }
                    } label: {
                        HStack(spacing: GirafanaSpacing.s) {
                            Image(systemName: "sparkles")
                                .font(.subheadline.weight(.semibold))
                            Text("Try Offline Demo")
                                .fontWeight(.semibold)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, GirafanaSpacing.xxs)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .disabled(isConnecting)

                    HStack(alignment: .top, spacing: GirafanaSpacing.s) {
                        Image(systemName: "lock.shield")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.top, GirafanaSpacing.xxxs)
                        Text("Create a Viewer token in Grafana under Administration → Service Accounts, or use Basic Auth. Credentials and proxy headers stay locally in your Apple Keychain.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, GirafanaSpacing.xxs)

                    Text("Girafana is an independent client for Grafana® OSS. Not affiliated with, endorsed by, or sponsored by Grafana Labs.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                        .padding(.top, GirafanaSpacing.xxs)
                }
            }
            .frame(maxWidth: GirafanaSpacing.readableWidth)
            .girafanaPageMargins()
            .padding(.bottom, GirafanaSpacing.xxxl)
            .frame(maxWidth: .infinity)
        }
        .background(Color.girafanaGroupedBackground)
        .girafanaDismissKeyboardOnScroll()
        .task(id: serverNeedingSignIn.map(SignInTarget.init)) {
            let target = serverNeedingSignIn.map(SignInTarget.init)
            guard formTarget != target else { return }
            resetForm()
            formTarget = nil
            formStartedFrom = nil
            // The certificate setting comes with the server, and so may its headers.
            if let server = serverNeedingSignIn {
                prefill(for: server)
            }
        }
    }

    private func resetForm() {
        urlText = ""
        tokenText = ""
        usernameText = ""
        customHeaders = []
        allowInvalidTLS = false
        errorMessage = nil
    }

    /// Fills the form in for a server that needs signing in to, from one reading of this device's
    /// credentials: the headers shown are the ones the sign-in compares against later.
    private func prefill(for server: ServerProfile) {
        let stored = appState.storedCredentials(for: server.id)
        formTarget = SignInTarget(server)
        formStartedFrom = stored
        allowInvalidTLS = server.allowInvalidTLS
        customHeaders = stored.headers.map { CustomHTTPHeader(name: $0.name, value: $0.value) }
    }

    private func addCloudflareAccessHeaders() {
        let existingNames = Set(customHeaders.map { $0.trimmedName.lowercased() })
        if !existingNames.contains("cf-access-client-id") {
            customHeaders.append(CustomHTTPHeader(name: "CF-Access-Client-Id", value: ""))
        }
        if !existingNames.contains("cf-access-client-secret") {
            customHeaders.append(CustomHTTPHeader(name: "CF-Access-Client-Secret", value: ""))
        }
    }

    private func connect() async {
        isConnecting = true
        errorMessage = nil
        defer { isConnecting = false }
        do {
            if let server = serverNeedingSignIn {
                // The form was filled in for a server, or an address, that iCloud has since
                // replaced; the form starts over for the new one.
                guard let target = formTarget, let startedFrom = formStartedFrom, SignInTarget(server) == target else {
                    resetForm()
                    prefill(for: server)
                    return
                }
                try await appState.signInToSyncedServer(
                    target: target,
                    startedFrom: startedFrom,
                    secret: tokenText,
                    username: fixedUsername == nil ? usernameText : nil,
                    customHeaders: customHeaders
                )
                return
            }
            // The server this form was signing in to is gone (removed on another device, say).
            // The form starts over rather than adding what's in it as a new server.
            guard formTarget == nil else {
                resetForm()
                formTarget = nil
                formStartedFrom = nil
                return
            }
            _ = try await appState.connect(
                baseURL: urlText,
                token: tokenText,
                name: nameText,
                authMethod: authMethod,
                username: authMethod == .basicAuth ? usernameText : nil,
                customHeaders: customHeaders,
                allowInvalidTLS: allowInvalidTLS
            )
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
