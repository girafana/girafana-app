#if os(iOS)
import LocalAuthentication
import SwiftUI

/// Signs in on an Apple TV from this iPhone: scan the code the TV shows, pick the servers, check
/// that both screens show the same confirmation code, confirm it's you, and send. Tokens and
/// proxy headers only leave this iPhone after that check, sealed for that TV only.
struct SendToAppleTVSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss
    /// Set only by scanning in Girafana, never by a link: a link could hold anyone's code.
    @State private var invite: TVPairing.Invite?
    @State private var selected: Set<UUID> = []
    @State private var phase: Phase = .choosing
    @State private var link: AppleTVLink?
    @State private var isConfirmingOwner = false

    enum Phase: Equatable {
        case choosing
        case connecting
        /// Both screens show the code; nothing secret has gone yet.
        case comparing(code: String)
        /// Sent; the TV asks the person there.
        case waiting(code: String)
        case sent(TVPairing.Reply)
        case stopped(String)
    }

    /// Servers this device is signed in to. The demo isn't sent, and neither is a server still
    /// waiting for its token on this device.
    private var sendable: [ServerProfile] {
        appState.realServers.filter { CredentialStore.shared.hasCredentials(for: $0) }
    }

    private var isSent: Bool {
        if case .sent = phase { return true }
        return false
    }

    private var isWaiting: Bool {
        if case .waiting = phase { return true }
        return false
    }

    private static let canceledOnTV = "Sign-in was canceled on your Apple TV. To try again, select New Code there, then tap Scan Again."
    private static let unreachable = "Couldn’t reach your Apple TV. Make sure both devices are on the same network and Girafana is turned on in Settings → Privacy & Security → Local Network, then scan the code again."
    private static let couldNotSend = "Couldn’t send to your Apple TV. To try again, select New Code there, then tap Scan Again."

    var body: some View {
        NavigationStack {
            Group {
                if case .sent(let reply) = phase {
                    results(reply)
                } else if phase == .connecting {
                    connecting
                } else if case .comparing(let code) = phase {
                    comparing(code)
                } else if case .waiting(let code) = phase {
                    waiting(code)
                } else if case .stopped(let message) = phase {
                    stopped(message)
                } else if sendable.isEmpty {
                    ContentUnavailableView(
                        "No Servers to Send",
                        systemImage: "appletv",
                        description: Text("First connect to a Grafana server here, then scan the code on your Apple TV again.")
                    )
                } else if invite == nil {
                    AppleTVCodeScanner { scanned in
                        invite = scanned
                        preselect(for: scanned)
                    }
                } else {
                    chooser
                }
            }
            .girafanaScreen("Sign In on Apple TV")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if !isSent {
                        Button("Cancel") { dismiss() }
                            .disabled(isWaiting)
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isSent {
                        Button("Done") { dismiss() }
                    } else if let invite, phase == .choosing, !sendable.isEmpty {
                        Button("Next") {
                            Task { await connect(to: invite) }
                        }
                        .disabled(selected.isEmpty)
                    }
                }
            }
        }
        .interactiveDismissDisabled(isWaiting)
        .onDisappear { link?.cancel() }
    }

    private var chooser: some View {
        Form {
            Section {
                ForEach(sendable) { server in
                    Toggle(isOn: binding(for: server.id)) {
                        VStack(alignment: .leading, spacing: GirafanaSpacing.xxxs) {
                            Text(server.displayName)
                            Text(server.baseURL)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
            } header: {
                Text("Servers")
            } footer: {
                Text("Sign-in details go straight to your Apple TV, and only it can read them.")
            }
        }
    }

    private var connecting: some View {
        VStack(spacing: GirafanaSpacing.l) {
            ProgressView()
            Text("Connecting to your Apple TV…")
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// The code the TV shows too, if it's the TV this iPhone reached. Nothing secret has left
    /// this iPhone yet.
    private func comparing(_ code: String) -> some View {
        VStack(spacing: GirafanaSpacing.xxl) {
            codeView(code)
            Text("Look at your Apple TV. Tap Send only if it shows this code.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                Task { await send() }
            } label: {
                Text("Send")
                    .frame(maxWidth: 280)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(isConfirmingOwner)
        }
        .padding(GirafanaSpacing.xxxl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Sent; the TV asks the person there.
    private func waiting(_ code: String) -> some View {
        VStack(spacing: GirafanaSpacing.xxl) {
            codeView(code)
            Text("To finish, select Sign In on your Apple TV.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            ProgressView()
        }
        .padding(GirafanaSpacing.xxxl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func codeView(_ code: String) -> some View {
        Text(code)
            .font(.system(size: 64, weight: .bold, design: .rounded))
            .monospacedDigit()
            .tracking(12)
            .accessibilityLabel("Confirmation code \(code.map(String.init).joined(separator: " "))")
    }

    private func stopped(_ message: String) -> some View {
        VStack(spacing: GirafanaSpacing.xl) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.largeTitle)
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            Text(message)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Button("Scan Again") {
                link?.cancel()
                link = nil
                invite = nil
                phase = .choosing
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(GirafanaSpacing.xxxl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func results(_ reply: TVPairing.Reply) -> some View {
        Form {
            Section {
                ForEach(reply.results, id: \.id) { result in
                    if let error = result.error {
                        VStack(alignment: .leading, spacing: GirafanaSpacing.xxs) {
                            Label(result.name, systemImage: "xmark.circle.fill")
                                .foregroundStyle(.red)
                            Text(error)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Label(result.name, systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    }
                }
            } header: {
                Text("Sign-In Results")
            } footer: {
                if reply.results.contains(where: { $0.error != nil }) {
                    Text("To try again, select New Code on your Apple TV, then scan the new code.")
                }
            }
        }
    }

    private func binding(for id: UUID) -> Binding<Bool> {
        Binding(
            get: { selected.contains(id) },
            set: { isOn in
                if isOn { selected.insert(id) } else { selected.remove(id) }
            }
        )
    }

    /// The servers the TV asked for, or else the one on screen here, or the only one.
    private func preselect(for invite: TVPairing.Invite) {
        let ids = Set(sendable.map(\.id))
        let requested = Set(invite.requestedServerIDs).intersection(ids)
        if !requested.isEmpty {
            selected = requested
        } else if let active = appState.activeServerID, ids.contains(active) {
            selected = [active]
        } else if ids.count == 1 {
            selected = ids
        }
    }

    /// Finds the TV and settles the code with it, so both screens show it. Nothing secret goes yet.
    private func connect(to invite: TVPairing.Invite) async {
        phase = .connecting
        guard let link = try? AppleTVLink(invite: invite) else {
            phase = .stopped(Self.couldNotSend)
            return
        }
        // Set before it connects, so closing the sheet meanwhile stops it.
        self.link = link
        do {
            let code = try await link.connect()
            guard self.link === link else { return }
            phase = .comparing(code: code)
            // Turned down on the TV, or the TV gave up, while the person was still checking.
            let early = try? await link.reply()
            if case .comparing = phase, self.link === link {
                phase = .stopped(early?.declined == true ? Self.canceledOnTV : Self.couldNotSend)
            }
        } catch {
            guard self.link === link else { return }
            phase = .stopped(error as? AppleTVLink.SendError == .badReply ? Self.couldNotSend : Self.unreachable)
        }
    }

    /// The person saw the same code on the TV: confirm it's them, then send the servers.
    private func send() async {
        guard let link, case .comparing(let code) = phase else { return }
        isConfirmingOwner = true
        let owner = await confirmOwner()
        isConfirmingOwner = false
        // The TV may have turned it down meanwhile.
        guard case .comparing = phase else { return }
        switch owner {
        case .confirmed:
            break
        case .cancelled:
            return
        case .noPasscode:
            link.cancel()
            phase = .stopped("To send sign-in details, set a passcode on this iPhone in Settings.")
            return
        case .unavailable:
            link.cancel()
            phase = .stopped(Self.couldNotSend)
            return
        }

        let store = CredentialStore.shared
        let servers = sendable.filter { selected.contains($0.id) }.map { profile in
            TVPairing.Server(
                profile: profile,
                secret: profile.authMethod == .anonymous ? nil : store.loadToken(for: profile.id),
                customHeaders: store.loadCustomHeaders(for: profile.id)
            )
        }
        phase = .waiting(code: code)
        do {
            let reply = try await link.send(TVPairing.Payload(servers: servers))
            phase = reply.declined == true ? .stopped(Self.canceledOnTV) : .sent(reply)
        } catch AppleTVLink.SendError.unreachable {
            phase = .stopped(Self.unreachable)
        } catch {
            phase = .stopped(Self.couldNotSend)
        }
    }

    private enum OwnerCheck {
        case confirmed
        case cancelled
        case noPasscode
        case unavailable
    }

    /// Sign-in details leave this device, so its owner confirms first. Without a passcode
    /// there's no way to, and nothing is sent.
    private func confirmOwner() async -> OwnerCheck {
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            return error?.code == LAError.passcodeNotSet.rawValue ? .noPasscode : .unavailable
        }
        do {
            let confirmed = try await context.evaluatePolicy(
                .deviceOwnerAuthentication,
                localizedReason: "Send sign-in details to your Apple TV."
            )
            return confirmed ? .confirmed : .cancelled
        } catch {
            return .cancelled
        }
    }
}
#endif
