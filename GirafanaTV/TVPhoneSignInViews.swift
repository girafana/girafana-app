import SwiftUI

/// The sign-in form with the code to scan beside it, or, once an iPhone has sent servers, the
/// question whether to sign in to them.
struct TVPhoneSignInLayout<Form: View>: View {
    @Environment(AppState.self) private var appState
    @Environment(PurchaseManager.self) private var purchases
    let requestedServerIDs: [UUID]
    let onSignedIn: @MainActor () -> Void
    @ViewBuilder let form: () -> Form
    @State private var signIn: TVPhoneSignIn?

    var body: some View {
        Group {
            if let signIn, let approval = signIn.approval {
                TVPhoneSignInApprovalView(approval: approval) { approved in
                    signIn.decide(approved, for: approval.id)
                }
            } else {
                HStack(alignment: .top, spacing: GirafanaTVSpacing.hero) {
                    TVPhoneSignInPanel(signIn: signIn)
                    form()
                }
            }
        }
        .task {
            // One per time the form is shown: if this view goes and comes back, a handover that
            // didn't sign in still keeps the code away until someone selects New Code.
            let requested = requestedServerIDs
            let signIn = self.signIn ?? TVPhoneSignIn(
                requestedServerIDs: requested,
                plan: { [appState] payload in
                    try TVPairing.plan(payload, existing: appState.servers)
                },
                apply: { [appState, purchases] steps in
                    // Pro could have lapsed while the code was up.
                    guard purchases.isPro else {
                        return steps.map {
                            .init(id: $0.server.id, name: TVPhoneSignIn.displayName(of: $0.server), error: "Your own servers on Apple TV need Girafana Pro")
                        }
                    }
                    return await appState.signInFromPhone(steps, preferring: requested)
                },
                onSignedIn: onSignedIn
            )
            self.signIn = signIn
            signIn.start()
            // A code on a screen anyone can see stays up for a few minutes at most.
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(300))
                if !Task.isCancelled, !signIn.isBusy {
                    signIn.renewCode()
                }
            }
            signIn.close()
        }
    }
}

/// The left half of the sign-in form on the TV: the code to scan and what's happening.
struct TVPhoneSignInPanel: View {
    let signIn: TVPhoneSignIn?

    var body: some View {
        VStack(alignment: .leading, spacing: GirafanaTVSpacing.l) {
            Text("Sign In with Your iPhone")
                .font(.title3.weight(.semibold))

            if case .interrupted(let message) = signIn?.status {
                // No code until someone here asks for one.
                warning(message)
                Button("New Code") { signIn?.startOver() }
            } else if let signIn, signIn.isBusy {
                // An iPhone has taken the code, so it's used up: no code shows until this
                // handover signs in or ends.
                HStack(spacing: GirafanaTVSpacing.s) {
                    GirafanaSpinner(size: 28)
                    Text(signIn.status == .signingIn ? "Signing in…" : "Waiting for your iPhone…")
                }
                .font(.callout)
                .foregroundStyle(signIn.status == .signingIn ? .primary : .secondary)
            } else {
                Group {
                    if let image = signIn?.qrImage {
                        Image(decorative: image, scale: 1)
                            .interpolation(.none)
                            .resizable()
                            .scaledToFit()
                    } else {
                        Color.clear
                    }
                }
                .frame(width: 400, height: 400)
                .padding(GirafanaTVSpacing.l)
                .background(.white, in: .girafanaCard)
                .accessibilityElement()
                .accessibilityLabel("QR code for signing in with your iPhone")

                Text("In Girafana on your iPhone, go to Settings → Sign In on Apple TV, then scan this code.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                switch signIn?.status {
                case .failed(let message):
                    warning(message)
                default:
                    HStack(spacing: GirafanaTVSpacing.s) {
                        GirafanaSpinner(size: 28)
                        Text("Waiting for your iPhone…")
                    }
                    .font(.callout)
                    .foregroundStyle(.secondary)
                }
            }
        }
        .frame(width: 520, alignment: .leading)
    }

