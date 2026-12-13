import SwiftUI

/// The dashboards of the active server, favorites first, and the button that starts the wallboard.
struct TVDashboardsView: View {
    @Environment(AppState.self) private var appState
    @Environment(PurchaseManager.self) private var purchases

    private let columns = Array(repeating: GridItem(.flexible(), spacing: GirafanaTVSpacing.cardGap, alignment: .top), count: 4)

    private var sortedDashboards: [DashboardSummary] {
        let favorites = appState.favorites
        return appState.dashboards.enumerated()
            .sorted { lhs, rhs in
                let lhsFavorite = favorites.contains(lhs.element.uid)
                let rhsFavorite = favorites.contains(rhs.element.uid)
                if lhsFavorite != rhsFavorite { return lhsFavorite }
                return lhs.offset < rhs.offset
            }
            .map(\.element)
    }

    private var rotationSummary: String {
        let count = appState.rotationPlaylist.count
        let scope = appState.rotationPrefs.scope == .favorites && appState.rotationPlaylist.count < appState.dashboards.count
            ? "\(count) \(count == 1 ? "favorite" : "favorites")"
            : "\(count) \(count == 1 ? "dashboard" : "dashboards")"
        return "\(scope), \(appState.rotationPrefs.interval.label) each"
    }

    /// VoiceOver reads "30s" as a word, so it hears the unit written out.
    private var rotationSummaryForVoiceOver: String {
        rotationSummary.replacingOccurrences(
            of: appState.rotationPrefs.interval.label,
            with: Duration.seconds(appState.rotationPrefs.interval.rawValue)
                .formatted(.units(allowed: [.minutes, .seconds], width: .wide))
        )
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: GirafanaTVSpacing.sectionGap) {
                if appState.tvShowsServerWithoutPro(isPro: purchases.isPro) {
                    Button {
                        appState.presentPaywall(for: .appleTV)
                    } label: {
                        Label("Your own servers on Apple TV need Girafana Pro", systemImage: "exclamationmark.triangle.fill")
                    }
                }

                header

                if appState.dashboards.isEmpty {
                    if appState.isLoadingDashboards {
                        GirafanaLoadingView("Loading dashboards…", size: 48)
                            .frame(maxWidth: .infinity, minHeight: 400)
                    } else {
                        ContentUnavailableView {
                            Label("No Dashboards", systemImage: "rectangle.grid.2x2")
                        } description: {
                            Text(appState.lastError ?? "This server has no dashboards you have access to.")
                        } actions: {
                            Button("Try Again") {
                                Task { await appState.refreshAll() }
                            }
                        }
                        .frame(maxWidth: .infinity, minHeight: 400)
                    }
                } else {
                    LazyVGrid(columns: columns, spacing: GirafanaTVSpacing.cardGap) {
                        ForEach(sortedDashboards) { dashboard in
                            dashboardCard(dashboard)
                        }
                    }
                }
            }
            .padding(.vertical, GirafanaTVSpacing.pageVertical)
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: GirafanaTVSpacing.xl) {
            VStack(alignment: .leading, spacing: GirafanaTVSpacing.xs) {
                HStack(spacing: GirafanaTVSpacing.s) {
                    if let server = appState.activeServer {
                        Circle()
                            .fill(server.color.swiftUIColor)
                            .frame(width: 18, height: 18)
                        Text(server.displayName)
                            .font(.title3.weight(.semibold))
                    }
                }
                if !appState.dashboards.isEmpty {
                    Text(rotationSummary)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel(rotationSummaryForVoiceOver)
                }
            }

            Spacer(minLength: 0)

            Button {
                startWallboard()
            } label: {
                Label("Start Wallboard", systemImage: "play.rectangle.fill")
            }
            .disabled(appState.rotationPlaylist.isEmpty)
        }
    }

    private func dashboardCard(_ dashboard: DashboardSummary) -> some View {
        let isFavorite = appState.favorites.contains(dashboard.uid)
        return Button {
            open(dashboard)
        } label: {
            VStack(alignment: .leading, spacing: GirafanaTVSpacing.s) {
                HStack {
                    Image(systemName: dashboard.iconName)
                        .font(.title3)
                        .foregroundStyle(Color.accentColor)
                    Spacer()
                    if isFavorite {
                        Image(systemName: "star.fill")
                            .font(.callout)
                            .foregroundStyle(.yellow)
                            .accessibilityLabel("Favorite")
                    }
                }
                Text(dashboard.title)
                    .font(.headline)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                if let folder = dashboard.folderTitle, !folder.isEmpty {
                    Text(folder)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 190, alignment: .topLeading)
            .padding(GirafanaTVSpacing.cardPadding)
        }
        .buttonStyle(.card)
        .contextMenu {
            Button {
                appState.toggleFavorite(uid: dashboard.uid)
            } label: {
                Label(
                    isFavorite ? "Remove from Favorites" : "Add to Favorites",
                    systemImage: isFavorite ? "star.slash" : "star"
                )
            }
        }
    }

    private func open(_ dashboard: DashboardSummary) {
        appState.stopRotation()
        appState.activeDashboardUID = dashboard.uid
        appState.isWallboardMode = true
    }

    private func startWallboard() {
        guard appState.canUseWallboardRotation(isPro: purchases.isPro) else {
            appState.presentPaywall(for: .wallboardRotation)
            return
        }
        appState.startRotation()
        appState.isWallboardMode = true
    }
}

extension AppState {
    /// One of your own servers is on screen without Pro: Pro lapsed, or the server was signed in to
    /// before Apple TV needed Pro. It keeps working with a notice rather than going blank on a wall.
    func tvShowsServerWithoutPro(isPro: Bool) -> Bool {
        !isPro && activeServer.map { !$0.isDemo } == true
    }
}
