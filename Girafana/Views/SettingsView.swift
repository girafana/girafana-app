import SwiftUI
import UserNotifications
#if os(macOS)
import AppKit
#endif

// MARK: - Server Identity Badge

struct ServerIdentityBadge: View {
    let server: ServerProfile
    var size: CGFloat = 26

    private var monogram: String {
        let trimmed = server.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        if let first = trimmed.first {
            return String(first).uppercased()
        }
        return "G"
    }

    var body: some View {
        let tint = server.color.swiftUIColor
        let shape = RoundedRectangle.girafanaIcon(size: size)

        if let customData = server.customIconData,
           let decoded = ServerIconCodec.cachedIcon(for: customData)
        {
            ZStack {
                if decoded.hasTransparency {
                    shape.fill(tint.opacity(0.16))
                    Image(decorative: decoded.cgImage, scale: 2.0)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFit()
                        .padding(max(1.5, size * 0.12))
                    shape.strokeBorder(tint.opacity(0.32), lineWidth: 1)
                } else {
                    Image(decorative: decoded.cgImage, scale: 2.0)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFill()
                        .frame(width: size, height: size)
                        .clipShape(shape)
                    shape.strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.75)
                }
            }
            .frame(width: size, height: size)
            .accessibilityHidden(true)
        } else {
            let resolvedSymbol: String? = {
                if let custom = server.iconName, !custom.isEmpty {
                    return custom
                }
                if server.isDemo {
                    return "sparkles"
                }
                return nil
            }()

            ZStack {
                shape.fill(tint.opacity(0.16))
                shape.strokeBorder(tint.opacity(0.32), lineWidth: 1)

                if let symbol = resolvedSymbol {
                    Image(systemName: symbol)
                        .font(.system(size: size * 0.48, weight: .semibold))
                        .foregroundStyle(tint)
                } else {
                    Text(monogram)
                        .font(.system(size: size * 0.52, weight: .bold, design: .rounded))
                        .foregroundStyle(tint)
                }
            }
            .frame(width: size, height: size)
            .accessibilityHidden(true)
        }
    }
}

// MARK: - Reusable Server Switcher Menu

/// The iPhone's server switcher, on the leading side of every tab (`girafanaTabRoot`). On iPad
/// and Mac each server has its own section in the sidebar instead.
struct ServerSwitcherMenu: View {
    @Environment(AppState.self) private var appState
    @Environment(PurchaseManager.self) private var purchases
    @State private var showingAddServer = false

