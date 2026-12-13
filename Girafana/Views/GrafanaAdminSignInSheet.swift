import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Asks once for a Grafana admin sign-in to make one change in Grafana for the user: make
/// Girafana's Viewer token, or connect Instant Push. The sign-in is used for that change and
/// never saved: it is cleared when setup succeeds, when the sheet closes, or when the app
/// moves to the background.
struct GrafanaAdminSignInSheet: View {
    enum Purpose {
        case createToken
        /// `editableURL` is for the user's own relay, whose address only the user knows, and
        /// `credentials` are what that relay asks for. `knownContactPoint` is the contact point
        /// an earlier setup on this device set up.
        case connectInstantPush(
            webhookURL: String,
            credentials: String?,
            editableURL: Bool,
            knownContactPoint: GrafanaAdminSetup.KnownContactPoint?
        )
    }

    enum Outcome {
        case token(String)
        case instantPushConnected(GrafanaAdminSetup.InstantPushResult)
    }

    private enum Method: Hashable {
        case password
        case token
    }

    private enum Field: Hashable {
        case username
        case password
        case token
        case webhookURL
    }

    /// The server as it was when the sheet opened. The sign-in goes only there.
    let connection: GrafanaAdminSetup.Connection
    let purpose: Purpose
    var suggestedUsername: String = ""
    /// Whether the server still has the URL the sheet opened with. A change synced from another
    /// device could point the same server at another host while the sheet is open.
    var destinationIsCurrent: @MainActor @Sendable () -> Bool = { true }
    let onFinish: (Outcome) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(PurchaseManager.self) private var purchases
    @FocusState private var focusedField: Field?
    @State private var method: Method = .password
    @State private var username = ""
    @State private var password = ""
    @State private var adminToken = ""
    @State private var webhookURL = ""
    @State private var revealSecret = false
    @State private var isWorking = false
    @State private var errorMessage: String?
    @State private var activeSetup: GrafanaAdminSetup?
    @State private var pendingTakeover: GrafanaAdminSetup.InstantPushPlan?
    @State private var takeoverAnswered = false

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                Form {
                    if let errorMessage {
                        Section {
                            HStack(alignment: .top, spacing: GirafanaSpacing.m) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(.red)
                                    .padding(.top, GirafanaSpacing.xxxs)
                                Text(errorMessage)
                                    .font(.subheadline)
                                    .foregroundStyle(.red)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(.vertical, GirafanaSpacing.xxxs)
                        }
                        .id("error")
                    }

                    Section {
                        HStack(alignment: .center, spacing: GirafanaSpacing.m) {
                            GirafanaIconTile(systemImage: headerIcon, tint: .accentColor)
                            VStack(alignment: .leading, spacing: GirafanaSpacing.xxs) {
                                Text(headerTitle)
                                    .font(.headline)
                                HStack(spacing: GirafanaSpacing.xxs) {
                                    if connection.usesHTTPS {
                                        Image(systemName: "lock.fill")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                    Text(connection.baseURL.absoluteString)
                                        .font(.system(.caption, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .textSelection(.enabled)
                                        .lineLimit(2)
                                }
                            }
                        }
                        .padding(.vertical, GirafanaSpacing.xxxs)

                        Text(summaryText)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)

                        if !connection.usesHTTPS {
                            HStack(alignment: .top, spacing: GirafanaSpacing.s) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(.red)
                                Text(GrafanaAdminSetup.SetupError.needsHTTPS.localizedDescription)
                                    .font(.footnote)
                                    .foregroundStyle(.red)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    } footer: {
                        Text("Your admin sign-in is sent only to this address and is never saved.")
                    }

                    if connection.usesHTTPS {
                        Section {
                            Picker("Sign-In Method", selection: $method) {
                                Text("Password").tag(Method.password)
                                Text("Admin Token").tag(Method.token)
                            }
                            .pickerStyle(.segmented)
                            .disabled(isWorking)

                            switch method {
                            case .password:
                                TextField("Email or Username", text: $username, prompt: Text("admin"))
                                    .girafanaCodeInput()
                                    .focused($focusedField, equals: .username)
                                    .submitLabel(.next)
                                    .onSubmit { focusedField = .password }
                                    .disabled(isWorking)

                                secretFieldRow(
                                    label: "Password",
                                    prompt: "Password",
                                    text: $password,
                                    field: .password
                                )
                            case .token:
                                secretFieldRow(
                                    label: "Admin Token",
                                    prompt: "glsa_…",
                                    text: $adminToken,
                                    field: .token
                                )
                            }
                        } header: {
                            Text("Admin Sign-In")
                        } footer: {
                            Text(signInFooter)
                        }

                        if case .connectInstantPush(_, _, true, _) = purpose {
                            Section {
                                TextField("Webhook URL", text: $webhookURL)
                                    .girafanaURLInput()
                                    .focused($focusedField, equals: .webhookURL)
                                    .submitLabel(.go)
                                    .onSubmit { submitIfReady() }
                                    .disabled(isWorking)
                            } header: {
                                Text("Webhook URL")
                            } footer: {
                                Text("Grafana sends alerts to this URL. Change it if Grafana reaches your relay at a different address.")
                            }
                        }

                        Section {
                            Button {
                                submitIfReady()
                            } label: {
                                HStack(spacing: GirafanaSpacing.s) {
                                    Spacer(minLength: 0)
                                    if isWorking {
                                        ProgressView()
                                            .controlSize(.small)
                                        Text(workingTitle)
                                    } else {
                                        Text(primaryButtonTitle)
                                            .fontWeight(.semibold)
                                    }
                                    Spacer(minLength: 0)
                                }
                                .padding(.vertical, GirafanaSpacing.xxs)
                            }
                            .buttonStyle(.borderedProminent)
                            .girafanaAccentFill()
                            .disabled(!canSubmit || isWorking)
                            .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                            .listRowBackground(Color.clear)
                        } footer: {
                            if let caveatFooter {
                                Text(caveatFooter)
                            }
                        }
                    }
                }
                .onChange(of: errorMessage) { _, newValue in
                    guard newValue != nil else { return }
                    withAnimation {
                        proxy.scrollTo("error", anchor: .top)
                    }
                }
            }
            .girafanaScreen(title)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        clearSecrets()
                        endSetup()
                        dismiss()
                    }
                    .disabled(isWorking)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isWorking {
                        ProgressView().controlSize(.small)
                    } else {
                        Button(actionTitle) {
                            submitIfReady()
                        }
                        .disabled(!canSubmit)
                    }
                }
            }
            .interactiveDismissDisabled(isWorking)
            .confirmationDialog(
                "Update the Girafana Contact Point?",
                isPresented: Binding(
                    get: { pendingTakeover != nil },
                    set: { if !$0 { takeoverDismissed() } }
                ),
                titleVisibility: .visible,
                presenting: pendingTakeover
            ) { plan in
                Button("Update") {
                    takeoverAnswered = true
                    Task { await apply(plan) }
                }
                Button("Cancel", role: .cancel) {
                    takeoverAnswered = true
                    endSetup()
                }
            } message: { _ in
                Text("Grafana already has a webhook contact point named Girafana that sends alerts somewhere else. Setup will point it at Instant Push instead and remove its other settings, such as headers and custom message templates.")
            }
            .onAppear {
                if username.isEmpty { username = suggestedUsername }
                if case .connectInstantPush(let url, _, _, _) = purpose, webhookURL.isEmpty {
                    webhookURL = url
                }
            }
            .onChange(of: method) { _, _ in
                revealSecret = false
                errorMessage = nil
            }
            .onChange(of: username) { _, _ in errorMessage = nil }
            .onChange(of: password) { _, _ in errorMessage = nil }
            .onChange(of: adminToken) { _, _ in errorMessage = nil }
            .onChange(of: webhookURL) { _, _ in errorMessage = nil }
            .onChange(of: scenePhase) { _, phase in
                if phase == .background { clearSecrets() }
            }
            .onDisappear {
                clearSecrets()
                endSetup()
            }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 460)
        #endif
    }

    @ViewBuilder
    private func secretFieldRow(
        label: String,
        prompt: String,
        text: Binding<String>,
        field: Field
    ) -> some View {
        HStack(spacing: GirafanaSpacing.s) {
            Group {
                if revealSecret {
                    TextField(label, text: text, prompt: Text(prompt))
                } else {
                    SecureField(label, text: text, prompt: Text(prompt))
                }
            }
            .girafanaCodeInput()
            .focused($focusedField, equals: field)
            .submitLabel(.go)
            .onSubmit { submitIfReady() }
            .disabled(isWorking)

            if text.wrappedValue.isEmpty {
                Button("Paste") {
                    if let clip = GirafanaClipboard.read() {
                        text.wrappedValue = clip.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                }
                .buttonStyle(.plain)
                .font(.caption.weight(.semibold))
                .foregroundStyle(Color.accentColor)
                .disabled(isWorking)
            } else {
                Button {
                    revealSecret.toggle()
                } label: {
                    Image(systemName: revealSecret ? "eye.slash" : "eye")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .girafanaTouchArea()
                }
                .buttonStyle(.plain)
                .disabled(isWorking)
                .accessibilityLabel(revealSecret ? "Hide \(label)" : "Show \(label)")
            }
        }
    }

    private var title: String {
        switch purpose {
        case .createToken: return "Create Token"
        case .connectInstantPush: return "Set Up in Grafana"
        }
    }

    private var headerIcon: String {
        switch purpose {
        case .createToken: return "key.fill"
        case .connectInstantPush: return "bell.badge.fill"
        }
    }

    private var headerTitle: String {
        switch purpose {
        case .createToken: return "Create a Viewer Token"
        case .connectInstantPush: return "Connect Instant Push"
        }
    }

    private var actionTitle: String {
        switch purpose {
        case .createToken: return "Create"
        case .connectInstantPush: return "Set Up"
        }
    }

    private var primaryButtonTitle: String {
        switch purpose {
        case .createToken: return "Create Viewer Token"
        case .connectInstantPush: return "Set Up in Grafana"
        }
    }

    private var workingTitle: String {
        switch purpose {
        case .createToken: return "Creating Token…"
        case .connectInstantPush: return "Setting Up in Grafana…"
        }
    }

    private var summaryText: String {
        switch purpose {
        case .createToken:
            return "Creates a read-only Girafana Viewer service account (or reuses an existing enabled one) and generates a token for this device."
        case .connectInstantPush:
            return "Adds a Girafana webhook contact point and a notification policy that sends alerts here. Your existing policies and default contact point keep working as before."
        }
    }

    private var signInFooter: String {
        switch method {
        case .password:
            return "Use a Grafana account with the Admin role. If you sign in with SSO, switch to Admin Token."
        case .token:
            return "Paste a token from a Grafana service account with the Admin role (Administration → Users and access → Service accounts)."
        }
    }

    private var caveatFooter: String? {
        switch purpose {
        case .createToken:
            return nil
        case .connectInstantPush:
            return "Alerts currently firing may notify your other contact points (such as email or Slack) once more when Grafana reloads its notification policies."
        }
    }

    private var canSubmit: Bool {
        guard connection.usesHTTPS else { return false }
        let hasSignIn: Bool
        switch method {
        case .password:
            hasSignIn = !username.trimmingCharacters(in: .whitespaces).isEmpty && !password.isEmpty
        case .token:
            hasSignIn = !adminToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        if case .connectInstantPush = purpose {
            return hasSignIn && !webhookURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return hasSignIn
    }

    private func submitIfReady() {
        guard canSubmit, !isWorking else { return }
        focusedField = nil
        Task { await run() }
    }

    private func run() async {
        focusedField = nil
        errorMessage = nil
        takeoverAnswered = false
        guard checkStillAllowed() else { return }

        let auth: GrafanaAuth
        switch method {
        case .password:
            auth = .basic(username: username.trimmingCharacters(in: .whitespaces), password: password)
        case .token:
            auth = .bearer(adminToken.trimmingCharacters(in: .whitespacesAndNewlines))
        }

        let setup: GrafanaAdminSetup
        do {
            setup = try GrafanaAdminSetup(connection: connection, auth: auth, beforeWrite: writeCheck)
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        endSetup()
        activeSetup = setup

        isWorking = true
        defer { isWorking = false }
        do {
            switch purpose {
            case .createToken:
                let token = try await setup.createViewerToken(device: Self.deviceName)
                finish(.token(token))
            case .connectInstantPush(_, let credentials, _, let known):
                let plan = try await setup.prepareInstantPush(
                    webhookURL: webhookURL.trimmingCharacters(in: .whitespacesAndNewlines),
                    credentials: credentials,
                    knownContactPoint: known
                )
                if plan.takesOverContactPoint {
                    pendingTakeover = plan
                } else {
                    finish(.instantPushConnected(try await setup.apply(plan)))
                }
            }
        } catch {
            errorMessage = error.localizedDescription
            endSetup()
        }
    }

    /// After the user agreed to take over the existing contact point.
    private func apply(_ plan: GrafanaAdminSetup.InstantPushPlan) async {
        guard let setup = activeSetup, checkStillAllowed() else { return }
        isWorking = true
        defer { isWorking = false }
        do {
            finish(.instantPushConnected(try await setup.apply(plan)))
        } catch {
            errorMessage = error.localizedDescription
            endSetup()
        }
    }

    /// Pro can lapse, and the server's URL can change, while the sheet is open, so setup checks
    /// both before it starts and again right before each change it makes in Grafana.
    private var writeCheck: GrafanaAdminSetup.WriteCheck {
        { [purchases, destinationIsCurrent] in
            guard purchases.isPro else { throw GrafanaAdminSetup.SetupError.proEnded }
            guard destinationIsCurrent() else { throw GrafanaAdminSetup.SetupError.destinationChanged }
        }
    }

    private func checkStillAllowed() -> Bool {
        do {
            try writeCheck()
            return true
        } catch {
            errorMessage = error.localizedDescription
            clearSecrets()
            endSetup()
            return false
        }
    }

    /// The question went away without an answer, such as by a tap outside it, so setup ends. That
    /// can come before the button's own action, so it waits a turn to see whether one was tapped.
    private func takeoverDismissed() {
        pendingTakeover = nil
        Task { @MainActor in
            if !takeoverAnswered { endSetup() }
        }
    }

    private func finish(_ outcome: Outcome) {
        clearSecrets()
        endSetup()
        onFinish(outcome)
        dismiss()
    }

    private func clearSecrets() {
        password = ""
        adminToken = ""
        revealSecret = false
    }

    private func endSetup() {
        activeSetup?.finish()
        activeSetup = nil
    }

    /// What kind of device made a token, as the start of its name in Grafana.
    static var deviceName: String {
        #if os(macOS)
        return "Mac"
        #else
        return UIDevice.current.model
        #endif
    }
}
