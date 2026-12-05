import SwiftUI

/// Settings rows for Instant Push: one per Grafana server, each opening `PushRelayServerView`.
struct PushRelaySection: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        let relay = PushRelayManager.shared
        Section {
            ForEach(appState.realServers) { server in
                NavigationLink {
                    PushRelayServerView(server: server)
                } label: {
                    LabeledContent {
                        Text(statusLabel(for: server, relay: relay))
                    } label: {
                        Label(server.displayName, systemImage: "bolt.horizontal.circle")
                    }
                }
            }
            if let error = relay.lastError {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
        } header: {
            Text("Instant Push")
        } footer: {
            Text(Self.footer)
        }
    }

    private static var footer: String {
        let lead = "Alertmanager or Grafana sends each alert through Girafana to all your devices within seconds."
        #if os(macOS)
        return lead + " Without Instant Push, alerts wait for the next check, which runs every 5 minutes and only while Girafana is running."
        #else
        let system = UIDevice.current.userInterfaceIdiom == .pad ? "iPadOS" : "iOS"
        return lead + " Without Instant Push, alerts wait for the next background check, which \(system) can delay for hours."
        #endif
    }

    private func statusLabel(for server: ServerProfile, relay: PushRelayManager) -> String {
        if relay.lostWebhook(for: server.id) != nil { return "New URL Needed" }
        guard relay.isEnabled(for: server.id) else { return "Off" }
        return relay.hasReceivedAlert(for: server.id) ? "On" : "Waiting for Alert"
    }
}

/// Instant Push for one server: turn it on, copy the webhook URL into Alertmanager or Grafana,
/// and test it.
struct PushRelayServerView: View {
    let server: ServerProfile

    @Environment(AppState.self) private var appState
    @Environment(PurchaseManager.self) private var purchases
    @State private var isOn = false
    @State private var feedback: String?
    @State private var feedbackIsError = false
    @State private var criticalAlerts = false
    @State private var isSendingTest = false
    @State private var route: Route = .direct
    @State private var grafanaSetup: GrafanaSetupSheet?
    @State private var paywallFeature: ProFeature?

    /// The webhook URL the Grafana setup sheet starts with, whether the user can change it, and
    /// the credentials the user's own relay asks for.
    struct GrafanaSetupRequest {
        let webhookURL: String
        let credentials: String?
        let editableURL: Bool
    }

    /// The setup sheet, with the server's connection as it was when the user opened it.
    struct GrafanaSetupSheet: Identifiable {
        let id = UUID()
        let request: GrafanaSetupRequest
        let connection: GrafanaAdminSetup.Connection
    }

    /// How alerts reach Girafana's relay: posted to it directly, or sealed by a relay the user runs.
    enum Route: Hashable {
        case direct
        case ownRelay
    }

    private var relay: PushRelayManager { PushRelayManager.shared }

