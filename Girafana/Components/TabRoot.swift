import SwiftUI

extension View {
    /// The header of every top-level screen (Dashboards, Alerts, Logs, Settings): the tab's own
    /// name as the title (large with the tab bar, inline beside the sidebar) and, with the tab bar,
    /// the server switcher on the leading side. Screens add at most one trailing action of their
    /// own. Beside the sidebar the servers are in the sidebar.
    func girafanaTabRoot(_ title: String) -> some View {
        modifier(TabRootModifier(title: title))
    }
}

private struct TabRootModifier: ViewModifier {
    let title: String
    @Environment(AppState.self) private var appState
    /// By layout, not size class: the iPad's dashboard list column is compact but sits beside the
    /// sidebar; an iPad in a narrow window and a wide iPhone in landscape both have the tab bar.
    @Environment(\.girafanaUsesTabBar) private var usesTabBar

    func body(content: Content) -> some View {
        #if os(iOS)
        content
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(usesTabBar ? .large : .inline)
            .toolbar {
                if usesTabBar && (appState.hasMultipleServers || appState.isDemoActive) {
                    ToolbarItem(placement: .topBarLeading) {
                        ServerSwitcherMenu()
                    }
                }
            }
        #else
        content
            .navigationTitle(title)
        #endif
    }
}
