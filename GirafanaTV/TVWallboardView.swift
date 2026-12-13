import SwiftUI
import UIKit

/// A dashboard full screen. While it rotates the screen is only looked at: swipes switch dashboards,
/// Play/Pause pauses, and Menu leaves. Paused or not rotating, the panels take focus so the remote
/// can scroll through them.
struct TVWallboardView: View {
    @Environment(AppState.self) private var appState
    @Environment(PurchaseManager.self) private var purchases
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    @State private var showingPaywall = false
    /// The remote hint shows for a few seconds after rotation starts or resumes. The header
    /// redraws every second for its countdown, which also takes the hint away.
    @State private var remoteHintUntil: Date?
    @FocusState private var isRemoteTargetFocused: Bool

    private var summary: DashboardSummary? {
        if let uid = appState.activeDashboardUID,
           let match = appState.dashboards.first(where: { $0.uid == uid })
        {
            return match
        }
        return appState.rotationPlaylist.first
    }

    /// Rotating and not paused: nothing on screen takes focus except the remote target.
    private var isLive: Bool {
        appState.isRotating && !appState.isRotationPaused
    }

    /// Switching dashboards loads the next one fresh, so only a board that stays on one dashboard
    /// for a minute or longer (paused, not rotating, rotating slowly or through one dashboard)
    /// needs its panels reloaded on a timer.
    private var needsTimedRefresh: Bool {
        !isLive || appState.rotationPrefs.interval.rawValue > 60 || appState.rotationPlaylist.count < 2
    }

