import SwiftUI

/// Girafana on Apple TV: a wallboard for the dashboards of a server set up on another device.
@main
struct GirafanaTVApp: App {
    @State private var appState = AppState()
    @State private var purchaseManager = PurchaseManager.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            TVRootView()
                .environment(appState)
                .environment(purchaseManager)
                .preferredColorScheme(appState.displayPrefs.appearance.colorScheme)
                .onAppear {
                    purchaseManager.start()
                    appState.startICloudSync()
                }
                .onChange(of: scenePhase) { _, phase in
                    guard phase == .active else { return }
                    Task {
                        await appState.syncICloudNow()
                        await appState.refreshActiveServerConnectionHashIfNeeded()
                        if appState.isConfigured {
                            await appState.refreshAlerts(announceNew: false, force: false)
                        }
                    }
                }
        }
    }
}

enum TVTab: Hashable {
    case dashboards
    case alerts
    case settings
}

struct TVRootView: View {
    @Environment(AppState.self) private var appState
    @Environment(PurchaseManager.self) private var purchases
    #if DEBUG
    @State private var debugShowsServerForm = false
    #endif

    var body: some View {
        @Bindable var state = appState
        Group {
            if appState.isConfigured {
                TVMainView()
            } else {
                TVWelcomeView()
            }
        }
        .fullScreenCover(item: $state.paywallRequest) { request in
            PaywallView(highlightedFeature: request.feature)
                .environment(purchases)
        }
        #if DEBUG
        .fullScreenCover(isPresented: $debugShowsServerForm) {
            TVServerFormView(mode: .new)
        }
        .task {
            debugShowsServerForm = TVDebugLaunch.sheet == "addServer"
            if TVDebugLaunch.demo, !appState.isDemoActive {
                await appState.activateDemoServer()
            }
            if TVDebugLaunch.sheet == "paywall" {
                appState.presentPaywall(for: .appleTV)
            }
        }
        #endif
    }
}

#if DEBUG
/// The tvOS Simulator can't be clicked from a script, so screenshots start from launch arguments:
/// `-GirafanaTVDemo YES`, `-GirafanaTVWallboard YES`, `-GirafanaTVTab alerts|settings`,
/// `-GirafanaTVSheet paywall|addServer`, `-GirafanaTVScroll smooth|steps|off` (not saved).
enum TVDebugLaunch {
    static var demo: Bool { UserDefaults.standard.bool(forKey: "GirafanaTVDemo") }
    static var wallboard: Bool { UserDefaults.standard.bool(forKey: "GirafanaTVWallboard") }
    static var sheet: String? { UserDefaults.standard.string(forKey: "GirafanaTVSheet") }
    static var scroll: WallboardScroll? {
        UserDefaults.standard.string(forKey: "GirafanaTVScroll").flatMap(WallboardScroll.init(rawValue:))
    }
    static var tab: TVTab? {
        switch UserDefaults.standard.string(forKey: "GirafanaTVTab") {
        case "alerts": .alerts
        case "settings": .settings
        case "dashboards": .dashboards
        default: nil
        }
    }
}
#endif

struct TVMainView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.scenePhase) private var scenePhase
    @State private var tab: TVTab = .dashboards

    private var alertsTabTitle: String {
        let firing = appState.firingAlertCount
        return firing > 0 ? "Alerts (\(firing))" : "Alerts"
    }

    var body: some View {
        @Bindable var state = appState
        TabView(selection: $tab) {
            Tab("Dashboards", systemImage: "rectangle.grid.2x2", value: TVTab.dashboards) {
                TVDashboardsView()
            }
            // tvOS tabs have no badges, so the firing count goes in the title.
            Tab(alertsTabTitle, systemImage: "bell", value: TVTab.alerts) {
                TVAlertsView()
            }
            Tab("Settings", systemImage: "gearshape", value: TVTab.settings) {
                TVSettingsView()
            }
        }
        .fullScreenCover(isPresented: $state.isWallboardMode) {
            TVWallboardView()
        }
        .task(id: appState.activeServerID) {
            await appState.refreshAll()
            #if DEBUG
            if let debugTab = TVDebugLaunch.tab { tab = debugTab }
            if let scroll = TVDebugLaunch.scroll { appState.rotationPrefs.scroll = scroll }
            if TVDebugLaunch.wallboard, !appState.isWallboardMode, !appState.dashboards.isEmpty {
                appState.startRotation()
                appState.isWallboardMode = true
            }
            #endif
        }
        .task(id: scenePhase == .active) {
            // Firing alerts show on every screen, so they're checked every minute while the app is
            // in front. Coming back to the front checks them at once (see GirafanaTVApp).
            guard scenePhase == .active else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                guard !Task.isCancelled else { break }
                await appState.refreshAlerts(announceNew: false, force: true)
            }
        }
    }
}
