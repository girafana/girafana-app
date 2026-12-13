import SwiftUI

/// Server, wallboard and display settings. Servers come from the other apps through iCloud and are
/// signed in to here, because their tokens don't reach a TV; the TV picks which one it shows.
struct TVSettingsView: View {
    @Environment(AppState.self) private var appState
    @Environment(PurchaseManager.self) private var purchases
    @State private var formMode: TVServerFormView.Mode?

    var body: some View {
        NavigationStack {
            Form {
                serverSection
                wallboardSection
                displaySection
                iCloudSection
                proSection
            }
            // Rows that do something read like the rows beside them, not in the accent colour.
            .tint(.primary)
        }
        .fullScreenCover(item: $formMode) { mode in
            TVServerFormView(mode: mode)
        }
    }

    // MARK: Server

    @ViewBuilder
    private var serverSection: some View {
        Section {
            ForEach(appState.servers) { server in
                let needsSignIn = !CredentialStore.shared.hasCredentials(for: server)
                Button {
                    if needsSignIn {
                        // Your own servers on Apple TV are Pro.
                        if purchases.isPro {
                            formMode = .signIn(server)
                        } else {
                            appState.presentPaywall(for: .appleTV)
                        }
                    } else if server.id != appState.activeServerID {
                        Task { await appState.switchServer(to: server.id) }
                    }
                } label: {
                    HStack(spacing: GirafanaTVSpacing.m) {
                        Circle()
                            .fill(server.color.swiftUIColor)
                            .frame(width: 18, height: 18)
                        Text(server.displayName)
                        Spacer()
                        if needsSignIn {
                            Text("Sign In")
                                .foregroundStyle(.secondary)
                        } else if server.id == appState.activeServerID {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
            Button {
                if purchases.isPro {
                    formMode = .new
                } else {
                    appState.presentPaywall(for: .appleTV)
                }
            } label: {
                Label("Add Server", systemImage: "plus")
            }
            if appState.isDemoActive {
                Button("Leave the Demo") {
                    Task { await appState.exitDemoMode() }
                }
            }
        } header: {
            Text("Servers")
        } footer: {
            Text("Servers you add in Girafana on your iPhone, iPad, or Mac appear here through iCloud Sync. Sign in to each server once on this Apple TV.")
        }
    }

    // MARK: Wallboard

    private var wallboardSection: some View {
        Section("Wallboard") {
            Picker("Switch Dashboards", selection: Binding(
                get: { appState.rotationPrefs.interval },
                set: { appState.setRotationInterval($0) }
            )) {
                ForEach(RotationInterval.allCases) { interval in
                    Text(interval.longLabel).tag(interval)
                }
            }

            Picker("Show", selection: Binding(
                get: { appState.rotationPrefs.scope },
                set: { scope in
                    var prefs = appState.rotationPrefs
                    prefs.scope = scope
                    appState.updateRotationPreferences(prefs)
                }
            )) {
                ForEach(RotationScope.allCases) { scope in
                    Text(scope.rawValue).tag(scope)
                }
            }

            Picker("Tall Dashboards", selection: Binding(
                get: { appState.rotationPrefs.scroll },
                set: { scroll in
                    var prefs = appState.rotationPrefs
                    prefs.scroll = scroll
                    appState.updateRotationPreferences(prefs)
                }
            )) {
                ForEach(WallboardScroll.allCases) { scroll in
                    Text(scroll.label).tag(scroll)
                }
            }
        }
    }

    // MARK: Display

    private var displaySection: some View {
        Section("Display") {
            Picker("Text Size", selection: displayBinding(\.scale)) {
                ForEach(DisplayScale.allCases) { Text($0.rawValue).tag($0) }
            }
            Picker("Density", selection: displayBinding(\.density)) {
                ForEach(DashboardDensity.allCases) { Text($0.rawValue).tag($0) }
            }
            Picker("Columns", selection: displayBinding(\.columns)) {
                ForEach(ColumnOverride.allCases) { Text($0.rawValue).tag($0) }
            }
            Picker("Appearance", selection: displayBinding(\.appearance)) {
                ForEach(AppearanceMode.allCases) { Text($0.rawValue).tag($0) }
            }
            Toggle("Stat Sparklines", isOn: displayBinding(\.showStatSparklines))
        }
    }

    private func displayBinding<Value>(_ keyPath: WritableKeyPath<DisplayPreferences, Value>) -> Binding<Value> {
        Binding(
            get: { appState.displayPrefs[keyPath: keyPath] },
            set: { newValue in
                var prefs = appState.displayPrefs
                prefs[keyPath: keyPath] = newValue
                appState.updateDisplayPreferences(prefs)
            }
        )
    }

    // MARK: iCloud

    private var iCloudSection: some View {
        Section {
            Toggle("iCloud Sync", isOn: Binding(
                get: { appState.isICloudSyncEnabled },
                set: { appState.setICloudSyncEnabled($0) }
            ))
            if appState.isICloudSyncEnabled {
                Button {
                    Task { await appState.syncICloudNow() }
                } label: {
                    HStack {
                        Text("Sync Now")
                        Spacer()
                        if appState.isSyncingICloud {
                            GirafanaSpinner(size: 28)
                        } else if let date = appState.lastICloudSyncDate {
                            Text("Last synced \(date.formatted(date: .omitted, time: .shortened))")
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .disabled(appState.isSyncingICloud)
            }
        } header: {
            Text("iCloud")
        }
    }

    // MARK: Pro

    private var proSection: some View {
        Section {
            if purchases.isPro {
                Label("Girafana Pro is unlocked", systemImage: "checkmark.seal.fill")
            } else {
                Button("Unlock Girafana Pro") {
                    appState.presentPaywall(for: .appleTV)
                }
            }
            Button {
                Task { _ = await purchases.restorePurchases() }
            } label: {
                HStack {
                    Text("Restore Purchases")
                    if purchases.isRestoring {
                        Spacer()
                        GirafanaSpinner(size: 28)
                    }
                }
            }
            .disabled(purchases.isRestoring)
        } header: {
            Text("Girafana Pro")
        } footer: {
            Text("With Pro, the wallboard rotates through your dashboards on its own. One purchase works on all your devices.")
        }
    }
}
