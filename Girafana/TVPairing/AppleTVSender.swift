import CryptoKit
import Foundation
import Network

/// The iPhone's half of signing in on an Apple TV: finds the TV that showed the code on the local
/// network and settles a code with it, which both screens show. The sign-in details only go with
/// `send(_:)`, once the person has checked that code on the TV.
@MainActor
final class AppleTVLink {
    enum SendError: Error {
        /// The TV wasn't found or didn't answer: another network, local network access off, or
        /// the code is no longer on screen.
        case unreachable
        /// The TV answered with something this handover's key doesn't open.
        case badReply
    }

    /// How long the TV may take to answer once both screens show the code: the person checks it
    /// (two minutes on the TV at most), then approves the servers there (two more), then the TV
    /// signs in (one).
    static let replySeconds: Double = 330

    private var handover: TVPairing.PhoneHandover
    private let connection: NWConnection
    /// The TV's one answer, once the code is settled: the results, or that it was turned down
    /// there, possibly before the servers were even sent.
    private var answer: Task<Data, Error>?
    private var isCancelled = false

    /// Ready to connect; `cancel()` stops it at any point from here, even while it's still finding
    /// the TV.
    init(invite: TVPairing.Invite) throws {
        handover = try TVPairing.PhoneHandover(invite: invite)
        connection = NWConnection(
            to: .service(name: invite.sessionID, type: TVPairing.serviceType, domain: "local.", interface: nil),
            using: .tcp
        )
    }

    /// Finds the TV and settles the code with it: a hello that commits to a nonce of this
    /// iPhone's, the TV's nonce back, then this iPhone's nonce. Returns the four digits both
    /// screens show. Nothing secret goes yet.
    func connect() async throws -> String {
        guard !isCancelled else { throw SendError.unreachable }
        let connection = connection
        let answer: Data
        do {
            try await TVPairingWire.withTimeout(15, cancelling: connection) {
                try await Self.ready(connection)
            }
            let hello = handover.hello
            answer = try await TVPairingWire.withTimeout(15, cancelling: connection) {
                try await TVPairingWire.send(hello, on: connection)
                return try await TVPairingWire.receive(on: connection)
            }
        } catch {
            connection.cancel()
            throw SendError.unreachable
        }
        let reveal: Data
        do {
            reveal = try handover.reveal(answering: answer)
        } catch {
            connection.cancel()
            throw SendError.badReply
        }
        guard let code = handover.code else {
            connection.cancel()
            throw SendError.badReply
        }
        do {
            try await TVPairingWire.withTimeout(10, cancelling: connection) {
                try await TVPairingWire.send(reveal, on: connection)
            }
        } catch {
            connection.cancel()
            throw SendError.unreachable
        }
        self.answer = Task {
            try await TVPairingWire.withTimeout(Self.replySeconds, cancelling: connection) {
                try await TVPairingWire.receive(on: connection)
            }
        }
        return code
    }

    /// Sends the servers, sealed to this handover, and waits for the TV's answer.
    func send(_ payload: TVPairing.Payload) async throws -> TVPairing.Reply {
        let message = try handover.seal(payload)
        let connection = connection
        do {
            try await TVPairingWire.withTimeout(10, cancelling: connection) {
                try await TVPairingWire.send(message, on: connection)
            }
        } catch {
            throw SendError.unreachable
        }
        return try await reply()
    }

    /// The TV's answer. Before `send(_:)` it only comes if the person turned it down there.
    func reply() async throws -> TVPairing.Reply {
        guard let answer else { throw SendError.unreachable }
        let data: Data
        do {
            data = try await answer.value
        } catch {
            throw SendError.unreachable
        }
        do {
            return try TVPairing.openReply(data, key: handover.replyKey)
        } catch {
            throw SendError.badReply
        }
    }

    /// Stops here, at any point; the TV sees the connection close.
    func cancel() {
        isCancelled = true
        answer?.cancel()
        connection.cancel()
    }

    /// Starts the connection and returns once it's ready. A connection that only waits (no route,
    /// local network access denied) is ended by the caller's timeout.
    private nonisolated static func ready(_ connection: NWConnection) async throws {
        let once = ResumeOnce()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if once.claim() { continuation.resume() }
                case .failed(let error):
                    if once.claim() { continuation.resume(throwing: error) }
                case .cancelled:
                    if once.claim() { continuation.resume(throwing: TVPairingWire.WireError.closed) }
                default:
                    break
                }
            }
            connection.start(queue: .global(qos: .userInitiated))
            // Canceled before it started: no state change is coming.
            if case .cancelled = connection.state, once.claim() {
                continuation.resume(throwing: TVPairingWire.WireError.closed)
            }
        }
        connection.stateUpdateHandler = nil
    }
}