    var body: some View {
        Form {
            Section {
                // Bindings that act only on the user's tap; syncFromManager sets the state directly.
                Toggle(isOn: Binding(
                    get: { isOn },
                    set: { newValue in
                        isOn = newValue
                        Task { await setEnabled(newValue) }
                    }
                )) {
                    HStack {
                        Text("Instant Push")
                        if relay.isWorking {
                            Spacer()
                            ProgressView().controlSize(.small)
                        }
                    }
                }
                .disabled(relay.isWorking)
            } footer: {
                Text("Turning Instant Push on or off for \(server.displayName) applies to all your devices that use iCloud Keychain.")
            }

            if !isOn, let lost = relay.lostWebhook(for: server.id) {
                Section {
                    Text(lost.sealedOnly
                        ? "This server's webhook stopped working, so Instant Push is off. Turn it back on, then copy your relay's new configuration from Run Your Relay."
                        : "This server's webhook URL stopped working, so Instant Push is off. Turn it back on, then put the new webhook URL in Alertmanager or Grafana.")
                        .font(.footnote)
                }
            }

            if isOn, let url = relay.webhookURL(for: server.id) {
                routeSection
                switch route {
                case .direct where relay.usesOwnRelay(server.id):
                    Section {
                        Text("Your relay has taken over, so Girafana's server now accepts only sealed alerts. To use Direct, turn Instant Push off and on, then put the new webhook URL in Alertmanager or Grafana.")
                            .font(.footnote)
                    }
                case .direct:
                    webhookSection(url: url)
                    alertmanagerSection(snippet: Self.alertmanagerSnippet(url: url), footer: Self.directAlertmanagerFooter)
                    grafanaSection(
                        steps: [
                            "1. In Grafana, go to Alerting > Contact points and add a contact point.",
                            "2. Choose Webhook as the integration, paste the webhook URL, and save.",
                        ],
                        credentials: nil,
                        setup: GrafanaSetupRequest(webhookURL: url, credentials: nil, editableURL: false)
                    )
                case .ownRelay:
                    if let credentials = relay.ownRelayCredentials(for: server.id) {
                        Section {
                            Text(relay.usesOwnRelay(server.id)
                                ? "Your relay has taken over, so Girafana's server now accepts only sealed alerts."
                                : "Waiting for your relay's first alert. Until then, Girafana's server still accepts alerts sent straight to it.")
                                .font(.footnote)
                        }
                        ownRelaySection(token: credentials.token, key: credentials.key)
                        alertmanagerSection(
                            snippet: Self.alertmanagerSnippet(url: Self.ownRelayWebhookURL, credentials: credentials.ingress),
                            footer: Self.ownRelayAlertmanagerFooter
                        )
                        grafanaSection(
                            steps: [
                                "1. In Grafana, go to Alerting > Contact points and add a contact point, or edit the one you made for Direct.",
                                "2. Choose Webhook as the integration and set the URL to \(Self.ownRelayWebhookURL). Under Optional Webhook settings, paste the credentials below into Authorization Header - Credentials, then save. If Grafana isn't in the same compose file as your relay, use your relay's address instead of girafana-relay and add ports: [\"8080:8080\"] to the relay's service.",
                            ],
                            credentials: credentials.ingress,
                            setup: GrafanaSetupRequest(
                                webhookURL: Self.ownRelayWebhookURL,
                                credentials: credentials.ingress,
                                editableURL: true
                            )
                        )
                        ownRelayTestSection
                    } else {
                        Section {
                            Text("This server's webhook was created before Your Own Relay existed. Turn Instant Push off and on to get a new one, then set up your relay here.")
                                .font(.footnote)
                        }
                    }
                }
                statusSection
            }

            if isOn && PushRelayManager.criticalAlertsAvailable {
                Section {
                    Toggle("Critical Alerts", isOn: Binding(
                        get: { criticalAlerts },
                        set: { newValue in
                            criticalAlerts = newValue
                            Task {
                                await relay.setCriticalAlerts(newValue)
                                syncFromManager()
                                if let error = relay.lastError { show(error, isError: true) }
                            }
                        }
                    ))
                } footer: {
                    Text("Alerts with severity critical or page play a sound even when this device is muted or a Focus is on. This applies to all your servers, but only on this device.")
                }
            }

            if let feedback {
                Section {
                    Text(feedback)
                        .font(.footnote)
                        .foregroundStyle(feedbackIsError ? .red : SemanticColor.green.swiftUIColor)
                }
            }
        }
        .girafanaGroupedFormStyle()
        .navigationTitle(server.displayName)
        .girafanaInlineTitle()
        .task {
            syncFromManager()
            await relay.refresh()
            syncFromManager()
        }
        .sheet(item: $grafanaSetup) { sheet in
            GrafanaAdminSignInSheet(
                connection: sheet.connection,
                purpose: .connectInstantPush(
                    webhookURL: sheet.request.webhookURL,
                    credentials: sheet.request.credentials,
                    editableURL: sheet.request.editableURL,
                    knownContactPoint: GrafanaAdminSetup.knownContactPoint(for: server.id)
                ),
                suggestedUsername: server.authMethod == .basicAuth ? (server.username ?? "") : "",
                destinationIsCurrent: { [appState, serverID = server.id, pinned = sheet.connection.baseURL] in
                    appState.servers.first { $0.id == serverID }?.normalizedBaseURL == pinned
                }
            ) { outcome in
                guard case .instantPushConnected(let result) = outcome else { return }
                GrafanaAdminSetup.rememberContactPoint(result.contactPoint, for: server.id)
                show(result.routedByUserPolicies
                    ? "The Girafana contact point now sends alerts to your devices. Your own notification policies decide which alerts reach it, and Girafana left them as they are. To try it, use Test on the Girafana contact point in Grafana."
                    : "Grafana now sends every alert to your devices. To try it, use Test on the Girafana contact point in Grafana.")
            }
            .environment(purchases)
        }
        .sheet(item: $paywallFeature) { feature in
            PaywallView(highlightedFeature: feature)
                .environment(purchases)
        }
    }

    // MARK: Sections

    private var routeSection: some View {
        Section {
            Picker("Alert Delivery", selection: Binding(
                get: { route },
                set: { newValue in
                    route = newValue
                    relay.setOwnRelay(newValue == .ownRelay, for: server.id)
                }
            )) {
                Text("Direct").tag(Route.direct)
                Text("Your Own Relay").tag(Route.ownRelay)
            }
            .pickerStyle(.segmented)
        } footer: {
            switch route {
            case .direct:
                Text("Alertmanager or Grafana sends alerts straight to Girafana's server, so there's nothing else to run.")
            case .ownRelay:
                Text("Run a small relay on your network to seal each alert with a key only your devices have. Once it sends its first alert, Girafana's server can't read what your alerts say.")
            }
        }
    }

