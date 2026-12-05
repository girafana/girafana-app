import CoreImage.CIFilterBuiltins
import Network
import Observation

/// The TV's half of signing in with an iPhone. It shows a code and listens on the local network
/// until an iPhone says hello, sealed to that code's key. The two settle a confirmation code that
/// neither can choose, and both screens show it. The iPhone sends its servers only once the
/// person there has checked it, and the TV uses them, and asks Grafana anything, only once the
/// person here has approved them with that code in view: anyone else who can see this screen
/// could say hello too.
/// A code works once. Every few minutes without a hello, a new key and a new code replace it.
/// After a handover that didn't sign in, no new code goes up until someone here asks for one: a
/// code that came back by itself after every try would let someone keep trying until the two
/// screens happened to show the same digits.
@MainActor @Observable
final class TVPhoneSignIn {
    enum Status: Equatable {
        case waiting
        case signingIn
        /// Signing in with an iPhone can't work here: nothing listens.
        case failed(String)
        /// A handover ended without signing in. No code is up until `startOver()`.
        case interrupted(String)
    }

    /// A handover waiting for a person: for the one at the iPhone to send (`steps` nil), or for
    /// the one at the TV to approve the servers that came.
    struct Approval: Identifiable {
        let id = UUID()
        let code: String
        let steps: [TVPairing.Step]?
    }

    private(set) var status: Status = .waiting
    /// The code on screen, if there is one.
    private(set) var invite: TVPairing.Invite?
    private(set) var qrImage: CGImage?
    private(set) var approval: Approval?

    private var session: TVPairing.Session
    private var listener: NWListener?
    /// Connections still sending their request, a few at a time.
    private var receiving: [ObjectIdentifier: (connection: NWConnection, task: Task<Void, Never>)] = [:]
    /// The one handover a code gets.
    private var handover: (id: UUID, connection: NWConnection, task: Task<Void, Never>)?
    private var decision: (id: UUID, continuation: CheckedContinuation<Bool, Never>)?
    /// The servers' message, once it has come.
    private var arrived: Data?
    private var isClosed = false
    /// Set by a handover that didn't sign in, and cleared only by `startOver()`, which someone at
    /// the TV asks for. Kept apart from `status`, so nothing else can lift it.
    private(set) var needsNewCodeTap = false

    private let requestedServerIDs: [UUID]
    /// Whether iPhones can find it on the local network; a test connects to `port` instead.
    private let advertises: Bool
    private let plan: @MainActor (TVPairing.Payload) throws -> [TVPairing.Step]
    private let apply: @MainActor ([TVPairing.Step]) async -> [TVPairing.Reply.Result]
    private let onSignedIn: @MainActor () -> Void

    static let maxReceiving = 4
    static let receiveSeconds: Double = 20
    static let approvalSeconds: Double = 120
    static let signInSeconds: Double = 60

    static let unavailableMessage = "Signing in with your iPhone isn’t available right now. Use the form on the right instead."
    static let interruptedMessage = "Sign-in didn’t finish."
    static let fallbackMessage = "Couldn’t sign in. Try again."

    init(
        requestedServerIDs: [UUID],
        advertises: Bool = true,
        plan: @escaping @MainActor (TVPairing.Payload) throws -> [TVPairing.Step],
        apply: @escaping @MainActor ([TVPairing.Step]) async -> [TVPairing.Reply.Result],
        onSignedIn: @escaping @MainActor () -> Void
    ) {
        self.requestedServerIDs = requestedServerIDs
        self.advertises = advertises
        self.plan = plan
        self.apply = apply
        self.onSignedIn = onSignedIn
        session = TVPairing.Session(requestedServerIDs: requestedServerIDs)
    }

    /// Asking the person at the TV, or signing in: the code on screen isn't renewed meanwhile.
    var isBusy: Bool { handover != nil }

    /// Connections that came to the code on screen and haven't said hello yet.
    var waitingConnections: Int { receiving.count }

    /// The port it listens on, once it does (before that, the listener says 0).
    var port: NWEndpoint.Port? { listener?.port.flatMap { $0 == .any ? nil : $0 } }