    private func warning(_ message: String) -> some View {
        Label(message, systemImage: "exclamationmark.triangle.fill")
            .font(.callout)
            .foregroundStyle(.orange)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// A handover waiting for a person: the code alone while the iPhone hasn't sent anything, then the
/// servers it sent, with the code it should show too. Nothing is used until Sign In.
struct TVPhoneSignInApprovalView: View {
    let approval: TVPhoneSignIn.Approval
    let decide: (Bool) -> Void

    private enum Choice {
        case decline
        case approve
    }

    @FocusState private var focused: Choice?

    var body: some View {
        Group {
            if let steps = approval.steps {
                servers(steps)
            } else {
                waitingForSend
            }
        }
        .padding(GirafanaTVSpacing.xxxl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // Safer to land on the button that does nothing.
        .defaultFocus($focused, .decline)
        .onExitCommand { decide(false) }
    }

    /// Nothing has come yet: the person checks the code on the iPhone and sends from there.
    private var waitingForSend: some View {
        VStack(spacing: GirafanaTVSpacing.xxl) {
            Text("Sign In with Your iPhone")
                .font(.title2.weight(.semibold))
            VStack(spacing: GirafanaTVSpacing.sm) {
                code
                Text("On your iPhone, tap Send only if it shows this code.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Button("Cancel") { decide(false) }
                .focused($focused, equals: .decline)
        }
    }

    private func servers(_ steps: [TVPairing.Step]) -> some View {
        VStack(spacing: GirafanaTVSpacing.xxl) {
            Text(steps.count == 1 ? "Sign In to This Server?" : "Sign In to These Servers?")
                .font(.title2.weight(.semibold))

            VStack(spacing: GirafanaTVSpacing.sm) {
                code
                Text("Sign in only if your iPhone shows this code.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            LazyVGrid(
                columns: Array(repeating: GridItem(.flexible(), spacing: GirafanaTVSpacing.xxl), count: steps.count > 5 ? 2 : 1),
                spacing: GirafanaTVSpacing.m
            ) {
                ForEach(steps, id: \.server.id) { step in
                    row(step)
                }
            }
            .frame(maxWidth: steps.count > 5 ? 1500 : 1000)

            HStack(spacing: GirafanaTVSpacing.xxl) {
                Button("Don’t Sign In") { decide(false) }
                    .focused($focused, equals: .decline)
                Button("Sign In") { decide(true) }
                    .focused($focused, equals: .approve)
            }
        }
    }

    private var code: some View {
        Text(approval.code)
            .font(.system(size: 120, weight: .bold, design: .rounded))
            .monospacedDigit()
            .tracking(24)
            .accessibilityLabel("Confirmation code \(approval.code.map(String.init).joined(separator: " "))")
    }

    private func row(_ step: TVPairing.Step) -> some View {
        HStack(spacing: GirafanaTVSpacing.m) {
            VStack(alignment: .leading, spacing: GirafanaTVSpacing.xxs) {
                Text(TVPhoneSignIn.displayName(of: step.server))
                    .font(.headline)
                    .lineLimit(1)
                Text(TVPairing.displayAddress(of: step.server))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 24)
            Text(tag(for: step))
                .font(.caption.weight(.semibold))
                .padding(.horizontal, GirafanaTVSpacing.s)
                .padding(.vertical, GirafanaTVSpacing.xs)
                .background(.regularMaterial, in: Capsule())
        }
        .accessibilityElement(children: .combine)
    }

    private func tag(for step: TVPairing.Step) -> String {
        if case .add = step { return "New server" }
        return "Updated sign-in details"
    }
}

extension AppState {
    /// Signs in to the servers the person at the TV approved. A server this TV already has
    /// through iCloud only gets its credentials, as when they're typed in, and only while it's
    /// still the one that was approved. Any other server is added under a new id of this TV's
    /// own: an id from the iPhone could be one iCloud hasn't brought here yet, and saving over it
    /// would replace that profile on every device.
    func signInFromPhone(_ steps: [TVPairing.Step], preferring requested: [UUID]) async -> [TVPairing.Reply.Result] {
        let tookTooLong = "This server took too long to respond to your Apple TV. Try again."
        var results: [TVPairing.Reply.Result] = []
        /// The id each server has on this TV, by the iPhone's id.
        var idsHere: [UUID: UUID] = [:]
        for step in steps {
            let server = step.server
            let name = TVPhoneSignIn.displayName(of: server)
            guard !Task.isCancelled else {
                results.append(.init(id: server.id, name: name, error: tookTooLong))
                continue
            }
            do {
                switch step {
                case .signIn(_, let existing):
                    try await signInToSyncedServer(
                        target: SignInTarget(existing),
                        startedFrom: storedCredentials(for: existing.id),
                        secret: server.secret ?? "",
                        username: server.username,
                        customHeaders: server.customHeaders,
                        activate: false
                    )
                    idsHere[server.id] = existing.id
                case .add:
                    let added = try await connectServer(
                        id: nil,
                        name: server.name,
                        baseURL: server.baseURL,
                        token: server.secret,
                        authMethod: server.authMethod,
                        username: server.username,
                        customHeaders: server.customHeaders,
                        allowInvalidTLS: server.allowInvalidTLS,
                        alertsEnabled: server.alertsEnabled,
                        color: server.color,
                        iconName: server.iconName,
                        makeActive: false,
                        insertOnly: true
                    )
                    idsHere[server.id] = added.profile.id
                case .refuse(_, let mismatch):
                    results.append(.init(id: server.id, name: name, error: mismatch.message))
                    continue
                }
                results.append(.init(id: server.id, name: name, error: nil))
            } catch {
                results.append(.init(id: server.id, name: name, error: Task.isCancelled ? tookTooLong : TVServerError.message(for: error)))
            }
        }

        // Show the server this TV asked for, or else the first one that worked if no server of
        // your own is on screen yet; not once the deadline has passed.
        guard !Task.isCancelled else { return results }
        let signedIn = results.filter { $0.error == nil }.compactMap { idsHere[$0.id] }
        let showsOwnServer = hasToken && activeServer.map { !$0.isDemo } == true
        if let target = requested.first(where: signedIn.contains) ?? (showsOwnServer ? nil : signedIn.first),
           target != activeServerID
        {
            await switchServer(to: target)
        }
        return results
    }
}