    private func ownRelaySection(token: String, key: String) -> some View {
        let snippet = Self.composeSnippet(token: token, key: key, upstream: relay.relayURL)
        return Section {
            Text(snippet)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
            Button {
                GirafanaClipboard.copy(snippet)
                show("Configuration copied.")
            } label: {
                Label("Copy Configuration", systemImage: "doc.on.doc")
            }
            .accessibilityLabel("Copy Relay Configuration")
        } header: {
            Text("Run Your Relay")
        } footer: {
            Text("Add this service to the same compose file as Alertmanager or Grafana, then run docker compose up -d. The token and key are secrets, so keep that file private.")
        }
    }

    private var ownRelayTestSection: some View {
        Section {
            Text(Self.ownRelayTestCommand)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
            Button {
                GirafanaClipboard.copy(Self.ownRelayTestCommand)
                show("Command copied.")
            } label: {
                Label("Copy Command", systemImage: "doc.on.doc")
            }
        } header: {
            Text("Test Your Relay")
        } footer: {
            Text("Run this in the folder where you ran docker compose up -d. It sends a test push through your relay, so check that it reaches each device with Instant Push on.")
        }
    }

    private func webhookSection(url: String) -> some View {
        Section {
            Text(url)
                .font(.system(.footnote, design: .monospaced))
                .textSelection(.enabled)
                .lineLimit(nil)
            Button {
                GirafanaClipboard.copy(url)
                show("Webhook URL copied.")
            } label: {
                Label("Copy Webhook URL", systemImage: "doc.on.doc")
            }
        } header: {
            Text("Webhook URL")
        } footer: {
            Text("Anyone with this URL can send notifications to your devices. Treat it like a password.")
        }
    }

    private func alertmanagerSection(snippet: String, footer: String) -> some View {
        Section {
            Text(snippet)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
            Button {
                GirafanaClipboard.copy(snippet)
                show("Configuration copied.")
            } label: {
                Label("Copy Configuration", systemImage: "doc.on.doc")
            }
            .accessibilityLabel("Copy Alertmanager Configuration")
        } header: {
            Text("Alertmanager")
        } footer: {
            Text(footer)
        }
    }

    /// `steps` are the first two steps; the policy steps are the same for both routes. `credentials`,
    /// for the user's own relay, go in the contact point's Authorization header. `setup` does all
    /// the steps with an admin sign-in instead.
    private func grafanaSection(steps: [String], credentials: String?, setup: GrafanaSetupRequest) -> some View {
        Section {
            if GrafanaAdminSetup.Connection(profile: server) != nil {
                Button {
                    if purchases.isPro {
                        if let connection = GrafanaAdminSetup.Connection(profile: server) {
                            grafanaSetup = GrafanaSetupSheet(request: setup, connection: connection)
                        }
                    } else {
                        paywallFeature = .grafanaSetup
                    }
                } label: {
                    Label(
                        purchases.isPro ? "Set Up with Admin Sign-In…" : "Set Up with Admin Sign-In (Pro)…",
                        systemImage: "wand.and.stars"
                    )
                }
                Text("Or set it up yourself:")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 6) {
                ForEach(steps + Self.grafanaPolicySteps, id: \.self) { Text($0) }
            }
            .font(.footnote)
            if let credentials {
                Text(credentials)
                    .font(.system(.footnote, design: .monospaced))
                    .textSelection(.enabled)
                Button {
                    GirafanaClipboard.copy(credentials)
                    show("Credentials copied.")
                } label: {
                    Label("Copy Credentials", systemImage: "doc.on.doc")
                }
            }
        } header: {
            Text("Grafana Alerting")
        } footer: {
            Text("Use Test on the contact point to send a test alert to your devices.")
        }
    }

    private var statusSection: some View {
        let subscription = relay.subscriptions[server.id]
        return Section {
            LabeledContent("Last Alert") {
                if let last = subscription?.lastAlertAt {
                    Text(last.formatted(date: .abbreviated, time: .shortened))
                } else {
                    Text("None Yet")
                }
            }
            if let devices = subscription?.devices {
                LabeledContent("Devices", value: "\(devices)")
            }
            // These tests go straight to Girafana's server, so with the user's own relay they
            // would pass even when that relay doesn't work. Test Your Relay covers that route.
            if route == .direct && !relay.usesOwnRelay(server.id) {
                Button {
                    Task { await sendTest(critical: false) }
                } label: {
                    Label("Send Test Push", systemImage: "paperplane")
                }
                .disabled(isSendingTest)
                if PushRelayManager.criticalAlertsAvailable && criticalAlerts {
                    Button {
                        Task { await sendTest(critical: true) }
                    } label: {
                        Label("Send Test Critical Alert", systemImage: "exclamationmark.triangle")
                    }
                    .disabled(isSendingTest)
                }
            }
        } header: {
            Text("Status")
        } footer: {
            Text("Girafana's background check keeps running. It catches alerts that don't come through Instant Push and skips the ones that already did.")
        }
    }