    /// A new key and a new code; the old code stops working at once. Not while a handover is on,
    /// and not after one that didn't sign in: then only `startOver()` puts up a new code.
    func renewCode() {
        guard !isClosed, handover == nil, !needsNewCodeTap else { return }
        stopListening()
        session = TVPairing.Session(requestedServerIDs: requestedServerIDs)
        let current = session
        invite = current.invite
        qrImage = Self.qrCode(for: current.invite.url)
        do {
            let listener = try NWListener(using: .tcp)
            if advertises {
                listener.service = NWListener.Service(name: current.invite.sessionID, type: TVPairing.serviceType)
            }
            listener.newConnectionHandler = { [weak self] connection in
                Task { @MainActor in self?.accept(connection, for: current) }
            }
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                guard case .failed = state else { return }
                Task { @MainActor in
                    // Only the listener for the code on screen counts.
                    guard let self, let listener, listener === self.listener else { return }
                    self.listenerFailed()
                }
            }
            listener.start(queue: .main)
            self.listener = listener
        } catch {
            status = .failed(Self.unavailableMessage)
        }
    }

    /// Nothing listens for the code on screen any more. Waiting for someone here to ask for a new
    /// code stays as it is.
    func listenerFailed() {
        guard !needsNewCodeTap else { return }
        status = .failed(Self.unavailableMessage)
    }

    /// Someone here asked for a new code after a handover that didn't sign in.
    func startOver() {
        guard needsNewCodeTap else { return }
        needsNewCodeTap = false
        status = .waiting
        renewCode()
    }

    /// The form appeared: a code goes up, unless a handover that didn't sign in is still waiting
    /// for someone here to ask for a new one.
    func start() {
        isClosed = false
        renewCode()
    }

    /// The form went away: nothing listens, waits or signs in until `start()`. A handover still on
    /// counts as one that didn't sign in.
    func close() {
        isClosed = true
        if handover != nil { lock(Self.interruptedMessage) }
        stopListening()
        invite = nil
        qrImage = nil
        handover?.connection.cancel()
        handover?.task.cancel()
        handover = nil
        decide(false)
        approval = nil
    }

    /// The person at the TV answered `approval` (any pending one when `id` is nil).
    func decide(_ approved: Bool, for id: UUID? = nil) {
        guard let decision, id == nil || id == decision.id else { return }
        self.decision = nil
        decision.continuation.resume(returning: approved)
    }

    private func stopListening() {
        listener?.cancel()
        listener = nil
        for entry in receiving.values {
            entry.connection.cancel()
            entry.task.cancel()
        }
        receiving = [:]
    }

    private func accept(_ connection: NWConnection, for session: TVPairing.Session) {
        // One for an older code, one while a handover is on, or one too many at once.
        guard !isClosed, listener != nil, handover == nil,
              session.invite.sessionID == self.session.invite.sessionID,
              receiving.count < Self.maxReceiving
        else {
            connection.cancel()
            return
        }
        let key = ObjectIdentifier(connection)
        connection.start(queue: .main)
        let task = Task { [weak self] in
            let request = try? await TVPairingWire.withTimeout(Self.receiveSeconds, cancelling: connection) {
                try await TVPairingWire.receive(on: connection)
            }
            self?.received(request, on: connection, key: key, session: session)
        }
        receiving[key] = (connection, task)
    }

    private func received(_ message: Data?, on connection: NWConnection, key: ObjectIdentifier, session: TVPairing.Session) {
        receiving[key] = nil
        // Not sealed to this code: someone else on the network. The code stays up.
        guard let message, let handover = try? session.openHello(message) else {
            connection.cancel()
            return
        }
        // One handover per code: a second connection that opened while this code was still up
        // loses to the first, and so does one for a code that has since been renewed.
        guard !isClosed, listener != nil, self.handover == nil,
              session.invite.sessionID == self.session.invite.sessionID
        else {
            connection.cancel()
            return
        }
        stopListening()
        // The code is used up: it leaves the screen now, not once someone here has answered.
        invite = nil
        qrImage = nil
        let id = UUID()
        let task = Task { [weak self] in
            await self?.hand(over: handover, id: id, on: connection)
            connection.cancel()
        }
        self.handover = (id, connection, task)
    }

    /// Runs in the handover's own task. Once `close()` has canceled it, it leaves everything as
    /// `close()` left it, even if the form has come back meanwhile.
    private func hand(over hello: TVPairing.TVHandover, id: UUID, on connection: NWConnection) async {
        var handover = hello
        // Settle the code: this TV's nonce answers the hello, then the iPhone reveals the nonce
        // its hello committed to. Anything else, and this code is done.
        let nonce = handover.nonceMessage
        let reveal = try? await TVPairingWire.withTimeout(Self.receiveSeconds, cancelling: connection) {
            try await TVPairingWire.send(nonce, on: connection)
            return try await TVPairingWire.receive(on: connection)
        }
        guard !isClosed, !Task.isCancelled else { return }
        guard let reveal, let code = try? handover.openReveal(reveal) else {
            finish()
            return
        }

        // Both screens show the code. The iPhone sends its servers only once the person there has
        // seen it here; until then nothing secret has come.
        let waiting = Approval(code: code, steps: nil)
        arrived = nil
        let receiver = Task { [weak self] in
            // Longer than the approval itself, whose expiry turns the handover down with a reply
            // before the connection closes.
            let message = try? await TVPairingWire.withTimeout(Self.approvalSeconds + 30, cancelling: connection) {
                try await TVPairingWire.receive(on: connection)
            }
            self?.delivered(message, for: waiting.id)
        }
        let sent = await ask(waiting)
        receiver.cancel()
        guard !isClosed, !Task.isCancelled else { return }
        guard sent, let message = arrived else {
            // Canceled here, or the iPhone stopped or went away.
            await send(TVPairing.Reply(results: [], declined: true), with: handover, on: connection)
            if stillOwns(id) { finish() }
            return
        }
        arrived = nil

        // Checked before anything goes out over the network.
        guard let payload = try? handover.openPayload(message), let steps = try? plan(payload) else {
            finish(failing: Self.fallbackMessage)
            return
        }
        var results: [UUID: TVPairing.Reply.Result] = [:]
        for case .refuse(let server, let mismatch) in steps {
            results[server.id] = .init(id: server.id, name: Self.displayName(of: server), error: mismatch.message)
        }

        let toSignIn = steps.filter { !$0.isRefused }
        if !toSignIn.isEmpty {
            let approved = await ask(Approval(code: code, steps: toSignIn))
            guard !isClosed, !Task.isCancelled else { return }
            guard approved else {
                await send(TVPairing.Reply(results: [], declined: true), with: handover, on: connection)
                if stillOwns(id) { finish() }
                return
            }
            status = .signingIn
            for result in await signIn(toSignIn) {
                results[result.id] = result
            }
        }

        let reply = TVPairing.Reply(results: steps.compactMap { results[$0.server.id] })
        await send(reply, with: handover, on: connection)
        guard !isClosed, !Task.isCancelled else { return }
        if reply.results.contains(where: { $0.error == nil }) {
            self.handover = nil
            onSignedIn()
        } else {
            finish(failing: reply.results.compactMap(\.error).first ?? Self.fallbackMessage)
        }
    }

    /// Whether the handover `id` is still the one in charge. While it waited (for a reply to go
    /// out, say) the form may have closed and come back, and someone may have asked for a new
    /// code: that code's listener isn't this handover's to take down.
    private func stillOwns(_ id: UUID) -> Bool {
        !isClosed && !Task.isCancelled && handover?.id == id
    }

    /// The servers' message came for `id` (nil: the iPhone stopped, went away or took too long).
    private func delivered(_ message: Data?, for id: UUID) {
        guard decision?.id == id else { return }
        arrived = message
        decide(message != nil, for: id)
    }

    /// Ends this code's handover without signing in. The code is gone, and no new one goes up
    /// until someone here asks for it.
    private func finish(failing message: String? = nil) {
        handover = nil
        stopListening()
        lock(message ?? Self.interruptedMessage)
    }

    private func lock(_ message: String) {
        needsNewCodeTap = true
        invite = nil
        qrImage = nil
        status = .interrupted(message)
    }

    /// Shows `approval` and waits for a person, for a couple of minutes at most.
    private func ask(_ approval: Approval) async -> Bool {
        self.approval = approval
        let expiry = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(Self.approvalSeconds))
                self?.decide(false, for: approval.id)
            } catch {}
        }
        let approved = await withCheckedContinuation { continuation in
            if isClosed {
                continuation.resume(returning: false)
            } else {
                decision = (approval.id, continuation)
            }
        }
        expiry.cancel()
        if self.approval?.id == approval.id { self.approval = nil }
        return approved
    }

    /// Signs in, giving Grafana a minute in all; what's still going then is stopped.
    private func signIn(_ steps: [TVPairing.Step]) async -> [TVPairing.Reply.Result] {
        let apply = apply
        let work = Task { await apply(steps) }
        let deadline = Task {
            do {
                try await Task.sleep(for: .seconds(Self.signInSeconds))
                work.cancel()
            } catch {}
        }
        let results = await withTaskCancellationHandler {
            await work.value
        } onCancel: {
            work.cancel()
        }
        deadline.cancel()
        return results
    }

    private func send(_ reply: TVPairing.Reply, with handover: TVPairing.TVHandover, on connection: NWConnection) async {
        guard let sealed = try? TVPairing.sealReply(reply, key: handover.replyKey) else { return }
        _ = try? await TVPairingWire.withTimeout(10, cancelling: connection) {
            try await TVPairingWire.send(sealed, on: connection)
        }
    }

    static func displayName(of server: TVPairing.Server) -> String {
        let name = server.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty { return name }
        return TVPairing.address(of: server)?.host ?? TVPairing.displayAddress(of: server)
    }

    private static func qrCode(for url: URL) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(url.absoluteString.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 12, y: 12))
        return CIContext().createCGImage(scaled, from: scaled.extent)
    }
}

extension TVPairing.Mismatch {
    /// Shown on the iPhone, under the server's name.
    var message: String {
        switch self {
        case .address:
            "Your Apple TV has a different address for this server. iCloud may still be updating it, so try again in a few minutes."
        case .settings:
            "Your Apple TV has different sign-in settings for this server. iCloud may still be updating them, so try again in a few minutes."
        }
    }
}
