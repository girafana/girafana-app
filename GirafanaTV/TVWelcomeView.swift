import SwiftUI

/// First screen on a TV without a working server. Server profiles come from the other apps through
/// iCloud, but tvOS takes no part in iCloud Keychain, so their tokens and passwords never arrive:
/// each server is signed in to here once. The demo is there for anyone without a server.
struct TVWelcomeView: View {
    @Environment(AppState.self) private var appState
    @Environment(PurchaseManager.self) private var purchases
    @State private var formMode: TVServerFormView.Mode?
    @State private var isStartingDemo = false

    var body: some View {
        HStack(alignment: .center, spacing: GirafanaTVSpacing.hero) {
            Image("GiraffeMascot")
                .resizable()
                .scaledToFill()
                .frame(width: 360, height: 360)
                .clipShape(.girafanaIcon(size: 360))
                .shadow(color: Color.accentColor.opacity(0.3), radius: 40, y: 16)

            VStack(alignment: .leading, spacing: GirafanaTVSpacing.l) {
                Text("Girafana")
                    .font(.largeTitle.weight(.bold))

                Text("Your Grafana dashboards on the big screen.")
                    .font(.title3)
                    .foregroundStyle(.secondary)

                Text("Servers you add in Girafana on your iPhone, iPad, or Mac appear here through iCloud Sync. Sign in to each server once on this Apple TV.")
                    .font(.body)
                    .fixedSize(horizontal: false, vertical: true)

                if !purchases.isPro {
                    Label("Your own servers on Apple TV are part of Girafana Pro. The demo is free.", systemImage: "star.fill")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                let waiting = appState.tvServersNeedingSignIn
                if !waiting.isEmpty {
                    VStack(alignment: .leading, spacing: GirafanaTVSpacing.m) {
                        ForEach(waiting) { server in
                            Button {
                                if purchases.isPro {
                                    formMode = .signIn(server)
                                } else {
                                    appState.presentPaywall(for: .appleTV)
                                }
                            } label: {
                                HStack(spacing: GirafanaTVSpacing.s) {
                                    Circle()
                                        .fill(server.color.swiftUIColor)
                                        .frame(width: 18, height: 18)
                                    Text("Sign In to \(server.displayName)")
                                }
                            }
                        }
                    }
                } else if appState.isLookingInICloud || appState.isSyncingICloud {
                    HStack(spacing: GirafanaTVSpacing.s) {
                        GirafanaSpinner(size: 28)
                        Text("Checking iCloud…")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }

                HStack(spacing: GirafanaTVSpacing.l) {
                    Button {
                        // Your own servers on Apple TV are Pro; the demo is for everyone.
                        if purchases.isPro {
                            formMode = .new
                        } else {
                            appState.presentPaywall(for: .appleTV)
                        }
                    } label: {
                        Label("Add Server", systemImage: "plus")
                    }

                    Button {
                        isStartingDemo = true
                        Task {
                            await appState.activateDemoServer()
                            isStartingDemo = false
                        }
                    } label: {
                        Label("Try the Demo", systemImage: "play.rectangle")
                    }
                    .disabled(isStartingDemo)
                }
                .padding(.top, GirafanaTVSpacing.s)
            }
            .frame(maxWidth: 1000, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.girafanaGroupedBackground.ignoresSafeArea())
        .task {
            // Server profiles arrive through iCloud without saying so, so look again every few
            // seconds until this TV has a server it can sign in to.
            while !Task.isCancelled && !appState.isConfigured {
                await appState.syncICloudNow()
                appState.reloadFromStore()
                try? await Task.sleep(for: .seconds(10))
            }
        }
        .fullScreenCover(item: $formMode) { mode in
            TVServerFormView(mode: mode)
        }
    }
}

extension AppState {
    /// Servers that came through iCloud without the sign-in details this TV needs. tvOS takes no
    /// part in iCloud Keychain, so tokens and passwords from the other devices never arrive.
    var tvServersNeedingSignIn: [ServerProfile] {
        realServers.filter { !CredentialStore.shared.hasCredentials(for: $0) }
    }
}

/// Adding a server, or signing in to one that came through iCloud, with the remote or with the
/// keyboard on an iPhone nearby.
struct TVServerFormView: View {
    enum Mode: Identifiable {
        /// A server of its own, with a new id: it never takes over a profile from iCloud.
        case new
        /// The sign-in details for a profile that came through iCloud; its URL stays as it is.
        case signIn(ServerProfile)

        var id: String {
            switch self {
            case .new: "new"
            case .signIn(let server): server.id.uuidString
            }
        }
    }

    @Environment(AppState.self) private var appState
    @Environment(PurchaseManager.self) private var purchases
    @Environment(\.dismiss) private var dismiss

    let mode: Mode

    @State private var urlText = ""
    @State private var secretText = ""
    @State private var nameText = ""
    @State private var customHeaders: [CustomHTTPHeader] = []
    @State private var paywallFeature: ProFeature?
    @State private var isConnecting = false
    @State private var errorMessage: String?
    /// The server as this form shows it. If iCloud brings in a new address or sign-in method for
    /// it while the form is open, the form starts over, so a token only goes where it was typed for.
    @State private var target: SignInTarget?
    /// This TV's credentials for that server when the form opened.
    @State private var startedFrom: StoredCredentials?

    /// The server being signed in to as iCloud has it now, not as it was when the form opened.
    private var liveServer: ServerProfile? {
        guard case .signIn(let opened) = mode else { return nil }
        return appState.servers.first { $0.id == opened.id } ?? opened
    }

    private var usesPassword: Bool {
        liveServer?.authMethod == .basicAuth
    }

    /// The username a password server came with. It stays as it is: the profile syncs through
    /// iCloud, and the other devices pair its username with their own password.
    private var fixedUsername: String? {
        guard let server = liveServer, server.authMethod == .basicAuth,
              let username = server.username?.trimmingCharacters(in: .whitespacesAndNewlines),
              !username.isEmpty
        else { return nil }
        return username
    }

    private var canConnect: Bool {
        guard !isConnecting, !secretText.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
        switch mode {
        case .new:
            return !urlText.trimmingCharacters(in: .whitespaces).isEmpty
        case .signIn:
            // A password server without a username gets one on an iPhone or Mac.
            return target != nil && (!usesPassword || fixedUsername != nil)
        }
    }

    private var title: String {
        switch mode {
        case .new: "Add Server"
        case .signIn(let server): "Sign In to \(server.displayName)"
        }
    }

    /// The server this form signs in to, picked already on the iPhone that scans the code.
    private var requestedServerIDs: [UUID] {
        guard case .signIn(let opened) = mode else { return [] }
        return [opened.id]
    }

    var body: some View {
        NavigationStack {
            TVPhoneSignInLayout(requestedServerIDs: requestedServerIDs, onSignedIn: { dismiss() }) {
                form
            }
            .navigationTitle(title)
            .tint(.primary)
            .background(Color.girafanaGroupedBackground.ignoresSafeArea())
        }
        .onChange(of: serverWasRemoved) { _, removed in
            // Removed on another device: there's nothing left to sign in to.
            if removed { dismiss() }
        }
        .task(id: liveServer.map(SignInTarget.init)) {
            let live = liveServer.map(SignInTarget.init)
            guard live != target else { return }
            if target != nil {
                secretText = ""
                customHeaders = []
                errorMessage = nil
            }
            target = live
            startedFrom = live.map { appState.storedCredentials(for: $0.id) }
        }
        .fullScreenCover(item: $paywallFeature) { feature in
            PaywallView(highlightedFeature: feature)
                .environment(purchases)
        }
    }

    private var form: some View {
        Form {
            switch mode {
            case .new:
                Section {
                    TextField("Server URL, like https://grafana.example.com", text: $urlText)
                        .girafanaURLInput()
                    SecureField("Service account token", text: $secretText)
                    TextField("Name (optional)", text: $nameText)
                } footer: {
                    tokenHelp
                }
            case .signIn(let opened):
                Section {
                    // Anyone in the room can see it: no user name, password or query.
                    LabeledContent("Address", value: TVPairing.displayAddress(of: (liveServer ?? opened).baseURL))
                    if usesPassword {
                        if let fixedUsername {
                            LabeledContent("Username", value: fixedUsername)
                        } else {
                            Text("This server needs a username. Add one in Girafana on your iPhone, iPad, or Mac, then sign in here.")
                                .foregroundStyle(.secondary)
                        }
                        SecureField("Password", text: $secretText)
                    } else {
                        SecureField("Service account token", text: $secretText)
                    }
                } footer: {
                    if usesPassword {
                        Text("Tip: Select a field, then type or paste on your iPhone.")
                    } else {
                        tokenHelp
                    }
                }
            }

            // A reverse proxy's headers are secrets, so like tokens they never reach the TV.
            Section {
                ForEach($customHeaders) { $header in
                    TextField("Header name", text: $header.name)
                        .girafanaCodeInput()
                    SecureField("Header value", text: $header.value)
                }
                Button {
                    addHeaders([CustomHTTPHeader()])
                } label: {
                    Label("Add Header", systemImage: "plus")
                }
                Button {
                    addHeaders(
                        ["CF-Access-Client-Id", "CF-Access-Client-Secret"]
                            .filter { name in !customHeaders.contains { $0.trimmedName.caseInsensitiveCompare(name) == .orderedSame } }
                            .map { CustomHTTPHeader(name: $0) }
                    )
                } label: {
                    Label("Add Cloudflare Access Headers", systemImage: "cloud")
                }
            } header: {
                Text("Proxy Headers")
            } footer: {
                Text("Most servers don’t need these. Add them only if a proxy such as Cloudflare Access sits in front of yours.")
            }

            if let errorMessage {
                Section {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                }
            }

            Section {
                Button {
                    Task { await connect() }
                } label: {
                    HStack(spacing: GirafanaTVSpacing.s) {
                        if isConnecting {
                            GirafanaSpinner(size: 28)
                        }
                        Text(isConnecting ? "Connecting…" : "Connect")
                    }
                }
                .disabled(!canConnect)
            }
        }
    }

    private var serverWasRemoved: Bool {
        guard case .signIn(let opened) = mode else { return false }
        return !appState.servers.contains { $0.id == opened.id }
    }

    private func addHeaders(_ headers: [CustomHTTPHeader]) {
        guard purchases.isPro else {
            paywallFeature = .customProxyHeaders
            return
        }
        customHeaders.append(contentsOf: headers)
    }

    private var tokenHelp: some View {
        Text("In Grafana, go to Administration → Users and access → Service accounts. Create a service account with the Viewer role, then add a token to it. Tip: Select a field, then type or paste on your iPhone.")
    }

    private func connect() async {
        isConnecting = true
        errorMessage = nil
        defer { isConnecting = false }
        do {
            switch mode {
            case .new:
                // A server from iCloud may have taken the free place while the form was open.
                guard appState.canAddAnotherRealServer(isPro: purchases.isPro) else {
                    paywallFeature = .unlimitedServers
                    return
                }
                let isPro = purchases.isPro
                _ = try await appState.connectServer(
                    id: nil,
                    name: nameText,
                    baseURL: urlText,
                    token: secretText,
                    customHeaders: customHeaders,
                    makeActive: true,
                    mayAdd: { [appState] in appState.canAddAnotherRealServer(isPro: isPro) }
                )
            case .signIn:
                guard let target, let startedFrom, liveServer.map(SignInTarget.init) == target else {
                    // iCloud changed the server a moment ago; the form starts over for it.
                    return
                }
                try await appState.signInToSyncedServer(
                    target: target,
                    startedFrom: startedFrom,
                    secret: secretText,
                    username: nil,
                    customHeaders: customHeaders
                )
            }
            dismiss()
        } catch ServerLimitError.freeLimitReached {
            paywallFeature = .unlimitedServers
        } catch {
            errorMessage = TVServerError.message(for: error)
        }
    }
}