    var body: some View {
        VStack(spacing: 0) {
            TVWallboardHeader(
                summary: summary,
                isLive: isLive,
                remoteHintUntil: remoteHintUntil,
                onPrevious: { appState.advanceRotation(step: -1) },
                onPlayPause: playPause,
                onNext: { appState.advanceRotation(step: 1) }
            )

            if let summary {
                DashboardDetailView(summary: summary, serverID: appState.activeServerID)
                    .id(summary.uid)
                    .environment(\.girafanaPanelFocusEnabled, !isLive)
                    .disabled(isLive)
            } else {
                ContentUnavailableView(
                    "No Dashboards",
                    systemImage: "rectangle.grid.2x2",
                    description: Text("This server has no dashboards to show.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Color.girafanaGroupedBackground.ignoresSafeArea())
        .overlay {
            if isLive {
                // Takes the remote while the wallboard rotates.
                Color.clear
                    .contentShape(Rectangle())
                    .focusable()
                    .focusEffectDisabled()
                    .focused($isRemoteTargetFocused)
                    .onMoveCommand { direction in
                        switch direction {
                        case .left: appState.advanceRotation(step: -1)
                        case .right: appState.advanceRotation(step: 1)
                        default: break
                        }
                    }
                    .onTapGesture { playPause() }
                    .onAppear { isRemoteTargetFocused = true }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(summary.map { "\($0.title), rotating" } ?? "Wallboard, rotating")
                    .accessibilityHint("Swipe left or right to switch dashboards. Press Play/Pause to pause rotation.")
                    .accessibilityAction(named: "Pause Rotation") { playPause() }
                    .accessibilityAction(named: "Next Dashboard") { appState.advanceRotation(step: 1) }
                    .accessibilityAction(named: "Previous Dashboard") { appState.advanceRotation(step: -1) }
            }
        }
        .onPlayPauseCommand { playPause() }
        .onExitCommand { close() }
        .onChange(of: isLive) { _, live in
            if live { showRemoteHint() }
        }
        .task(id: scenePhase == .active) {
            // Grafana's own dashboards refresh themselves; a wallboard that sits on one dashboard
            // reloads its panels every minute, and stops while the app isn't in front.
            guard scenePhase == .active else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                guard !Task.isCancelled else { break }
                if needsTimedRefresh {
                    appState.triggerActiveRefresh()
                }
            }
        }
        .onChange(of: scenePhase) { _, phase in
            // The screen stays on, and the dashboards rotate, only while the wallboard is in front.
            UIApplication.shared.isIdleTimerDisabled = phase == .active
            appState.isRotationSuspended = phase != .active
            if phase == .active {
                appState.triggerActiveRefresh()
            }
        }
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = scenePhase == .active
            appState.isRotationSuspended = scenePhase != .active
            if isLive { showRemoteHint() }
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            appState.isRotationSuspended = false
            appState.stopRotation()
        }
        .fullScreenCover(isPresented: $showingPaywall) {
            PaywallView(highlightedFeature: .wallboardRotation)
                .environment(purchases)
        }
    }

    private func showRemoteHint() {
        isRemoteTargetFocused = true
        remoteHintUntil = Date().addingTimeInterval(6)
    }

    private func playPause() {
        if appState.isRotating {
            appState.togglePauseRotation()
        } else if appState.canUseWallboardRotation(isPro: purchases.isPro) {
            appState.startRotation()
        } else {
            showingPaywall = true
        }
    }

    private func close() {
        appState.stopRotation()
        appState.isWallboardMode = false
        dismiss()
    }
}

/// Title, server, firing alerts, rotation progress and a clock along the top of the wallboard.
private struct TVWallboardHeader: View {
    @Environment(AppState.self) private var appState
    @Environment(PurchaseManager.self) private var purchases

    let summary: DashboardSummary?
    let isLive: Bool
    let remoteHintUntil: Date?
    let onPrevious: () -> Void
    let onPlayPause: () -> Void
    let onNext: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: GirafanaTVSpacing.xl) {
                VStack(alignment: .leading, spacing: GirafanaTVSpacing.xs) {
                    Text(summary?.title ?? "Girafana")
                        .font(.title3.weight(.bold))
                        .lineLimit(1)
                    HStack(spacing: GirafanaTVSpacing.sm) {
                        if let server = appState.activeServer {
                            Circle()
                                .fill(server.color.swiftUIColor)
                                .frame(width: 14, height: 14)
                            Text(server.displayName)
                        }
                        if let folder = summary?.folderTitle, !folder.isEmpty {
                            Text("·")
                            Text(folder)
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }

                Spacer(minLength: 0)

                if appState.firingAlertCount > 0 {
                    Label("\(appState.firingAlertCount) firing", systemImage: "bell.badge.fill")
                        .font(.callout.weight(.semibold))
                        .padding(.horizontal, GirafanaTVSpacing.m)
                        .padding(.vertical, GirafanaTVSpacing.sm)
                        .background(SemanticColor.red.swiftUIColor, in: Capsule())
                        .foregroundStyle(.white)
                }

                if appState.tvShowsServerWithoutPro(isPro: purchases.isPro) {
                    Label("Girafana Pro needed", systemImage: "lock.fill")
                        .font(.callout.weight(.semibold))
                        .padding(.horizontal, GirafanaTVSpacing.m)
                        .padding(.vertical, GirafanaTVSpacing.sm)
                        .background(.regularMaterial, in: Capsule())
                }

                // No pill would read as "all clear" while the alerts can't be checked.
                if appState.tvAlertStatusUnknown {
                    Label(
                        appState.firingAlertCount > 0 ? "Couldn’t check all alerts" : "Couldn’t check alerts",
                        systemImage: "exclamationmark.triangle.fill"
                    )
                    .font(.callout.weight(.semibold))
                    .padding(.horizontal, GirafanaTVSpacing.m)
                    .padding(.vertical, GirafanaTVSpacing.sm)
                    .background(SemanticColor.orange.swiftUIColor, in: Capsule())
                    .foregroundStyle(.black)
                }

                if appState.isRotating {
                    rotationStatus
                }

                if !isLive {
                    controls
                }

                TimelineView(.everyMinute) { context in
                    Text(context.date, format: .dateTime.hour().minute())
                        .font(.title3.weight(.semibold).monospacedDigit())
                }
            }
            .padding(.bottom, GirafanaTVSpacing.s)

            if appState.isRotating {
                ZStack(alignment: .leading) {
                    Rectangle().fill(Color.accentColor.opacity(0.18))
                    Rectangle()
                        .fill(appState.isRotationPaused ? SemanticColor.orange.swiftUIColor : Color.accentColor)
                        .scaleEffect(x: max(0.001, appState.rotationProgress), y: 1, anchor: .leading)
                        .animation(.linear(duration: 0.9), value: appState.rotationSecondsRemaining)
                }
                .frame(height: 6)
                .clipShape(Capsule())
            }
        }
    }

    private var rotationStatus: some View {
        VStack(alignment: .trailing, spacing: GirafanaTVSpacing.xxs) {
            if let position = appState.rotationCurrentPosition {
                Text("\(position.index) of \(position.total)")
                    .font(.callout.weight(.semibold).monospacedDigit())
            }
            Group {
                if isLive, let remoteHintUntil, remoteHintUntil > Date() {
                    Text("Swipe to switch · Play/Pause to pause")
                } else if appState.isRotationPaused {
                    Text("Rotation paused")
                } else {
                    Text("Next in \(appState.rotationSecondsRemaining)s")
                        .monospacedDigit()
                        .accessibilityLabel(
                            "Next in \(Duration.seconds(appState.rotationSecondsRemaining).formatted(.units(allowed: [.seconds], width: .wide)))"
                        )
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    private var controls: some View {
        HStack(spacing: GirafanaTVSpacing.m) {
            Button(action: onPrevious) {
                Image(systemName: "backward.end.fill")
            }
            .accessibilityLabel("Previous Dashboard")

            Button(action: onPlayPause) {
                Image(systemName: "play.fill")
            }
            .accessibilityLabel(appState.isRotating ? "Resume Rotation" : "Start Rotation")

            Button(action: onNext) {
                Image(systemName: "forward.end.fill")
            }
            .accessibilityLabel("Next Dashboard")
        }
    }
}
