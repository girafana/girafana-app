import SwiftUI

/// The alerts firing right now on every server, readable from across the room.
struct TVAlertsView: View {
    @Environment(AppState.self) private var appState

    private var alerts: [(server: ServerProfile, alert: GrafanaActiveAlert)] {
        appState.allActiveAlerts.sorted { lhs, rhs in
            let lhsRank = severityRank(lhs.alert.severity)
            let rhsRank = severityRank(rhs.alert.severity)
            if lhsRank != rhsRank { return lhsRank < rhsRank }
            return (lhs.alert.startsAt ?? .distantPast) > (rhs.alert.startsAt ?? .distantPast)
        }
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: GirafanaTVSpacing.cardGap) {
                ForEach(appState.tvUnreachableAlertSources, id: \.server.id) { entry in
                    Label(
                        entry.sources.contains(AlertsSnapshot.needsSignInSource)
                            ? "Can’t check alerts from \(entry.server.displayName). Sign in on this Apple TV."
                            : "Couldn’t load \(entry.sources.joined(separator: " and ")) alerts from \(entry.server.displayName). Some may be missing.",
                        systemImage: "exclamationmark.triangle.fill"
                    )
                    .font(.callout)
                    .foregroundStyle(SemanticColor.orange.swiftUIColor)
                }

                if alerts.isEmpty, appState.tvAlertStatusUnknown, !appState.isLoadingAlerts {
                    ContentUnavailableView {
                        Label("Couldn’t Check All Alerts", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text("Alerts may be firing that aren’t shown here.")
                    }
                    .frame(maxWidth: .infinity, minHeight: 500)
                } else if alerts.isEmpty {
                    ContentUnavailableView {
                        Label("No Firing Alerts", systemImage: "checkmark.seal")
                    } description: {
                        if appState.isLoadingAlerts {
                            Text("Checking…")
                        } else {
                            Text("Checked at \(appState.alertsSnapshot.fetchedAt.formatted(date: .omitted, time: .shortened)).")
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 500)
                } else {
                    ForEach(alerts, id: \.alert.id) { entry in
                        TVAlertRow(
                            alert: entry.alert,
                            serverName: appState.hasMultipleServers ? entry.server.displayName : nil
                        )
                    }
                }
            }
            .padding(.vertical, GirafanaTVSpacing.pageVertical)
        }
        .task {
            await appState.refreshAlerts(announceNew: false, force: false)
        }
    }

    private func severityRank(_ severity: AlertSeverity) -> Int {
        switch severity {
        case .critical: 0
        case .warning: 1
        case .info: 2
        }
    }
}

extension AppState {
    /// Alert sources the last check couldn't reach, per server, including servers nobody has signed
    /// in to on this TV. Their alerts are missing because nobody could ask, not because they
    /// resolved.
    var tvUnreachableAlertSources: [(server: ServerProfile, sources: [String])] {
        servers.compactMap { server in
            let snapshot = alertsByServer[server.id]
                ?? (server.id == activeServerID ? alertsSnapshot : nil)
            guard let failed = snapshot?.failedSources, !failed.isEmpty else { return nil }
            return (server, failed.sorted())
        }
    }

    /// The TV can't vouch for the alert count: a source failed, or the last check of the active
    /// server is over five minutes old although the TV checks every minute.
    var tvAlertStatusUnknown: Bool {
        if !tvUnreachableAlertSources.isEmpty { return true }
        if isDemoActive { return false }
        let snapshot = activeServerID.flatMap { alertsByServer[$0] } ?? alertsSnapshot
        return Date().timeIntervalSince(snapshot.fetchedAt) > 300
    }
}

private struct TVAlertRow: View {
    let alert: GrafanaActiveAlert
    let serverName: String?
    @FocusState private var isFocused: Bool

    var body: some View {
        HStack(alignment: .top, spacing: GirafanaTVSpacing.l) {
            Capsule()
                .fill(alert.severity.color.swiftUIColor)
                .frame(width: 8)

            VStack(alignment: .leading, spacing: GirafanaTVSpacing.sm) {
                HStack(spacing: GirafanaTVSpacing.s) {
                    Text(alert.severity.label)
                        .font(.caption.weight(.bold))
                        .foregroundStyle(alert.severity.color.swiftUIColor)
                    Text(alert.name)
                        .font(.headline)
                        .lineLimit(2)
                }
                if !alert.summary.isEmpty {
                    Text(alert.summary)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                }
                HStack(spacing: GirafanaTVSpacing.s) {
                    if let serverName {
                        Text(serverName)
                    }
                    if let startsAt = alert.startsAt {
                        if serverName != nil { Text("·") }
                        Text("Firing for \(startsAt, style: .relative)")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(GirafanaTVSpacing.cardPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .girafanaCard()
        // Rows take focus so the remote can scroll a long list.
        .focusable()
        .focused($isFocused)
        .scaleEffect(isFocused ? 1.02 : 1)
        .shadow(color: .black.opacity(isFocused ? 0.3 : 0), radius: 16, y: 8)
        .animation(.easeOut(duration: 0.15), value: isFocused)
    }
}