    // MARK: Actions

    private func setEnabled(_ enabled: Bool) async {
        feedback = nil
        if enabled {
            do {
                try await relay.enable(for: server)
                // With the user's own relay, the setup below says what to do next.
                if !relay.choseOwnRelay(server.id) {
                    show("Instant Push is on. Now add the webhook URL to Alertmanager or Grafana.")
                }
            } catch {
                show(error.localizedDescription, isError: true)
            }
        } else {
            await relay.disable(for: server)
        }
        syncFromManager()
    }

    private func sendTest(critical: Bool) async {
        isSendingTest = true
        defer { isSendingTest = false }
        do {
            try await relay.sendTest(for: server, critical: critical)
            // Critical Alerts are not held back by Focus, so that hint only fits the normal test.
            show(critical
                ? "Sent! It should arrive in a few seconds."
                : "Sent! It should arrive in a few seconds. If Focus is on, check Notification Center.")
        } catch {
            show(error.localizedDescription, isError: true)
        }
    }

    private func syncFromManager() {
        isOn = relay.isEnabled(for: server.id)
        criticalAlerts = relay.state.criticalAlerts
        route = relay.choseOwnRelay(server.id) ? .ownRelay : .direct
    }

    private func show(_ message: String, isError: Bool = false) {
        feedback = message
        feedbackIsError = isError
    }

    static let directAlertmanagerFooter = "Add this to alertmanager.yml and put the girafana route first under routes and the other one last. Replace default with your top-level route's receiver, so your usual notifications keep coming."
    static let ownRelayAlertmanagerFooter = "Add this to alertmanager.yml and put the girafana route first under routes and the other one last. Replace default with your top-level route's receiver, so your usual notifications keep coming. If you used Direct before, replace your existing girafana receiver with this one. If Alertmanager isn't in the same compose file as your relay, use your relay's address instead of girafana-relay and add ports: [\"8080:8080\"] to the relay's service."

    /// Where Alertmanager or Grafana reaches the user's relay on the same Docker network.
    static let ownRelayWebhookURL = "http://girafana-relay:8080/v1/webhook"
    /// A fixed version, not latest: docker compose up -d keeps running an image it already has,
    /// and relays before 1.0.0 take alerts without credentials.
    static let ownRelayImage = "ghcr.io/girafana/girafana-relay:1.0.0"
    static let ownRelayTestCommand = "docker compose exec girafana-relay /girafana-relay -test"

    static func composeSnippet(token: String, key: String, upstream: URL) -> String {
        var environment = """
              RELAY_FORWARD_TOKEN: \(token)
              RELAY_SEAL_KEY: \(key)
        """
        if upstream != PushRelayManager.defaultRelayURL {
            environment += "\n      RELAY_UPSTREAM: \(upstream.absoluteString)"
        }
        return """
        services:
          girafana-relay:
            image: \(ownRelayImage)
            restart: unless-stopped
            environment:
        \(environment)
        """
    }

    /// Grafana's notification policies, after the contact point steps. As in Alertmanager, the
    /// default policy only gets an alert no nested policy matched, so a last policy without
    /// matchers keeps the user's usual contact point getting what it got before.
    static let grafanaPolicySteps = [
        "3. In Notification policies, under the default policy, add a policy with no matchers that uses this contact point. Put it first and turn on Continue matching.",
        "4. Add one more policy with no matchers that uses the default policy's contact point. Put it last, so alerts your own policies don't match still reach you the usual way.",
    ]

    /// The girafana route goes first, with continue: true, so it gets every alert and the user's
    /// routes still run. A route's own receiver only gets an alert none of its routes matched, so
    /// the last route sends those to the user's default receiver, as before.
    /// `credentials` (gfi_…) are for the user's own relay, which takes only requests that carry them.
    static func alertmanagerSnippet(url: String, credentials: String? = nil) -> String {
        var snippet = """
        route:
          routes:
            - receiver: girafana
              continue: true
            # Your own routes stay here, unchanged.
            - receiver: default # Your top-level route's receiver, for alerts your own routes don't match

        receivers:
          - name: girafana
            webhook_configs:
              - url: \(url)
                send_resolved: true
        """
        if let credentials {
            snippet += """

                    http_config:
                      authorization:
                        credentials: \(credentials)
            """
        }
        return snippet
    }
}