    private var usesNativeToolbarGlass: Bool {
        if #available(iOS 26.0, macOS 26.0, *) {
            return true
        }
        return false
    }

    var body: some View {
        if let active = appState.activeServer {
            menu(active: active)
                .help("Switch Grafana server")
                .sheet(isPresented: $showingAddServer) {
                    ServerEditorSheet(editing: nil)
                        .environment(appState)
                        .environment(purchases)
                }
        }
    }

    private func menu(active: ServerProfile) -> some View {
        Menu {
            if !appState.realServers.isEmpty {
                Section("Grafana Servers") {
                    ForEach(appState.realServers) { server in
                        let firing = appState.alertsByServer[server.id]?.firingCount ?? 0
                        Button {
                            if case .pinnedDashboard(let pinID) = appState.selectedTab,
                               appState.pinnedDashboard(id: pinID)?.serverID != server.id
                            {
                                appState.selectedTab = .dashboards
                            }
                            Task { await appState.switchServer(to: server.id) }
                        } label: {
                            HStack {
                                Text(firing > 0 ? "\(server.displayName) (\(firing) alert\(firing == 1 ? "" : "s"))" : server.displayName)
                                if server.id == active.id {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                }
            }

            if appState.isDemoActive {
                Divider()
                Button {
                    Task { await appState.exitDemoMode() }
                } label: {
                    Label("Exit Demo Mode", systemImage: "xmark.circle")
                }
            }

            Divider()

            Button {
                if appState.canAddAnotherRealServer(isPro: purchases.isPro) {
                    showingAddServer = true
                } else {
                    appState.presentPaywall(for: .unlimitedServers)
                }
            } label: {
                Label(
                    appState.canAddAnotherRealServer(isPro: purchases.isPro) ? "Add Server…" : "Add Server (Pro)…",
                    systemImage: "plus"
                )
            }

            Button {
                appState.selectedTab = .settings
            } label: {
                Label("Manage Servers…", systemImage: "server.rack")
            }
        } label: {
            label(active: active)
        }
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .accessibilityLabel("Server")
        .accessibilityValue(active.displayName)
        .accessibilityHint("Switches the Grafana server")
    }

    private func label(active: ServerProfile) -> some View {
        HStack(spacing: GirafanaSpacing.s) {
            ServerIdentityBadge(server: active, size: 18)
            Text(active.displayName)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
                .truncationMode(.tail)
            Image(systemName: "chevron.up.chevron.down")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: 180, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, usesNativeToolbarGlass ? GirafanaSpacing.xxs : GirafanaSpacing.s)
        .padding(.vertical, usesNativeToolbarGlass ? 0 : GirafanaSpacing.xs)
        .background {
            if !usesNativeToolbarGlass {
                Capsule().fill(Color.girafanaTertiaryFill)
            }
        }
    }
}

// MARK: - Reusable Custom HTTP Header Editor Row

struct CustomHeaderEditorRow: View {
    @Binding var header: CustomHTTPHeader
    let onRemove: () -> Void
    @State private var revealValue = false

    private var looksSensitive: Bool {
        let lower = header.name.lowercased()
        return lower.contains("secret") || lower.contains("token") || lower.contains("key") || lower.contains("auth") || lower.contains("cookie")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: GirafanaSpacing.xs) {
            HStack(spacing: GirafanaSpacing.s) {
                TextField("Header Name", text: $header.name, prompt: Text("CF-Access-Client-Id"))
                    .girafanaCodeInput()
                    .font(.subheadline)
                Button(role: .destructive, action: onRemove) {
                    Image(systemName: "minus.circle.fill")
                        .foregroundStyle(.red.opacity(0.85))
                        .girafanaTouchArea()
                }
                .buttonStyle(.plain)
                .help("Remove header")
                .accessibilityLabel("Remove header")
            }

            HStack(spacing: GirafanaSpacing.s) {
                if looksSensitive && !revealValue {
                    SecureField("Header Value", text: $header.value, prompt: Text("Value"))
                        .girafanaCodeInput()
                        .font(.subheadline)
                } else {
                    TextField("Header Value", text: $header.value, prompt: Text("Value"))
                        .girafanaCodeInput()
                        .font(.subheadline)
                }

                if looksSensitive {
                    Button {
                        revealValue.toggle()
                    } label: {
                        Image(systemName: revealValue ? "eye.slash" : "eye")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .girafanaTouchArea()
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(revealValue ? "Hide Value" : "Show Value")
                }
            }
        }
        .padding(.vertical, GirafanaSpacing.xxxs)
    }
}

// MARK: - Add / Edit Server Sheet

struct ServerEditorSheet: View {
    let editing: ServerProfile?

    @Environment(AppState.self) private var appState
    @Environment(PurchaseManager.self) private var purchases
    @Environment(\.dismiss) private var dismiss

    @State private var nameText: String = ""
    @State private var urlText: String = ""
    @State private var authMethod: ServerAuthMethod = .bearerToken
    @State private var usernameText: String = ""
    @State private var tokenText: String = ""
    @State private var customHeaders: [CustomHTTPHeader] = []
    @State private var initialHeaders: [CustomHTTPHeader] = []
    @State private var allowInvalidTLS: Bool = false
    @State private var alertsEnabled: Bool = true
    @State private var badgeColor: ServerBadgeColor = .blue
    @State private var iconName: String? = nil
    @State private var customIconData: Data? = nil
    @State private var showingIconImporter = false
    @State private var isImportingIcon = false
    @State private var iconImportError: String?
    @State private var isTesting = false
    @State private var errorMessage: String?
    @State private var confirmDelete = false
    @State private var paywallFeature: ProFeature?
    @State private var tokenSetup: TokenSetupSheet?
    @State private var tokenSetupNote: String?
    @State private var initialSnapshot: FormSnapshot?
    @State private var confirmDiscard = false

    private struct FormSnapshot: Equatable {
        var name: String
        var url: String
        var authMethod: ServerAuthMethod
        var username: String
        var token: String
        var headers: [CustomHTTPHeader]
        var allowInvalidTLS: Bool
        var alertsEnabled: Bool
        var badgeColor: ServerBadgeColor
        var iconName: String?
        var customIconData: Data?
    }

    private var currentSnapshot: FormSnapshot {
        FormSnapshot(
            name: nameText,
            url: urlText,
            authMethod: authMethod,
            username: usernameText,
            token: tokenText,
            headers: customHeaders,
            allowInvalidTLS: allowInvalidTLS,
            alertsEnabled: alertsEnabled,
            badgeColor: badgeColor,
            iconName: iconName,
            customIconData: customIconData
        )
    }

    private var hasUnsavedChanges: Bool {
        guard let initialSnapshot else { return false }
        return currentSnapshot != initialSnapshot
    }

    private func cancel() {
        if hasUnsavedChanges {
            confirmDiscard = true
        } else {
            dismiss()
        }
    }

    private var isEditing: Bool { editing != nil }
    private var isEditingDemo: Bool { editing?.isDemo == true }

    private var canSubmit: Bool {
        if isTesting { return false }
        if isEditingDemo { return true }
        let hasURL = !urlText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard hasURL else { return false }
        let hasSecret = !tokenText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        switch authMethod {
        case .anonymous:
            return true
        case .bearerToken:
            let canReuseExistingSecret = isEditing && editing?.authMethod == .bearerToken
            return hasSecret || canReuseExistingSecret
        case .basicAuth:
            let hasUser = !usernameText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let canReuseExistingSecret = isEditing && editing?.authMethod == .basicAuth
            return hasUser && (hasSecret || canReuseExistingSecret)
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                if isEditingDemo {
                    Section {
                        TextField("Name", text: $nameText)
                        LabeledContent("Mode", value: "Offline Demo Server")
                    } header: {
                        Text("Demo Server")
                    } footer: {
                        Text("Built-in offline demo with sample Orbit Cloud dashboards, Loki logs, and alerts. No network requests are made.")
                    }
                } else {
                    Section {
                        TextField("Name", text: $nameText, prompt: Text("Production, Homelab"))
                        TextField("Server URL", text: $urlText, prompt: Text("https://grafana.example.com"))
                            .girafanaURLInput()

                        Picker("Authentication", selection: $authMethod) {
                            ForEach(ServerAuthMethod.allCases) { method in
                                Text(method.label).tag(method)
                            }
                        }

                        switch authMethod {
                        case .anonymous:
                            EmptyView()
                        case .basicAuth:
                            TextField("Username", text: $usernameText, prompt: Text("admin"))
                                .girafanaCodeInput()
                            HStack(spacing: GirafanaSpacing.s) {
                                SecureField(
                                    (isEditing && editing?.authMethod == .basicAuth) ? "New Password" : "Password",
                                    text: $tokenText,
                                    prompt: Text((isEditing && editing?.authMethod == .basicAuth) ? "Optional" : "Password")
                                )
                                .girafanaCodeInput()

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
                        case .bearerToken:
                            HStack(spacing: GirafanaSpacing.s) {
                                SecureField(
                                    (isEditing && editing?.authMethod == .bearerToken) ? "New Token" : "Service Token",
                                    text: $tokenText,
                                    prompt: Text((isEditing && editing?.authMethod == .bearerToken) ? "Optional" : "glsa_...")
                                )
                                .girafanaCodeInput()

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

                            Button {
                                if purchases.isPro {
                                    tokenSetupNote = nil
                                    if let connection = tokenSetupConnection {
                                        tokenSetup = TokenSetupSheet(connection: connection)
                                    }
                                } else {
                                    paywallFeature = .grafanaSetup
                                }
                            } label: {
                                Label(
                                    purchases.isPro ? "Create Token with Admin Sign-In…" : "Create Token with Admin Sign-In (Pro)…",
                                    systemImage: "person.badge.key"
                                )
                            }
                            .disabled(tokenSetupConnection == nil)

                            if let tokenSetupNote {
                                Text(tokenSetupNote)
                                    .font(.footnote)
                                    .foregroundStyle(SemanticColor.green.swiftUIColor)
                            }
                        }
                    } header: {
                        Text("Connection")
                    } footer: {
                        switch authMethod {
                        case .anonymous:
                            Text("Connects without an Authorization header. Works with public instances (like play.grafana.org) or self-hosted Grafana with anonymous access enabled.")
                        case .basicAuth:
                            Text(isEditing && editing?.authMethod == .basicAuth
                                 ? "Leave the password blank to keep the existing Keychain password for this server."
                                 : "Authenticates with HTTP Basic Auth. Credentials are stored locally in your Apple Keychain.")
                        case .bearerToken:
                            Text(isEditing && editing?.authMethod == .bearerToken
                                 ? "Leave the token blank to keep the existing Keychain token for this server."
                                 : "Create a Viewer token in Grafana under Administration → Service Accounts. Stored locally in your Keychain.")
                        }
                    }

                    Section {
                        ForEach($customHeaders) { $header in
                            CustomHeaderEditorRow(header: $header) {
                                customHeaders.removeAll { $0.id == header.id }
                            }
                        }

                        HStack(spacing: GirafanaSpacing.l) {
                            Button {
                                if purchases.isPro {
                                    customHeaders.append(CustomHTTPHeader())
                                } else {
                                    paywallFeature = .customProxyHeaders
                                }
                            } label: {
                                Label(
                                    purchases.isPro ? "Add Header" : "Add Header (Pro)",
                                    systemImage: "plus.circle"
                                )
                            }

                            Spacer()

                            Button {
                                if purchases.isPro {
                                    addCloudflareAccessHeaders()
                                } else {
                                    paywallFeature = .customProxyHeaders
                                }
                            } label: {
                                Label("Cloudflare Access", systemImage: "cloud.fill")
                                    .font(.caption.weight(.semibold))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }

                        Toggle("Trust Self-Signed Certificate", isOn: $allowInvalidTLS)
                    } header: {
                        HStack(spacing: GirafanaSpacing.xs) {
                            Text("Reverse Proxy & TLS")
                            if !purchases.isPro {
                                Text("Headers: Pro")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(Color.accentColor)
                            }
                        }
                    } footer: {
                        Text("Add custom HTTP headers for Cloudflare Access, Authelia, Authentik, or Traefik proxies (stored in Keychain). Only trust self-signed TLS certificates for servers on your trusted LAN or VPN.")
                    }
                }

                Section("Appearance & Monitoring") {
                    VStack(alignment: .leading, spacing: GirafanaSpacing.m) {
                        Text("Server Color")
                            .font(.subheadline)
                        HStack(spacing: 0) {
                            ForEach(ServerBadgeColor.allCases) { color in
                                let isSelected = badgeColor == color
                                Button {
                                    badgeColor = color
                                } label: {
                                    ZStack {
                                        RoundedRectangle.girafanaTile
                                            .fill(color.swiftUIColor.opacity(isSelected ? 1 : 0.22))
                                            .frame(width: 28, height: 28)
                                        RoundedRectangle.girafanaTile
                                            .strokeBorder(color.swiftUIColor.opacity(isSelected ? 1 : 0.45), lineWidth: 1)
                                            .frame(width: 28, height: 28)
                                        if isSelected {
                                            Image(systemName: "checkmark")
                                                .font(.caption.weight(.bold))
                                                .foregroundStyle(.white)
                                        }
                                    }
                                    // A 44 pt touch area per swatch; the row has no extra spacing.
                                    .frame(width: 44, height: 44)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(color.label)
                                .accessibilityAddTraits(isSelected ? .isSelected : [])
                            }
                        }
                        .padding(.vertical, GirafanaSpacing.xxxs)
                    }

                    VStack(alignment: .leading, spacing: GirafanaSpacing.m) {
                        Text("Server Icon")
                            .font(.subheadline)

                        let previewProfile = ServerProfile(
                            name: nameText.trimmingCharacters(in: .whitespacesAndNewlines),
                            baseURL: urlText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                ? "https://grafana.local"
                                : urlText.trimmingCharacters(in: .whitespacesAndNewlines),
                            color: badgeColor,
                            iconName: iconName,
                            customIconData: customIconData,
                            isDemo: editing?.isDemo ?? false
                        )

                        HStack(spacing: GirafanaSpacing.m) {
                            ServerIdentityBadge(server: previewProfile, size: 36)

                            VStack(alignment: .leading, spacing: GirafanaSpacing.xxxs) {
                                HStack(spacing: GirafanaSpacing.s) {
                                    Button {
                                        showingIconImporter = true
                                    } label: {
                                        if isImportingIcon {
                                            HStack(spacing: GirafanaSpacing.xs) {
                                                GirafanaSpinner(size: 12, lineWidth: 1.75)
                                                Text("Importing…")
                                            }
                                        } else {
                                            Label(
                                                customIconData == nil ? "Choose Image…" : "Replace Image…",
                                                systemImage: "photo"
                                            )
                                        }
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                    .disabled(isImportingIcon)

                                    if customIconData != nil {
                                        Button("Remove", role: .destructive) {
                                            customIconData = nil
                                            iconImportError = nil
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.small)
                                    }
                                }
                                Text("PNG, SVG, or JPG")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }

                            Spacer(minLength: 0)
                        }
                        .padding(.vertical, GirafanaSpacing.xxxs)

                        if let iconImportError {
                            Text(iconImportError)
                                .font(.caption)
                                .foregroundStyle(.red)
                        }

                        let tint = badgeColor.swiftUIColor
                        let monogramLetter: String = {
                            let source = nameText.trimmingCharacters(in: .whitespacesAndNewlines)
                            if let first = source.first { return String(first).uppercased() }
                            let host = URL(string: urlText.trimmingCharacters(in: .whitespacesAndNewlines))?.host
                                ?? urlText.trimmingCharacters(in: .whitespacesAndNewlines)
                            if let first = host.first { return String(first).uppercased() }
                            return "G"
                        }()
                        // 34 pt tiles in 44 pt cells: each one is a full touch target.
                        let columns = [GridItem(.adaptive(minimum: 44, maximum: 48), spacing: 0)]
                        LazyVGrid(columns: columns, alignment: .leading, spacing: 0) {
                            let isLetterSelected = customIconData == nil && iconName == nil
                            Button {
                                customIconData = nil
                                iconName = nil
                                iconImportError = nil
                            } label: {
                                ZStack {
                                    RoundedRectangle.girafanaTile
                                        .fill(isLetterSelected ? tint : tint.opacity(0.14))
                                        .frame(width: 34, height: 34)
                                    RoundedRectangle.girafanaTile
                                        .strokeBorder(tint.opacity(isLetterSelected ? 1 : 0.30), lineWidth: 1)
                                        .frame(width: 34, height: 34)
                                    Text(monogramLetter)
                                        .font(.system(size: 15, weight: .bold, design: .rounded))
                                        .foregroundStyle(isLetterSelected ? Color.white : tint)
                                }
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help("Letter (\(monogramLetter))")
                            .accessibilityLabel("Letter \(monogramLetter)")
                            .accessibilityAddTraits(isLetterSelected ? .isSelected : [])

                            ForEach(ServerBadgeIcon.allCases) { icon in
                                let isSelected = customIconData == nil && iconName == icon.symbolName
                                Button {
                                    customIconData = nil
                                    iconName = icon.symbolName
                                    iconImportError = nil
                                } label: {
                                    ZStack {
                                        RoundedRectangle.girafanaTile
                                            .fill(isSelected ? tint : tint.opacity(0.14))
                                            .frame(width: 34, height: 34)
                                        RoundedRectangle.girafanaTile
                                            .strokeBorder(tint.opacity(isSelected ? 1 : 0.30), lineWidth: 1)
                                            .frame(width: 34, height: 34)
                                        Image(systemName: icon.symbolName)
                                            .font(.system(size: 14, weight: .semibold))
                                            .foregroundStyle(isSelected ? Color.white : tint)
                                    }
                                    .frame(width: 44, height: 44)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .help(icon.label)
                                .accessibilityLabel(icon.label)
                                .accessibilityAddTraits(isSelected ? .isSelected : [])
                            }
                        }
                        .padding(.vertical, GirafanaSpacing.xxxs)
                    }

                    Toggle("Monitor Alerts in Background", isOn: $alertsEnabled)
                }

                if let errorMessage {
                    Section {
                        HStack(spacing: GirafanaSpacing.s) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.red)
                            Text(errorMessage)
                                .font(.footnote)
                                .foregroundStyle(.red)
                        }
                    }
                }

                #if os(iOS)
                if editing != nil {
                    Section {
                        Button("Delete Server", role: .destructive) {
                            confirmDelete = true
                        }
                    }
                }
                #endif
            }
            .confirmationDialog(
                "Remove \(editing?.displayName ?? "")?",
                isPresented: $confirmDelete,
                titleVisibility: .visible
            ) {
                Button("Delete Server & Token", role: .destructive) {
                    guard let existing = editing else { return }
                    Task {
                        await appState.deleteServer(id: existing.id)
                        dismiss()
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This removes the server's Keychain credentials, favorites, and pinned widget panels from this device.")
            }
            .girafanaGroupedFormStyle()
            .girafanaScreen(isEditing ? "Edit Server" : "Add Grafana Server")
            .toolbar {
                #if os(macOS)
                if editing != nil {
                    // macOS puts destructive actions at the leading edge of the sheet's bottom bar.
                    ToolbarItem(placement: .destructiveAction) {
                        Button("Delete Server", role: .destructive) {
                            confirmDelete = true
                        }
                        .foregroundStyle(.red)
                    }
                }
                #endif
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { cancel() }
                        .confirmationDialog(
                            isEditing ? "Discard your changes?" : "Discard this new server?",
                            isPresented: $confirmDiscard,
                            titleVisibility: .visible
                        ) {
                            Button("Discard", role: .destructive) { dismiss() }
                            Button("Keep Editing", role: .cancel) {}
                        } message: {
                            Text(isEditing ? "Your changes won’t be saved." : "This server won’t be added.")
                        }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        Task { await save() }
                    } label: {
                        if isTesting {
                            GirafanaSpinner(size: 14, lineWidth: 2)
                        } else {
                            Text(isEditing ? "Save" : "Connect")
                                .fontWeight(.semibold)
                        }
                    }
                    .disabled(!canSubmit)
                }
            }
            .onAppear {
                if let editing {
                    nameText = editing.name
                    urlText = editing.baseURL
                    authMethod = editing.authMethod
                    usernameText = editing.username ?? ""
                    allowInvalidTLS = editing.allowInvalidTLS
                    alertsEnabled = editing.alertsEnabled
                    badgeColor = editing.color
                    iconName = editing.iconName
                    customIconData = editing.customIconData
                    let loaded = appState.customHeaders(for: editing.id)
                    customHeaders = loaded
                    initialHeaders = loaded
                } else {
                    // Pick a fresh default color for new servers
                    let used = Set(appState.servers.map(\.color))
                    badgeColor = ServerBadgeColor.allCases.first(where: { !used.contains($0) }) ?? .blue
                }
                if initialSnapshot == nil {
                    initialSnapshot = currentSnapshot
                }
            }
            .interactiveDismissDisabled(hasUnsavedChanges || isTesting)
            .fileImporter(
                isPresented: $showingIconImporter,
                allowedContentTypes: ServerIconCodec.supportedContentTypes,
                allowsMultipleSelection: false
            ) { result in
                switch result {
                case .success(let urls):
                    guard let url = urls.first else { return }
                    isImportingIcon = true
                    iconImportError = nil
                    Task {
                        do {
                            let encoded = try await ServerIconCodec.importIcon(from: url)
                            customIconData = encoded
                            iconImportError = nil
                        } catch {
                            iconImportError = error.localizedDescription
                        }
                        isImportingIcon = false
                    }
                case .failure(let error):
                    iconImportError = error.localizedDescription
                }
            }
            .sheet(item: $paywallFeature) { feature in
                PaywallView(highlightedFeature: feature)
                    .environment(purchases)
            }
            .sheet(item: $tokenSetup) { sheet in
                GrafanaAdminSignInSheet(
                    connection: sheet.connection,
                    purpose: .createToken,
                    suggestedUsername: usernameText.trimmingCharacters(in: .whitespacesAndNewlines)
                ) { outcome in
                    if case .token(let token) = outcome {
                        tokenText = token
                        tokenSetupNote = "Token created. Save to connect."
                    }
                }
                .environment(purchases)
            }
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 500)
        #endif
    }

    /// The token sheet, with the URL and headers as they were in the form when the user opened it.
    private struct TokenSetupSheet: Identifiable {
        let id = UUID()
        let connection: GrafanaAdminSetup.Connection
    }

    /// Where the admin sign-in for a new token goes: the URL and headers in the form.
    private var tokenSetupConnection: GrafanaAdminSetup.Connection? {
        guard !urlText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let url = ServerProfile(baseURL: urlText).normalizedBaseURL,
              url.host?.isEmpty == false
        else { return nil }
        let headers = customHeaders.filter(\.isValid).map {
            CustomHTTPHeader(id: $0.id, name: $0.trimmedName, value: $0.trimmedValue)
        }
        return GrafanaAdminSetup.Connection(baseURL: url, customHeaders: headers, allowInvalidTLS: allowInvalidTLS)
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

    private func save() async {
        isTesting = true
        errorMessage = nil
        defer { isTesting = false }

        if let existing = editing, existing.isDemo {
            var updated = existing
            let trimmedName = nameText.trimmingCharacters(in: .whitespacesAndNewlines)
            updated.name = trimmedName.isEmpty ? "Orbit Cloud Demo" : trimmedName
            updated.alertsEnabled = alertsEnabled
            updated.color = badgeColor
            updated.iconName = iconName
            updated.customIconData = customIconData
            appState.updateServerMetadata(updated)
            dismiss()
            return
        }

        let cleanedHeaders = customHeaders.filter(\.isValid).map {
            CustomHTTPHeader(id: $0.id, name: $0.trimmedName, value: $0.trimmedValue)
        }
        let trimmedUser = usernameText.trimmingCharacters(in: .whitespacesAndNewlines)

        // If editing and connection parameters did not change, update metadata directly without requiring network
        if let existing = editing,
           tokenText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           urlText.trimmingCharacters(in: .whitespacesAndNewlines) == existing.baseURL,
           authMethod == existing.authMethod,
           (authMethod != .basicAuth || trimmedUser == (existing.username ?? "")),
           allowInvalidTLS == existing.allowInvalidTLS,
           cleanedHeaders == initialHeaders
        {
            var updated = existing
            let trimmedName = nameText.trimmingCharacters(in: .whitespacesAndNewlines)
            updated.name = trimmedName.isEmpty ? existing.hostDisplay : trimmedName
            updated.alertsEnabled = alertsEnabled
            updated.color = badgeColor
            updated.iconName = iconName
            updated.customIconData = customIconData
            appState.updateServerMetadata(updated)
            dismiss()
            return
        }

        do {
            _ = try await appState.connectServer(
                id: editing?.id,
                name: nameText,
                baseURL: urlText,
                token: tokenText.isEmpty ? nil : tokenText,
                authMethod: authMethod,
                username: authMethod == .basicAuth ? trimmedUser : nil,
                customHeaders: cleanedHeaders,
                allowInvalidTLS: allowInvalidTLS,
                alertsEnabled: alertsEnabled,
                color: badgeColor,
                iconName: iconName,
                customIconData: customIconData,
                makeActive: editing == nil || editing?.id == appState.activeServerID
            )
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

// MARK: - Settings View

struct SettingsView: View {
    @Environment(AppState.self) private var appState
    @Environment(PurchaseManager.self) private var purchases
    @Environment(\.scenePhase) private var scenePhase
    @State private var showingAddServer = false
    @State private var editingServer: ServerProfile?
    @State private var showingPrivacySheet = false
    @State private var confirmSignOutAll = false
    @State private var notificationFeedback: String?
    @State private var notificationFeedbackIsError = false
    @State private var notificationsEnabled = false
    @State private var notifyOnResolved = true
    @State private var isSyncingToggle = false
    @State private var permissionStatus: UNAuthorizationStatus = .notDetermined
    @State private var awaitingSettingsReturn = false

    @State private var rotationInterval: RotationInterval = .s30
    @State private var rotationScope: RotationScope = .all
    @State private var keepScreenAwake = true

    @State private var displayScale: DisplayScale = .standard
    @State private var dashboardDensity: DashboardDensity = .comfortable
    @State private var columnOverride: ColumnOverride = .auto
    @State private var appearanceMode: AppearanceMode = .system
    @State private var showStatSparklines = true

    var body: some View {
        NavigationStack {
            Form {
                // Branded Header
                Section {
                    HStack(spacing: GirafanaSpacing.l) {
                        Image("GiraffeMascot")
                            .resizable()
                            .scaledToFill()
                            .frame(width: 52, height: 52)
                            .clipShape(.girafanaIcon(size: 52))

                        VStack(alignment: .leading, spacing: GirafanaSpacing.xxs) {
                            #if os(macOS)
                            let headerTitle = appState.hasMultipleServers
                                ? "Girafana"
                                : (appState.activeServer?.displayName ?? "Girafana")
                            #else
                            let headerTitle = appState.activeServer?.displayName ?? "Girafana"
                            #endif
                            HStack(spacing: GirafanaSpacing.xs) {
                                Text(headerTitle)
                                    .font(.headline)
                                    .lineLimit(1)
                                Text(appState.isDemoActive ? "Offline Demo" : "Connected")
                                    .font(.caption2.weight(.semibold))
                                    .girafanaPillPadding(.small)
                                    .background(
                                        (appState.isDemoActive ? Color.teal : SemanticColor.green.swiftUIColor).opacity(0.16),
                                        in: Capsule()
                                    )
                                    .foregroundStyle(appState.isDemoActive ? AnyShapeStyle(.primary) : AnyShapeStyle(SemanticColor.green.swiftUIColor))
                            }
                            HStack(spacing: GirafanaSpacing.xs) {
                                #if os(macOS)
                                if appState.hasMultipleServers {
                                    Image(systemName: "server.rack")
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                    Text("\(appState.realServerCount) Grafana servers configured")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                } else if let active = appState.activeServer {
                                    Image(systemName: "server.rack")
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                    Text(active.hostDisplay)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                } else {
                                    Text("Not configured")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                #else
                                if let active = appState.activeServer, !active.isDemo {
                                    Image(systemName: "server.rack")
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                    Text(active.hostDisplay)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                } else if appState.activeServer == nil {
                                    Text("Not configured")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                if appState.hasMultipleServers {
                                    Text("· \(appState.realServerCount) servers")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                #endif
                            }
                        }
                    }
                    .padding(.vertical, GirafanaSpacing.xxs)
                }

                // Girafana Pro
                Section {
                    if purchases.isPro {
                        HStack(spacing: GirafanaSpacing.m) {
                            Image(systemName: "checkmark.seal.fill")
                                .font(.title3)
                                .foregroundStyle(SemanticColor.green.swiftUIColor)
                            VStack(alignment: .leading, spacing: GirafanaSpacing.xxxs) {
                                Text(purchases.entitlement.statusSummary)
                                    .font(.subheadline.weight(.semibold))
                                if let exp = purchases.entitlement.expirationDate {
                                    Text("Renews \(exp.formatted(date: .abbreviated, time: .omitted))")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                } else {
                                    Text("Universal unlock active on iPhone, iPad, and Mac")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .padding(.vertical, GirafanaSpacing.xxxs)
                    } else {
                        Button {
                            appState.presentPaywall()
                        } label: {
                            HStack(spacing: GirafanaSpacing.m) {
                                ZStack {
                                    RoundedRectangle.girafanaTile
                                        .fill(Color.accentColor.opacity(0.15))
                                        .frame(width: 36, height: 36)
                                    Image(systemName: "sparkles")
                                        .font(.subheadline.weight(.bold))
                                        .foregroundStyle(Color.accentColor)
                                }
                                VStack(alignment: .leading, spacing: GirafanaSpacing.xxxs) {
                                    Text("Upgrade to Girafana Pro")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                    Text("Unlimited servers, Wallboard rotation, Loki Live Tail, custom headers & widgets · Lifetime or Annual")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                Spacer(minLength: 4)
                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.vertical, GirafanaSpacing.xxs)
                        }
                        .buttonStyle(.plain)
                    }
                }

                // Grafana Servers
                Section {
                    ForEach(appState.realServers) { server in
                        serverRow(server)
                    }

                    Button {
                        if appState.canAddAnotherRealServer(isPro: purchases.isPro) {
                            showingAddServer = true
                        } else {
                            appState.presentPaywall(for: .unlimitedServers)
                        }
                    } label: {
                        HStack {
                            Label("Add Grafana Server", systemImage: "plus.circle.fill")
                            Spacer()
                            if !appState.canAddAnotherRealServer(isPro: purchases.isPro) {
                                Text("PRO")
                                    .font(.caption2.weight(.bold))
                                    .girafanaPillPadding(.small)
                                    .background(Color.accentColor.opacity(0.16), in: Capsule())
                                    // Primary text: accent text on its own light tint is under 4.5:1.
                                    .foregroundStyle(Color.primary)
                            }
                        }
                    }

                    #if os(iOS)
                    Button {
                        appState.isSendingToAppleTV = true
                    } label: {
                        Label("Sign In on Apple TV", systemImage: "appletv")
                    }
                    #endif
                } header: {
                    Text(appState.hasMultipleServers ? "Grafana Servers (\(appState.realServerCount))" : "Grafana Server")
                } footer: {
                    Text("Each server uses its own Keychain token and favorite dashboards. Widgets stay bound to the server they were pinned from.")
                }

                // iCloud Sync
                Section {
                    Toggle(
                        "Sync Across Devices",
                        isOn: Binding(
                            get: { appState.isICloudSyncEnabled },
                            set: { appState.setICloudSyncEnabled($0) }
                        )
                    )

                    if appState.isICloudSyncEnabled {
                        HStack {
                            Label("Status", systemImage: "icloud")
                            Spacer()
                            if appState.isSyncingICloud {
                                GirafanaSpinner(size: 14, lineWidth: 2)
                            } else if let syncedAt = appState.lastICloudSyncDate {
                                Text("Synced \(syncedAt.formatted(date: .omitted, time: .shortened))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } else {
                                Text("Ready")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }

                        Button {
                            Task { await appState.syncICloudNow() }
                        } label: {
                            Label("Sync Now", systemImage: "arrow.triangle.2.circlepath")
                        }
                        .disabled(appState.isSyncingICloud)
                    }
                } header: {
                    Text("iCloud Sync")
                } footer: {
                    Text("Syncs your Grafana server connections, favorites, pinned dashboards, and pinned widget panels via Apple iCloud, and tokens & proxy headers via end-to-end encrypted iCloud Keychain. Active server, theme, and layout stay per-device.")
                }

                // Display & Layout
                Section {
                    Picker("Text Size", selection: $displayScale) {
                        ForEach(DisplayScale.allCases) { scale in
                            Text(scale.rawValue).tag(scale)
                        }
                    }
                    .onChange(of: displayScale) { _, newValue in
                        guard !isSyncingToggle else { return }
                        var updated = appState.displayPrefs
                        updated.scale = newValue
                        appState.updateDisplayPreferences(updated)
                    }

                    Picker("Layout Density", selection: $dashboardDensity) {
                        ForEach(DashboardDensity.allCases) { density in
                            Text(density.rawValue).tag(density)
                        }
                    }
                    .onChange(of: dashboardDensity) { _, newValue in
                        guard !isSyncingToggle else { return }
                        var updated = appState.displayPrefs
                        updated.density = newValue
                        appState.updateDisplayPreferences(updated)
                    }

                    Picker("Grid Columns", selection: $columnOverride) {
                        ForEach(ColumnOverride.allCases) { col in
                            Text(col.rawValue).tag(col)
                        }
                    }
                    .onChange(of: columnOverride) { _, newValue in
                        guard !isSyncingToggle else { return }
                        var updated = appState.displayPrefs
                        updated.columns = newValue
                        appState.updateDisplayPreferences(updated)
                    }

                    Picker("Appearance", selection: $appearanceMode) {
                        ForEach(AppearanceMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .onChange(of: appearanceMode) { _, newValue in
                        guard !isSyncingToggle else { return }
                        var updated = appState.displayPrefs
                        updated.appearance = newValue
                        appState.updateDisplayPreferences(updated)
                    }

                    Toggle("Show Stat Sparklines", isOn: $showStatSparklines)
                        .onChange(of: showStatSparklines) { _, newValue in
                            guard !isSyncingToggle else { return }
                            var updated = appState.displayPrefs
                            updated.showStatSparklines = newValue
                            appState.updateDisplayPreferences(updated)
                        }

                    if appState.localLayout.hasVisualCustomizations {
                        Button(role: .destructive) {
                            appState.resetAllLocalLayouts()
                        } label: {
                            Label("Reset Saved Table & Pane Layouts", systemImage: "arrow.counterclockwise")
                        }
                    }
                } header: {
                    Text("Display & Layout")
                } footer: {
                    Text("Use Large or Wallboard text size for iPad desk stands and large macOS monitors. Resized table columns, sorting, collapsed sections, panel heights, and split pane widths are remembered locally on this device.")
                }

                // Automatic Dashboard Rotation
                Section {
                    Picker("Rotation Interval", selection: $rotationInterval) {
                        ForEach(RotationInterval.allCases) { interval in
                            Text(interval.longLabel).tag(interval)
                        }
                    }
                    .onChange(of: rotationInterval) { _, newValue in
                        guard !isSyncingToggle else { return }
                        var updated = appState.rotationPrefs
                        updated.interval = newValue
                        appState.updateRotationPreferences(updated)
                    }

                    Picker("Dashboards to Rotate", selection: $rotationScope) {
                        ForEach(RotationScope.allCases) { scope in
                            Text(scope.rawValue).tag(scope)
                        }
                    }
                    .onChange(of: rotationScope) { _, newValue in
                        guard !isSyncingToggle else { return }
                        var updated = appState.rotationPrefs
                        updated.scope = newValue
                        appState.updateRotationPreferences(updated)
                    }

                    Toggle("Keep Screen Awake While Rotating", isOn: $keepScreenAwake)
                        .onChange(of: keepScreenAwake) { _, newValue in
                            guard !isSyncingToggle else { return }
                            var updated = appState.rotationPrefs
                            updated.keepScreenAwake = newValue
                            appState.updateRotationPreferences(updated)
                        }

                    Button {
                        if appState.isRotating || appState.canUseWallboardRotation(isPro: purchases.isPro) {
                            appState.toggleRotation()
                        } else {
                            appState.presentPaywall(for: .wallboardRotation)
                        }
                    } label: {
                        HStack {
                            Label(
                                appState.isRotating ? "Stop Dashboard Rotation" : "Start Dashboard Rotation",
                                systemImage: appState.isRotating ? "stop.circle.fill" : "play.rectangle.fill"
                            )
                            Spacer()
                            if !appState.isRotating && !appState.canUseWallboardRotation(isPro: purchases.isPro) {
                                Text("PRO")
                                    .font(.caption2.weight(.bold))
                                    .girafanaPillPadding(.small)
                                    .background(Color.accentColor.opacity(0.16), in: Capsule())
                                    // Primary text: accent text on its own light tint is under 4.5:1.
                                    .foregroundStyle(Color.primary)
                            }
                        }
                    }
                    .disabled(appState.dashboards.isEmpty)
                } header: {
                    Text("Dashboard Rotation")
                } footer: {
                    Text("Automatically cycles through your dashboards and refreshes data at each step, ideal for an iPad desk display or macOS wallboard.")
                }

                // Alert Notifications
                Section {
                    Toggle(isOn: $notificationsEnabled) {
                        Label("Alert Notifications", systemImage: "bell.badge.fill")
                    }
                    .onChange(of: notificationsEnabled) { _, newValue in
                        guard !isSyncingToggle else { return }
                        Task {
                            let result = await appState.updateNotificationsEnabled(newValue)
                            await refreshPermissionStatus()
                            if result.isEnabled != newValue {
                                isSyncingToggle = true
                                notificationsEnabled = result.isEnabled
                                isSyncingToggle = false
                                notificationFeedbackIsError = true
                                notificationFeedback = result.userFacingHint
                                    ?? "Notifications are blocked in \(GirafanaSystem.notificationSettingsPath)."
                            } else {
                                notificationFeedback = nil
                                notificationFeedbackIsError = false
                            }
                        }
                    }

                    if notificationsEnabled {
                        Toggle("Notify When Resolved", isOn: $notifyOnResolved)
                            .onChange(of: notifyOnResolved) { _, newValue in
                                appState.setNotifyOnResolved(newValue)
                            }
                    }

                    LabeledContent("System Permission") {
                        Text(permissionLabel)
                            .font(.caption.weight(.semibold))
                            .girafanaPillPadding()
                            .background(permissionColor.opacity(0.15), in: Capsule())
                            .foregroundStyle(permissionColor)
                    }

                    if permissionStatus == .denied || notificationFeedbackIsError {
                        Button {
                            awaitingSettingsReturn = true
                            GirafanaSystem.openNotificationSettings()
                        } label: {
                            Label(GirafanaSystem.openNotificationSettingsLabel, systemImage: "gear")
                        }
                    }

                    Button {
                        Task { await sendTestNotification() }
                    } label: {
                        Label(
                            appState.firingAlertCount > 0 ? "Send Test Alert Notification" : "Send Test Notification",
                            systemImage: "paperplane"
                        )
                    }

                    if let checked = appState.notificationPrefs.lastCheckedAt {
                        LabeledContent("Last Alert Check", value: checked.formatted(date: .omitted, time: .shortened))
                            .font(.subheadline)
                    }

                    if let notificationFeedback {
                        Text(notificationFeedback)
                            .font(.footnote)
                            .foregroundStyle(notificationFeedbackIsError ? .red : SemanticColor.green.swiftUIColor)
                    }
                } header: {
                    Text("Notifications")
                } footer: {
                    Text("Girafana checks Grafana Alertmanager and Prometheus alert rules on open and in the background across all servers with alert monitoring enabled.")
                }

                if !appState.realServers.isEmpty {
                    PushRelaySection()
                }

                MessageChannelsSection()

                // Widgets
                Section {
                    if appState.pinnedPanels.isEmpty {
                        Text("Tap the pin icon on any dashboard stat or chart panel for default widgets, or long-press any Home Screen widget and tap Edit Widget to pick specific panels per widget.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(appState.pinnedPanels) { pinned in
                            VStack(alignment: .leading, spacing: GirafanaSpacing.xxxs) {
                                Text(pinned.panelTitle)
                                    .font(.subheadline.weight(.medium))
                                let serverLabel = appState.hasMultipleServers
                                    ? (appState.serverName(for: pinned.serverID) ?? pinned.serverName)
                                    : nil
                                let subtitle = serverLabel.map { "\($0) · \(pinned.dashboardTitle) · \(pinned.timeRange.label)" }
                                    ?? "\(pinned.dashboardTitle) · \(pinned.timeRange.label)"
                                Text(subtitle)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .onDelete { offsets in
                            for idx in offsets {
                                appState.removePinned(id: appState.pinnedPanels[idx].id)
                            }
                        }
                    }
                } header: {
                    Text("Home Screen Widgets")
                } footer: {
                    Text("Each Girafana Panels widget can show up to 4 cards (Medium) or 6 cards (Large) with panels from any connected server via Edit Widget.")
                }

                // Datasources
                Section(
                    appState.hasMultipleServers
                        ? "Datasources · \(appState.activeServer?.displayName ?? "") (\(appState.datasources.count))"
                        : "Datasources (\(appState.datasources.count))"
                ) {
                    ForEach(appState.datasources) { ds in
                        HStack(spacing: GirafanaSpacing.m) {
                            Image(systemName: iconForDatasource(ds.type))
                                .foregroundStyle(Color.accentColor)
                                .frame(width: 20)
                            Text(ds.name)
                            Spacer()
                            Text(labelForDatasource(ds.type))
                                .font(.caption.weight(.medium))
                                .girafanaPillPadding()
                                .background(Color.girafanaTertiaryFill, in: Capsule())
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Section {
                    Button(
                        appState.hasMultipleServers ? "Sign Out & Clear All Servers" : "Sign Out & Clear Token",
                        role: .destructive
                    ) {
                        if appState.hasMultipleServers {
                            confirmSignOutAll = true
                        } else {
                            appState.signOut()
                        }
                    }
                }

                // About & Legal
                Section {
                    Toggle(
                        "Offline Demo Mode",
                        isOn: Binding(
                            get: { appState.isDemoActive },
                            set: { enabled in
                                Task {
                                    if enabled {
                                        await appState.activateDemoServer()
                                    } else {
                                        await appState.exitDemoMode()
                                    }
                                }
                            }
                        )
                    )

                    LabeledContent("Version", value: appVersionLabel)

                    Button {
                        showingPrivacySheet = true
                    } label: {
                        Label("Privacy Promise", systemImage: "hand.raised.fill")
                    }

                    Link(destination: URL(string: "https://girafana.app/privacy")!) {
                        Label("Privacy Policy", systemImage: "safari")
                    }

                    Button {
                        Task { _ = await purchases.restorePurchases() }
                    } label: {
                        Label("Restore Purchases", systemImage: "arrow.clockwise.circle")
                    }
                } header: {
                    Text("About & Legal")
                } footer: {
                    Text("Girafana is an independent client for Grafana® OSS. Not affiliated with, endorsed by, or sponsored by Grafana Labs. Zero analytics, zero third-party servers — credentials stay locally in Apple Keychain.")
                }

                #if DEBUG
                Section("Developer (Debug)") {
                    Picker(
                        "Pro Entitlement Override",
                        selection: Binding(
                            get: {
                                switch purchases.debugOverrideState {
                                case .none: return 0
                                case .some(false): return 1
                                case .some(true): return 2
                                }
                            },
                            set: { selection in
                                switch selection {
                                case 1: purchases.setDebugProOverride(false)
                                case 2: purchases.setDebugProOverride(true)
                                default: purchases.setDebugProOverride(nil)
                                }
                            }
                        )
                    ) {
                        Text("StoreKit").tag(0)
                        Text("Force Free").tag(1)
                        Text("Force Pro").tag(2)
                    }
                    .pickerStyle(.segmented)

                    LabeledContent("StoreKit Products") {
                        if purchases.isLoadingProducts {
                            GirafanaSpinner(size: 14, lineWidth: 2)
                        } else if purchases.hasStoreKitProducts {
                            Text("\(purchases.productsByID.count) loaded")
                                .foregroundStyle(SemanticColor.green.swiftUIColor)
                        } else {
                            Text("Local debug fallback")
                                .foregroundStyle(.secondary)
                        }
                    }

                    Button {
                        appState.presentPaywall()
                    } label: {
                        Label("Open Paywall", systemImage: "sparkles")
                    }
                }
                #endif
            }
            .girafanaGroupedFormStyle()
            #if os(iOS)
            .listSectionSpacing(.compact)
            #endif
            .girafanaTabRoot("Settings")
            .sheet(isPresented: $showingAddServer) {
                ServerEditorSheet(editing: nil)
                    .environment(appState)
                    .environment(purchases)
            }
            .sheet(item: $editingServer) { server in
                ServerEditorSheet(editing: server)
                    .environment(appState)
                    .environment(purchases)
            }
            .sheet(isPresented: $showingPrivacySheet) {
                PrivacyPromiseSheet()
            }
            .confirmationDialog(
                "Sign out of all \(appState.servers.count) servers?",
                isPresented: $confirmSignOutAll,
                titleVisibility: .visible
            ) {
                Button("Clear All Servers & Tokens", role: .destructive) {
                    appState.signOut()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This clears every saved Grafana server, Keychain token, and pinned widget panel.")
            }
            .task {
                isSyncingToggle = true
                notificationsEnabled = appState.notificationPrefs.enabled
                notifyOnResolved = appState.notificationPrefs.notifyOnResolved
                rotationInterval = appState.rotationPrefs.interval
                rotationScope = appState.rotationPrefs.scope
                keepScreenAwake = appState.rotationPrefs.keepScreenAwake
                displayScale = appState.displayPrefs.scale
                dashboardDensity = appState.displayPrefs.density
                columnOverride = appState.displayPrefs.columns
                appearanceMode = appState.displayPrefs.appearance
                showStatSparklines = appState.displayPrefs.showStatSparklines
                isSyncingToggle = false
                await refreshPermissionStatus()
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    Task { await handleAppBecameActive() }
                }
            }
            #if os(macOS)
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                Task { await handleAppBecameActive() }
            }
            #endif
        }
    }

    @ViewBuilder
    private func serverRow(_ server: ServerProfile) -> some View {
        #if os(macOS)
        let showActiveState = false
        #else
        let showActiveState = server.id == appState.activeServerID
        #endif
        let firing = appState.alertsByServer[server.id]?.firingCount ?? 0

        HStack(spacing: GirafanaSpacing.m) {
            Button {
                #if os(macOS)
                editingServer = server
                #else
                if !showActiveState {
                    Task { await appState.switchServer(to: server.id) }
                } else {
                    editingServer = server
                }
                #endif
            } label: {
                HStack(spacing: GirafanaSpacing.m) {
                    ServerIdentityBadge(server: server, size: 28)

                    VStack(alignment: .leading, spacing: GirafanaSpacing.xxxs) {
                        HStack(spacing: GirafanaSpacing.xs) {
                            Text(server.displayName)
                                .font(.body.weight(showActiveState ? .semibold : .regular))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            if showActiveState {
                                Text("Active")
                                    .font(.caption2.weight(.semibold))
                                    .girafanaPillPadding(.small)
                                    .background(Color.accentColor.opacity(0.15), in: Capsule())
                                    // Primary text: accent text on its own light tint is under 4.5:1.
                                    .foregroundStyle(Color.primary)
                            }
                            if firing > 0 {
                                Text("\(firing)")
                                    .font(.caption2.weight(.bold).monospacedDigit())
                                    .girafanaPillPadding(.small)
                                    .background(SemanticColor.red.swiftUIColor.opacity(0.16), in: Capsule())
                                    .foregroundStyle(SemanticColor.red.swiftUIColor)
                            }
                        }

                        HStack(spacing: GirafanaSpacing.xs) {
                            Text(server.hostDisplay)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            if server.isDemo {
                                Text("· Built-in")
                                    .font(.caption)
                                    .foregroundStyle(.teal)
                            } else {
                                if server.authMethod == .basicAuth {
                                    Text("· Basic Auth")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                } else if server.authMethod == .anonymous {
                                    Text("· Anonymous")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                if server.allowInvalidTLS {
                                    Text("· Self-Signed TLS")
                                        .font(.caption)
                                        .foregroundStyle(.orange)
                                }
                            }
                            if !server.alertsEnabled {
                                Text("· Alerts muted")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }

                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                editingServer = server
            } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(GirafanaSpacing.xs)
                    .girafanaTouchArea()
            }
            .buttonStyle(.plain)
            .help("Edit \(server.displayName)")
            .accessibilityLabel("Edit \(server.displayName)")
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button("Edit") {
                editingServer = server
            }
            .tint(.accentColor)

            if appState.servers.count > 1 {
                Button("Delete", role: .destructive) {
                    Task { await appState.deleteServer(id: server.id) }
                }
            }
        }
    }

    private var permissionLabel: String {
        switch permissionStatus {
        case .authorized: return "Allowed"
        case .provisional: return "Provisional"
        #if os(iOS)
        case .ephemeral: return "Ephemeral"
        #endif
        case .denied: return "Denied"
        case .notDetermined: return "Not Asked"
        @unknown default: return "Unknown"
        }
    }

    private var permissionColor: Color {
        switch permissionStatus {
        case .authorized, .provisional: return SemanticColor.green.swiftUIColor
        #if os(iOS)
        case .ephemeral: return SemanticColor.green.swiftUIColor
        #endif
        case .denied: return SemanticColor.red.swiftUIColor
        default: return .secondary
        }
    }

    private func refreshPermissionStatus() async {
        permissionStatus = await AlertNotificationManager.shared.authorizationStatus()
    }

    private func handleAppBecameActive() async {
        await refreshPermissionStatus()
        if awaitingSettingsReturn && AlertNotificationManager.shared.isAuthorizedStatus(permissionStatus) {
            awaitingSettingsReturn = false
            let result = await appState.updateNotificationsEnabled(true)
            await refreshPermissionStatus()
            isSyncingToggle = true
            notificationsEnabled = result.isEnabled
            isSyncingToggle = false
            notificationFeedbackIsError = !result.isEnabled
            notificationFeedback = result.userFacingHint
        } else if AlertNotificationManager.shared.isAuthorizedStatus(permissionStatus) && notificationFeedbackIsError {
            notificationFeedback = nil
            notificationFeedbackIsError = false
        }
    }

    private func iconForDatasource(_ type: String) -> String {
        if type.contains("postgres") || type.contains("sql") { return "cylinder.split.1x2" }
        if type.contains("loki") { return "text.alignleft" }
        if type.contains("prometheus") { return "flame" }
        return "externaldrive"
    }

    private func labelForDatasource(_ type: String) -> String {
        if type.contains("postgres") { return "PostgreSQL" }
        if type == "loki" { return "Loki" }
        if type == "prometheus" { return "Prometheus" }
        return type
    }

    private var appVersionLabel: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "\(version) (\(build))"
    }

    private func sendTestNotification() async {
        notificationFeedback = nil
        notificationFeedbackIsError = false
        do {
            try await AlertNotificationManager.shared.sendTestNotification(
                activeAlerts: appState.alertsSnapshot.activeAlerts,
                serverName: appState.activeServer?.displayName
            )
            await refreshPermissionStatus()
            appState.reloadFromStore()
            isSyncingToggle = true
            notificationsEnabled = appState.notificationPrefs.enabled
            isSyncingToggle = false
            notificationFeedbackIsError = false
            notificationFeedback = "Sent! If Focus or Sleep mode is on, open Notification Center to see it."
        } catch {
            await refreshPermissionStatus()
            notificationFeedbackIsError = true
            notificationFeedback = error.localizedDescription
        }
    }
}

