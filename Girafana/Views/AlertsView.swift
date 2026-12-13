import SwiftUI
import UserNotifications
#if os(macOS)
import AppKit
#endif

struct AlertsView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.scenePhase) private var scenePhase
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var ruleFilter: RuleFilter = .all
    @State private var inspectedAlert: GrafanaActiveAlert?
    @State private var notificationHint: String?
    @State private var showOpenSettingsAction = false
    @State private var notificationStatus: UNAuthorizationStatus = .notDetermined
    @State private var isUpdatingNotifications = false
    @State private var awaitingSettingsReturn = false
    @State private var searchText = ""
    @State private var expandedAlertGroups: Set<String> = []

    private var isWideLayout: Bool {
        #if os(macOS)
        return true
        #else
        return horizontalSizeClass == .regular
        #endif
    }

    enum RuleFilter: String, CaseIterable, Identifiable {
        case all = "All"
        case firing = "Firing"
        case healthy = "Normal"
        var id: String { rawValue }
    }

    private var snapshot: AlertsSnapshot { appState.alertsSnapshot }

    private var trimmedSearch: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func matchesSearch(_ fields: String...) -> Bool {
        let query = trimmedSearch
        guard !query.isEmpty else { return true }
        return fields.contains { $0.localizedCaseInsensitiveContains(query) }
    }

    private var visibleAlerts: [GrafanaActiveAlert] {
        guard !trimmedSearch.isEmpty else { return snapshot.activeAlerts }
        return snapshot.activeAlerts.filter { alert in
            matchesSearch(alert.name, alert.summary, alert.source)
                || alert.labels.values.contains { matchesSearch($0) }
        }
    }

    private func filteredRules(_ rules: [AlertRuleItem]) -> [AlertRuleItem] {
        rules.filter { rule in
            let stateMatches: Bool
            switch ruleFilter {
            case .all: stateMatches = true
            case .firing: stateMatches = rule.state != .inactive
            case .healthy: stateMatches = rule.state == .inactive
            }
            return stateMatches && matchesSearch(rule.name, rule.group, rule.source)
        }
    }

    /// Active alerts that share an alert name, kept in the snapshot's severity order.
    private struct AlertGroup: Identifiable {
        let name: String
        var alerts: [GrafanaActiveAlert]
        var id: String { name }
        var lead: GrafanaActiveAlert { alerts[0] }

        /// Label keys whose values differ between the instances: what tells them apart.
        var distinguishingKeys: [String] {
            guard alerts.count > 1 else { return [] }
            let keys = Set(alerts.flatMap(\.labels.keys))
                .filter { !$0.hasPrefix("__") && $0 != "alertname" && $0 != "severity" }
            return keys.filter { key in Set(alerts.map { $0.labels[key] ?? "" }).count > 1 }.sorted()
        }
    }

    private func groupAlerts(_ alerts: [GrafanaActiveAlert]) -> [AlertGroup] {
        var order: [String] = []
        var byName: [String: AlertGroup] = [:]
        for alert in alerts {
            if byName[alert.name] == nil {
                order.append(alert.name)
                byName[alert.name] = AlertGroup(name: alert.name, alerts: [])
            }
            byName[alert.name]?.alerts.append(alert)
        }
        return order.compactMap { byName[$0] }
    }

    private static let ruleStateOrder: [AlertRuleState] = [.firing, .error, .pending, .nodata, .inactive]

    var body: some View {
        // Computed once per render; rows below must not re-filter (393 rules on Grafana Play).
        let alertGroups = groupAlerts(visibleAlerts)
        let rules = filteredRules(snapshot.rules)

        return NavigationStack {
            Group {
                if isWideLayout {
                    // Each column scrolls on its own so both stay lazy and the long rules
                    // list never pushes active alerts out of view.
                    HStack(alignment: .top, spacing: 0) {
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                                activeAlertsSection(alertGroups)
                            }
                            .girafanaPageMargins()
                            .padding(.bottom, GirafanaSpacing.l)
                        }
                        .frame(maxWidth: .infinity)
                        .refreshable {
                            await appState.refreshAlerts()
                        }

                        Divider()

                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                                alertRulesSection(rules)
                            }
                            .girafanaPageMargins()
                            .padding(.bottom, GirafanaSpacing.l)
                        }
                        .frame(maxWidth: .infinity)
                        .refreshable {
                            await appState.refreshAlerts()
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    // On iPhone the summary scrolls with the list, so the large title can
                    // collapse and the alerts get the whole screen.
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                            statusHeroCard
                                .padding(.top, GirafanaSpacing.xs)

                            banners
                                .padding(.top, GirafanaSpacing.cardGap)

                            if !snapshot.activeAlerts.isEmpty {
                                activeAlertsSection(alertGroups)
                            }

                            alertRulesSection(rules)
                        }
                        .girafanaPageMargins()
                        .padding(.bottom, GirafanaSpacing.m)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .refreshable {
                        await appState.refreshAlerts()
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            // In the wide layout the summary spans both columns above them. It goes in the
            // scroll views' top safe area, not above them in a VStack, so the navigation bar
            // sits right on the scroll view it tracks.
            .safeAreaInset(edge: .top, spacing: 0) {
                if isWideLayout {
                    stickyHeader
                }
            }
            .background(Color.girafanaGroupedBackground)
            .girafanaTabRoot("Alerts")
            .searchable(text: $searchText, prompt: "Search alerts and rules")
            #if os(macOS)
            .toolbar {
                ToolbarItem(placement: .girafanaTrailing) {
                    GirafanaRefreshButton(isLoading: appState.isLoadingAlerts, help: "Refresh alerts") {
                        Task { await appState.refreshAlerts() }
                    }
                }
            }
            #endif
            .task {
                await refreshNotificationAuthorization()
                if appState.datasources.isEmpty {
                    await appState.refreshAll()
                } else {
                    await appState.refreshAlerts(announceNew: false, force: false)
                }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    Task { await refreshNotificationAuthorization() }
                }
            }
            #if os(macOS)
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                Task { await refreshNotificationAuthorization() }
            }
            #endif
            .sheet(item: $inspectedAlert) { alert in
                AlertDetailSheet(alert: alert)
            }
        }
    }

    // MARK: - Sticky header

    private var stickyHeader: some View {
        VStack(alignment: .leading, spacing: GirafanaSpacing.cardGap) {
            statusHeroCard
            banners
        }
        .girafanaPageMargins()
        .padding(.vertical, GirafanaSpacing.m)
        .background(Color.girafanaGroupedBackground, ignoresSafeAreaEdges: [])
        .overlay(alignment: .bottom) {
            Divider()
        }
    }

    @ViewBuilder
    private var banners: some View {
        let showEnable = !appState.notificationPrefs.enabled || notificationStatus == .denied
        let hasOtherServers = !appState.otherServersWithAlerts.isEmpty
        if showEnable || hasOtherServers || notificationHint != nil {
            VStack(alignment: .leading, spacing: GirafanaSpacing.m) {
                if hasOtherServers {
                    otherServersAlertsBanner
                }
                if showEnable {
                    enableNotificationsBanner
                }
                if let notificationHint {
                    notificationHintRow(notificationHint)
                        .padding(.horizontal, GirafanaSpacing.xxs)
                }
            }
        }
    }

    private func pinnedSectionHeader<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: GirafanaSpacing.s) {
            content()
        }
        .padding(.top, GirafanaSpacing.l)
        .padding(.bottom, GirafanaSpacing.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.girafanaGroupedBackground, ignoresSafeAreaEdges: [])
    }

    // MARK: - Active alerts

    @ViewBuilder
    private func activeAlertsSection(_ groups: [AlertGroup]) -> some View {
        Section {
            if snapshot.activeAlerts.isEmpty {
                if appState.isLoadingAlerts {
                    GirafanaLoadingView("Loading active alerts…")
                        .frame(maxWidth: .infinity, minHeight: 120)
                } else {
                    noActiveAlertsCard
                }
            } else if groups.isEmpty {
                noMatchesCard("No alerts match “\(trimmedSearch)”.")
            } else {
                ForEach(groups) { group in
                    alertGroupView(group)
                        .padding(.bottom, GirafanaSpacing.m)
                }
            }
        } header: {
            pinnedSectionHeader {
                sectionHeader(title: "Active Alerts")
                Spacer()
                if groups.contains(where: { $0.alerts.count > 1 }) {
                    let allExpanded = groups.filter { $0.alerts.count > 1 }.allSatisfy { expandedAlertGroups.contains($0.id) }
                    Button(allExpanded ? "Collapse All" : "Expand All") {
                        withAnimation(.snappy(duration: 0.2)) {
                            if allExpanded {
                                expandedAlertGroups.removeAll()
                            } else {
                                expandedAlertGroups = Set(groups.filter { $0.alerts.count > 1 }.map(\.id))
                            }
                        }
                    }
                    .buttonStyle(.borderless)
                    .font(.caption.weight(.semibold))
                }
            }
        }
    }

    private var noActiveAlertsCard: some View {
        VStack(spacing: GirafanaSpacing.s) {
            Image(systemName: "checkmark.shield.fill")
                .font(.title2)
                .foregroundStyle(SemanticColor.green.swiftUIColor)
            Text("No active alerts")
                .font(.subheadline.weight(.semibold))
            Text("Grafana Alertmanager and Prometheus rules are clear.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, GirafanaSpacing.xxxl)
        .padding(.horizontal, GirafanaSpacing.l)
        .girafanaCard()
        .padding(.bottom, GirafanaSpacing.m)
    }

    private func noMatchesCard(_ message: String) -> some View {
        Text(message)
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.vertical, GirafanaSpacing.xxxl)
            .girafanaCard()
            .padding(.bottom, GirafanaSpacing.m)
    }

    @ViewBuilder
    private func alertGroupView(_ group: AlertGroup) -> some View {
        if group.alerts.count == 1 {
            Button {
                inspectedAlert = group.lead
            } label: {
                activeAlertCard(group.lead)
            }
            .buttonStyle(.plain)
        } else {
            let isExpanded = expandedAlertGroups.contains(group.id)
            let keys = group.distinguishingKeys
            VStack(alignment: .leading, spacing: 0) {
                Button {
                    withAnimation(.snappy(duration: 0.2)) {
                        if isExpanded {
                            expandedAlertGroups.remove(group.id)
                        } else {
                            expandedAlertGroups.insert(group.id)
                        }
                    }
                } label: {
                    alertCardContent(
                        group.lead,
                        instanceCount: group.alerts.count,
                        isExpanded: isExpanded,
                        hiddenLabelKeys: Set(keys)
                    )
                    .padding(GirafanaSpacing.l)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")

                if isExpanded {
                    ForEach(group.alerts) { alert in
                        Divider()
                            .padding(.leading, Self.instanceRowLeading)
                        Button {
                            inspectedAlert = alert
                        } label: {
                            alertInstanceRow(alert, keys: keys)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .modifier(AlertCardChrome(color: cardColor(for: group.lead)))
        }
    }

    /// An alert's instances sit a little further in than the card's own content, under it.
    private static let instanceRowLeading = GirafanaSpacing.cardPadding + GirafanaSpacing.xxs

    private func alertInstanceRow(_ alert: GrafanaActiveAlert, keys: [String]) -> some View {
        let detail = keys.isEmpty
            ? (alert.summary.isEmpty ? alert.name : alert.summary)
            : keys.prefix(3).map { "\($0)=\(alert.labels[$0] ?? "–")" }.joined(separator: "  ")

        return HStack(spacing: GirafanaSpacing.s) {
            if alert.isSilenced {
                Image(systemName: "bell.slash")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Text(detail)
                .font(.system(.caption, design: keys.isEmpty ? .default : .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 6)
            if let started = alert.startsAt {
                Text(relativeDuration(since: started))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Image(systemName: "chevron.right")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.leading, Self.instanceRowLeading)
        .padding(.trailing, GirafanaSpacing.cardPadding)
        .padding(.vertical, GirafanaSpacing.s)
        .contentShape(Rectangle())
    }

    // MARK: - Alert rules

    @ViewBuilder
    private func alertRulesSection(_ rules: [AlertRuleItem]) -> some View {
        Section {
            if appState.isLoadingAlerts && snapshot.rules.isEmpty {
                GirafanaLoadingView("Loading alert rules…")
                    .frame(maxWidth: .infinity, minHeight: 120)
            } else if rules.isEmpty {
                noMatchesCard(
                    !trimmedSearch.isEmpty
                        ? "No rules match “\(trimmedSearch)”."
                        : (ruleFilter == .firing ? "No firing or pending rules." : "No alert rules found.")
                )
            } else {
                let byState = Dictionary(grouping: rules, by: \.state)
                ForEach(Self.ruleStateOrder, id: \.self) { state in
                    if let items = byState[state], !items.isEmpty {
                        Text("\(state == .inactive ? "Normal" : state.label) · \(items.count)")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(state == .inactive ? Color.secondary : state.color.swiftUIColor)
                            .padding(.leading, GirafanaSpacing.sectionHeaderInset)
                            .padding(.top, state == Self.ruleStateOrder.first(where: { byState[$0] != nil }) ? 0 : GirafanaSpacing.m)
                            .padding(.bottom, GirafanaSpacing.xs)
                            .accessibilityAddTraits(.isHeader)

                        ForEach(Array(items.enumerated()), id: \.element.id) { idx, rule in
                            let isFirst = idx == 0
                            let isLast = idx == items.count - 1
                            ruleRow(rule)
                                .background(
                                    UnevenRoundedRectangle(
                                        topLeadingRadius: isFirst ? GirafanaRadius.card : 0,
                                        bottomLeadingRadius: isLast ? GirafanaRadius.card : 0,
                                        bottomTrailingRadius: isLast ? GirafanaRadius.card : 0,
                                        topTrailingRadius: isFirst ? GirafanaRadius.card : 0,
                                        style: .continuous
                                    )
                                    .fill(Color.girafanaCardBackground)
                                )
                                .overlay(alignment: .bottom) {
                                    if !isLast {
                                        Divider().padding(.leading, GirafanaSpacing.cardPadding + Self.ruleDotSize + GirafanaSpacing.m)
                                    }
                                }
                        }
                    }
                }
            }
        } header: {
            pinnedSectionHeader {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: GirafanaSpacing.s) {
                        sectionHeader(
                            title: "Alert Rules",
                            count: rules.count,
                            tint: .secondary
                        )
                        .fixedSize(horizontal: true, vertical: false)
                        Spacer(minLength: 4)
                        ruleFilterPicker
                            .frame(width: 200)
                    }

                    HStack(spacing: GirafanaSpacing.xs) {
                        sectionHeader(
                            title: "Alert Rules",
                            count: rules.count,
                            tint: .secondary
                        )
                        .fixedSize(horizontal: true, vertical: false)
                        Spacer(minLength: 0)
                        ruleFilterPicker
                            .frame(width: 166)
                    }

                    VStack(alignment: .leading, spacing: GirafanaSpacing.s) {
                        sectionHeader(
                            title: "Alert Rules",
                            count: rules.count,
                            tint: .secondary
                        )
                        ruleFilterPicker
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    /// Segmented, except at the largest text sizes, where a segmented control's labels stop
    /// growing: there a menu that names the current filter.
    @ViewBuilder
    private var ruleFilterPicker: some View {
        let picker = Picker("Filter", selection: $ruleFilter) {
            ForEach(RuleFilter.allCases) { f in
                Text(f.rawValue).tag(f)
            }
        }
        .labelsHidden()
        if dynamicTypeSize.isAccessibilitySize {
            picker
                .pickerStyle(.menu)
                .fixedSize()
        } else {
            picker
                .pickerStyle(.segmented)
        }
    }

    private var statusHeroCard: some View {
        let firing = snapshot.firingCount
        let isClear = firing == 0
        let accent: Color = isClear ? SemanticColor.green.swiftUIColor : SemanticColor.red.swiftUIColor
        let active = snapshot.activeAlerts
        let critical = active.filter { !$0.isSilenced && $0.severity == .critical }.count
        let warning = active.filter { !$0.isSilenced && $0.severity == .warning }.count
        let silenced = active.filter(\.isSilenced).count
        let breakdown = [
            critical > 0 ? "\(critical) critical" : nil,
            warning > 0 ? "\(warning) warning" : nil,
            silenced > 0 ? "\(silenced) silenced" : nil,
        ].compactMap { $0 }.joined(separator: " · ")
        let headline = isClear ? "All Systems Clear" : "\(firing) Active \(firing == 1 ? "Alert" : "Alerts")"
        let serverPrefix = appState.hasMultipleServers
            ? "\(appState.activeServer?.displayName ?? "") · "
            : ""
        let updatedTime = snapshot.fetchedAt.formatted(date: .omitted, time: .shortened)
        let showNotificationMenu = appState.notificationPrefs.enabled && notificationStatus != .denied

        return Group {
            if isWideLayout {
                HStack(spacing: GirafanaSpacing.l) {
                    statusHeroIcon(size: 44, isClear: isClear, accent: accent)

                    VStack(alignment: .leading, spacing: GirafanaSpacing.xxs) {
                        HStack(spacing: GirafanaSpacing.s) {
                            Text(headline)
                                .font(.headline)
                                .lineLimit(1)
                                .layoutPriority(1)
                            if !breakdown.isEmpty {
                                Text(breakdown)
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .accessibilityLabel(breakdown.replacingOccurrences(of: " · ", with: ", "))
                            }
                        }
                        Text("\(serverPrefix)\(snapshot.rules.count) rules monitored · Updated \(updatedTime)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 4)

                    if showNotificationMenu {
                        notificationStatusMenu(compact: false)
                    }
                }
            } else {
                HStack(alignment: .center, spacing: GirafanaSpacing.m) {
                    statusHeroIcon(size: 40, isClear: isClear, accent: accent)

                    VStack(alignment: .leading, spacing: GirafanaSpacing.xxs) {
                        HStack(alignment: .center, spacing: GirafanaSpacing.s) {
                            Text(headline)
                                .font(.headline)
                                .lineLimit(dynamicTypeSize.isAccessibilitySize ? 3 : 1)
                                .minimumScaleFactor(0.85)
                                .frame(maxWidth: .infinity, alignment: .leading)

                            if showNotificationMenu {
                                notificationStatusMenu(compact: true)
                            }
                        }

                        if !breakdown.isEmpty {
                            Text(breakdown)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                                .lineLimit(dynamicTypeSize.isAccessibilitySize ? 3 : 1)
                                .accessibilityLabel(breakdown.replacingOccurrences(of: " · ", with: ", "))
                        }

                        Text("\(serverPrefix)\(snapshot.rules.count) rules · Updated \(updatedTime)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(GirafanaSpacing.l)
        .frame(maxWidth: .infinity, alignment: .leading)
        .girafanaCard()
    }

    private func statusHeroIcon(size: CGFloat, isClear: Bool, accent: Color) -> some View {
        ZStack {
            RoundedRectangle.girafanaTile
                .fill(accent.opacity(0.14))
                .frame(width: size, height: size)
            Image(systemName: isClear ? "checkmark.shield.fill" : "bell.badge.fill")
                .font(size >= 44 ? .title3 : .body.weight(.semibold))
                .foregroundStyle(accent)
        }
    }

    private func notificationStatusMenu(compact: Bool) -> some View {
        Menu {
            Toggle(isOn: Binding(
                get: { appState.notificationPrefs.notifyOnResolved },
                set: { appState.setNotifyOnResolved($0) }
            )) {
                Label("Notify When Resolved", systemImage: "checkmark.circle")
            }

            Button {
                Task { await sendTestNotification() }
            } label: {
                Label("Send Test Notification", systemImage: "paperplane")
            }

            Button {
                appState.selectedTab = .settings
            } label: {
                Label("Notification Settings…", systemImage: "gear")
            }

            Divider()

            Button(role: .destructive) {
                Task {
                    notificationHint = nil
                    _ = await appState.setNotificationsEnabled(false)
                }
            } label: {
                Label("Turn Off Notifications", systemImage: "bell.slash")
            }
        } label: {
            HStack(spacing: compact ? 4 : 5) {
                Image(systemName: "bell.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                // Primary text: accent text on its own light tint is under 4.5:1.
                Text(compact ? "On" : "Notifications On")
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.bold))
                    .imageScale(.small)
                    .opacity(0.75)
            }
            .foregroundStyle(Color.primary)
            .padding(.horizontal, compact ? GirafanaSpacing.s : GirafanaSpacing.m)
            .padding(.vertical, GirafanaSpacing.xs)
            .background(Color.accentColor.opacity(0.14), in: Capsule())
            .girafanaTouchArea()
            .fixedSize()
            .accessibilityLabel("Notifications On")
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .help("Manage alert notifications")
    }

    private func sendTestNotification() async {
        notificationHint = nil
        showOpenSettingsAction = false
        do {
            try await AlertNotificationManager.shared.sendTestNotification(
                activeAlerts: snapshot.activeAlerts,
                serverName: appState.activeServer?.displayName
            )
            notificationStatus = await AlertNotificationManager.shared.authorizationStatus()
            notificationHint = "Test notification sent."
        } catch {
            notificationStatus = await AlertNotificationManager.shared.authorizationStatus()
            notificationHint = error.localizedDescription
            showOpenSettingsAction = !AlertNotificationManager.shared.isAuthorizedStatus(notificationStatus)
        }
    }

    private func refreshNotificationAuthorization() async {
        let status = await AlertNotificationManager.shared.authorizationStatus()
        notificationStatus = status

        if awaitingSettingsReturn && AlertNotificationManager.shared.isAuthorizedStatus(status) {
            awaitingSettingsReturn = false
            let result = await appState.updateNotificationsEnabled(true)
            notificationStatus = await AlertNotificationManager.shared.authorizationStatus()
            notificationHint = result.userFacingHint
            showOpenSettingsAction = !result.isEnabled
        } else if AlertNotificationManager.shared.isAuthorizedStatus(status) && appState.notificationPrefs.enabled {
            if showOpenSettingsAction {
                notificationHint = nil
                showOpenSettingsAction = false
            }
        }
    }

    private func enableNotifications() async {
        isUpdatingNotifications = true
        notificationHint = nil
        showOpenSettingsAction = false
        let result = await appState.updateNotificationsEnabled(true)
        notificationStatus = await AlertNotificationManager.shared.authorizationStatus()
        isUpdatingNotifications = false
        notificationHint = result.userFacingHint
        showOpenSettingsAction = !result.isEnabled
    }

    private func notificationHintRow(_ message: String) -> some View {
        HStack(alignment: .center, spacing: GirafanaSpacing.m) {
            Text(message)
                .font(.footnote)
                .foregroundStyle(.secondary)
            if showOpenSettingsAction {
                Button(GirafanaSystem.openNotificationSettingsLabel) {
                    awaitingSettingsReturn = true
                    GirafanaSystem.openNotificationSettings()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
    }

    private var otherServersAlertsBanner: some View {
        VStack(alignment: .leading, spacing: GirafanaSpacing.s) {
            ForEach(appState.otherServersWithAlerts, id: \.server.id) { item in
                HStack(spacing: GirafanaSpacing.m) {
                    ServerIdentityBadge(server: item.server, size: 20)
                    Text("\(item.server.displayName) has \(item.firingCount) firing alert\(item.firingCount == 1 ? "" : "s")")
                        .font(.subheadline.weight(.medium))
                    Spacer(minLength: 4)
                    Button("Switch") {
                        Task { await appState.switchServer(to: item.server.id) }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        }
        .padding(GirafanaSpacing.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .girafanaCard(tint: SemanticColor.red.swiftUIColor)
    }

    private var enableNotificationsBanner: some View {
        let isDenied = notificationStatus == .denied

        // At accessibility text sizes the button goes under the text instead of squeezing it.
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: GirafanaSpacing.m))
            : AnyLayout(HStackLayout(spacing: GirafanaSpacing.m))

        return layout {
            HStack(spacing: GirafanaSpacing.m) {
            GirafanaIconTile(systemImage: isDenied ? "bell.slash" : "bell.badge", tint: .accentColor)

            VStack(alignment: .leading, spacing: GirafanaSpacing.xxxs) {
                Text(isDenied ? "Alert Notifications Are Off" : "Get Alert Notifications")
                    .font(.subheadline.weight(.semibold))
                Text(
                    isDenied
                        ? "Notifications are disabled for Girafana in \(GirafanaSystem.settingsAppName). Turn them on to be alerted when rules fire."
                        : "Check Grafana & Prometheus alerts in the background and alert you when something fires."
                )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            }

            Spacer(minLength: 4)

            if isDenied {
                Button(GirafanaSystem.openNotificationSettingsLabel) {
                    awaitingSettingsReturn = true
                    GirafanaSystem.openNotificationSettings()
                }
                .buttonStyle(.borderedProminent)
                .girafanaAccentFill()
                .controlSize(.small)
            } else {
                Button {
                    Task { await enableNotifications() }
                } label: {
                    if isUpdatingNotifications {
                        GirafanaSpinner(size: 13, lineWidth: 1.8, tint: .white)
                    } else {
                        Text("Enable")
                    }
                }
                .buttonStyle(.borderedProminent)
                .girafanaAccentFill()
                .controlSize(.small)
                .disabled(isUpdatingNotifications)
            }
        }
        .padding(GirafanaSpacing.l)
        .frame(maxWidth: .infinity, alignment: .leading)
        .girafanaCard()
    }

    /// `count` is left out where the summary card above already gives the number.
    private func sectionHeader(title: String, count: Int? = nil, tint: Color = .secondary) -> some View {
        HStack(spacing: GirafanaSpacing.xs) {
            Text(title)
                .girafanaSectionHeaderStyle()
                .lineLimit(1)
            if let count {
                Text("\(count)")
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .girafanaPillPadding(.small)
                    .background(tint.opacity(0.14), in: Capsule())
                    .foregroundStyle(tint == .secondary ? .secondary : tint)
                    .fixedSize()
            }
        }
    }

    private func cardColor(for alert: GrafanaActiveAlert) -> Color {
        alert.isSilenced ? Color.secondary : alert.severity.color.swiftUIColor
    }

    private func activeAlertCard(_ alert: GrafanaActiveAlert) -> some View {
        alertCardContent(alert)
            .padding(GirafanaSpacing.l)
            .modifier(AlertCardChrome(color: cardColor(for: alert)))
    }

    /// The body of an alert card. For a group, `instanceCount` > 1 shows a count and a
    /// disclosure chevron, and `hiddenLabelKeys` drops the labels the instance rows list.
    private func alertCardContent(
        _ alert: GrafanaActiveAlert,
        instanceCount: Int = 1,
        isExpanded: Bool = false,
        hiddenLabelKeys: Set<String> = []
    ) -> some View {
        let color = cardColor(for: alert)
        let isGroup = instanceCount > 1

        return VStack(alignment: .leading, spacing: GirafanaSpacing.s) {
            HStack(spacing: GirafanaSpacing.s) {
                Text(alert.isSilenced ? "SILENCED" : alert.severity.label)
                    .font(.system(.caption2, design: .rounded, weight: .bold))
                    .lineLimit(1)
                    .fixedSize()
                    .girafanaPillPadding()
                    .background(color.opacity(0.16), in: Capsule())
                    .foregroundStyle(color)

                Text(alert.source)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)

                Spacer()

                if let started = alert.startsAt {
                    Text(relativeDuration(since: started))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(isGroup && isExpanded ? 90 : 0))
            }

            HStack(spacing: GirafanaSpacing.xs) {
                Text(alert.name)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.leading)
                if isGroup {
                    Text("×\(instanceCount)")
                        .font(.caption.weight(.bold).monospacedDigit())
                        .girafanaPillPadding(.small)
                        .background(color.opacity(0.14), in: Capsule())
                        .foregroundStyle(color)
                        .accessibilityHidden(true)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(isGroup ? "\(alert.name), \(instanceCount) alerts" : alert.name)

            if !alert.description.isEmpty {
                Text(alert.description)
                    .font(.caption)
                    .foregroundStyle(Color.girafanaSecondaryText)
                    .lineLimit(isGroup ? 2 : 3)
                    .multilineTextAlignment(.leading)
            } else if alert.summary != alert.name && !alert.summary.isEmpty {
                Text(alert.summary)
                    .font(.caption)
                    .foregroundStyle(Color.girafanaSecondaryText)
                    .lineLimit(isGroup ? 2 : 3)
                    .multilineTextAlignment(.leading)
            }

            let visibleLabels = alert.labels
                .filter {
                    !$0.key.hasPrefix("__") && $0.key != "alertname" && $0.key != "severity"
                        && !hiddenLabelKeys.contains($0.key)
                }
                .sorted { $0.key < $1.key }
                .prefix(4)

            if !visibleLabels.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: GirafanaSpacing.xs) {
                        ForEach(Array(visibleLabels), id: \.key) { k, v in
                            Text("\(k)=\(v)")
                                .font(.system(.caption2, design: .monospaced))
                                .girafanaPillPadding()
                                .background(Color.girafanaSubtleBackground, in: .girafanaChip)
                                .foregroundStyle(Color.girafanaSecondaryText)
                        }
                    }
                }
                .girafanaTrailingFade()
                .clipped()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private static let ruleDotSize: CGFloat = 9

    private func ruleRow(_ rule: AlertRuleItem) -> some View {
        let isLarge = dynamicTypeSize.isAccessibilitySize
        // At the largest text sizes the state badge moves under the name, so the name can wrap.
        let layout = isLarge
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: GirafanaSpacing.xs))
            : AnyLayout(HStackLayout(alignment: .center, spacing: GirafanaSpacing.m))
        return layout {
            HStack(alignment: .center, spacing: GirafanaSpacing.m) {
                Circle()
                    .fill(rule.state.color.swiftUIColor)
                    .frame(width: Self.ruleDotSize, height: Self.ruleDotSize)

                VStack(alignment: .leading, spacing: GirafanaSpacing.xxxs) {
                    Text(rule.name)
                        .font(.subheadline.weight(.medium))
                        .lineLimit(isLarge ? 3 : 1)
                    HStack(spacing: GirafanaSpacing.xs) {
                        Text(rule.source)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(Color.girafanaSecondaryText)
                        Text("·")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                        Text(rule.group)
                            .font(.caption2)
                            .foregroundStyle(Color.girafanaSecondaryText)
                            .lineLimit(isLarge ? 2 : 1)
                    }
                }

                if !isLarge {
                    Spacer(minLength: 6)
                }
            }

            // "Normal", like the group heading and the filter, not the API's "OK".
            Text(rule.state == .inactive ? "Normal" : rule.state.label)
                .font(.caption2.weight(.semibold))
                .girafanaPillPadding()
                .background(rule.state.color.swiftUIColor.opacity(0.14), in: Capsule())
                .foregroundStyle(rule.state.color.swiftUIColor)
                .padding(.leading, isLarge ? Self.ruleDotSize + GirafanaSpacing.m : 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .girafanaCardRowPadding()
        .accessibilityElement(children: .combine)
    }

    private func relativeDuration(since date: Date) -> String {
        let secs = max(0, Int(Date().timeIntervalSince(date)))
        let days = secs / 86400
        let hours = (secs % 86400) / 3600
        let mins = (secs % 3600) / 60
        if days > 0 { return "\(days)d \(hours)h" }
        if hours > 0 { return "\(hours)h \(mins)m" }
        return "\(max(1, mins))m"
    }
}

struct AlertDetailSheet: View {
    let alert: GrafanaActiveAlert
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("Summary") {
                    HStack {
                        Text(alert.severity.label)
                            .font(.caption.bold())
                            .girafanaPillPadding()
                            .background(alert.severity.color.swiftUIColor.opacity(0.16), in: Capsule())
                            .foregroundStyle(alert.severity.color.swiftUIColor)
                        Spacer()
                        Text(alert.source)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Text(alert.name)
                        .font(.headline)
                    if !alert.description.isEmpty {
                        Text(alert.description)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else if !alert.summary.isEmpty && alert.summary != alert.name {
                        Text(alert.summary)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    if let started = alert.startsAt {
                        LabeledContent("Started", value: started.formatted(date: .abbreviated, time: .shortened))
                    }
                    LabeledContent("State", value: alert.state.capitalized)
                }

                if let urlStr = alert.generatorURL, let url = URL(string: urlStr) {
                    Section {
                        Link(destination: url) {
                            Label("Open in Grafana", systemImage: "safari")
                        }
                    }
                }

                Section("Labels") {
                    ForEach(alert.labels.sorted(by: { $0.key < $1.key }), id: \.key) { k, v in
                        if !k.hasPrefix("__") {
                            LabeledContent(k, value: v)
                        }
                    }
                }
            }
            .girafanaScreen("Alert Details")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .girafanaSheetEscapeDismiss(dismiss)
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 380)
        #endif
    }
}

/// Card background with the severity stripe on the leading edge.
private struct AlertCardChrome: ViewModifier {
    let color: Color

    func body(content: Content) -> some View {
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            // The severity bar sits inside the card, clear of its rounded corners, like the
            // bar beside a stat value.
            .overlay(alignment: .leading) {
                Capsule()
                    .fill(color)
                    .frame(width: 4)
                    .padding(.vertical, GirafanaSpacing.l)
                    .padding(.leading, GirafanaSpacing.xs)
            }
            .girafanaCard()
    }
}
