import CryptoKit
import Foundation

/// Signing in on an Apple TV with an iPhone. The TV shows a QR code holding a one-time public key
/// and the name it listens under on the local network. The iPhone seals the servers it sends,
/// tokens and proxy headers included, to that key, so only the TV that showed the code can open
/// them, and hands them over directly: nothing passes through a server of ours.
public enum TVPairing {
    /// The Bonjour service the TV listens under while it shows a code.
    public static let serviceType = "_girafana-tv._tcp"
    /// Anything larger is not a list of servers.
    public static let maxMessageBytes = 256 * 1024

    static let ciphersuite = HPKE.Ciphersuite.Curve25519_SHA256_ChachaPoly
    static let info = Data("girafana tv pairing v1".utf8)
    static let replyContext = Data("girafana tv pairing reply".utf8)
    static let codeContext = Data("girafana tv pairing code".utf8)
    static let commitmentContext = Data("girafana tv pairing commitment".utf8)
    static let tvNonceContext = Data("girafana tv pairing tv nonce".utf8)
    static let nonceBytes = 16
    /// More than this many servers in one handover is not something this app sends.
    public static let maxServers = 20

    /// What the QR code carries: `girafana://tv-pair?v=1&s=<session>&k=<public key>&r=<server ids>`.
    public struct Invite: Identifiable, Equatable, Sendable {
        /// Random; the TV's Bonjour instance name and the data every message is bound to.
        public let sessionID: String
        /// The TV's one-time Curve25519 key, raw.
        public let publicKey: Data
        /// Servers the TV is waiting to be signed in to, picked already on the iPhone.
        public let requestedServerIDs: [UUID]

        public var id: String { sessionID }

        public init(sessionID: String, publicKey: Data, requestedServerIDs: [UUID]) {
            self.sessionID = sessionID
            self.publicKey = publicKey
            self.requestedServerIDs = requestedServerIDs
        }

        public init?(url: URL) {
            guard url.scheme == "girafana", url.host == "tv-pair",
                  let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
                  items.first(where: { $0.name == "v" })?.value == "1",
                  let session = items.first(where: { $0.name == "s" })?.value,
                  (16...64).contains(session.count),
                  session.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }),
                  let key = items.first(where: { $0.name == "k" })?.value.flatMap(Data.init(base64URL:)),
                  key.count == 32
            else { return nil }
            let requested = (items.first(where: { $0.name == "r" })?.value ?? "")
                .split(separator: ",")
                .prefix(32)
                .compactMap { Data(base64URL: String($0)).flatMap(UUID.init(data:)) }
            self.init(sessionID: session, publicKey: key, requestedServerIDs: requested)
        }

        public var url: URL {
            var components = URLComponents()
            components.scheme = "girafana"
            components.host = "tv-pair"
            var items = [
                URLQueryItem(name: "v", value: "1"),
                URLQueryItem(name: "s", value: sessionID),
                URLQueryItem(name: "k", value: publicKey.base64URLEncodedString()),
            ]
            if !requestedServerIDs.isEmpty {
                items.append(URLQueryItem(
                    name: "r",
                    value: requestedServerIDs.map { $0.data.base64URLEncodedString() }.joined(separator: ",")
                ))
            }
            components.queryItems = items
            return components.url!
        }
    }

    /// One server as the iPhone sends it.
    public struct Server: Codable, Identifiable, Equatable, Sendable {
        public var id: UUID
        public var name: String
        public var baseURL: String
        public var authMethod: ServerAuthMethod
        public var username: String?
        public var allowInvalidTLS: Bool
        public var alertsEnabled: Bool
        public var color: ServerBadgeColor
        public var iconName: String?
        /// The token or password; nil for a server without sign-in.
        public var secret: String?
        public var customHeaders: [CustomHTTPHeader]

        public init(profile: ServerProfile, secret: String?, customHeaders: [CustomHTTPHeader]) {
            id = profile.id
            name = profile.name
            baseURL = profile.baseURL
            authMethod = profile.authMethod
            username = profile.username
            allowInvalidTLS = profile.allowInvalidTLS
            alertsEnabled = profile.alertsEnabled
            color = profile.color
            iconName = profile.iconName
            self.secret = secret
            self.customHeaders = customHeaders
        }
    }

    public struct Payload: Codable, Equatable, Sendable {
        public var servers: [Server]

        public init(servers: [Server]) {
            self.servers = servers
        }
    }

    /// The TV's answer: per server, whether it signed in, and if not, why.
    public struct Reply: Codable, Equatable, Sendable {
        public struct Result: Codable, Equatable, Sendable {
            public var id: UUID
            public var name: String
            public var error: String?

            public init(id: UUID, name: String, error: String?) {
                self.id = id
                self.name = name
                self.error = error
            }
        }

        public var results: [Result]
        /// The person at the TV turned the handover down.
        public var declined: Bool?

        public init(results: [Result], declined: Bool? = nil) {
            self.results = results
            self.declined = declined
        }
    }

    public enum PairingError: Error, Equatable {
        case malformed
        case tooLarge
    }

    private struct Envelope: Codable {
        var v: Int
        var enc: Data
        var ct: Data
    }

    /// What the iPhone's first message starts with, followed by its commitment. It carries
    /// nothing secret: the sign-in details only follow once the person has seen the same code on
    /// both screens.
    static let hello = Data("girafana tv pairing hello".utf8)

    // MARK: - The code both screens show

    /// The code comes from this handover's shared secret and a random nonce from each side, and
    /// neither side can choose it. The iPhone commits to its nonce in the hello, the TV answers
    /// with its own, and only then does the iPhone reveal its nonce, which must match what it
    /// committed to. Someone in the middle (their own QR code over the TV's) has to commit to the
    /// TV before they see the TV's nonce, and answer the iPhone before they see the iPhone's. So
    /// they can't work out offline which hello would give the TV the code the iPhone shows: the
    /// two codes match by chance, one time in 10,000, and a code takes one hello.
    struct Transcript {
        let secret: SymmetricKey
        let encapsulatedKey: Data
        let recipientKey: Data
        let sessionID: Data
        let commitment: Data

        func confirmation(phoneNonce: Data, tvNonce: Data) -> Data {
            var mac = HMAC<SHA256>(key: secret)
            for part in [encapsulatedKey, recipientKey, sessionID, commitment, phoneNonce, tvNonce] {
                mac.update(data: withUnsafeBytes(of: UInt32(part.count).bigEndian) { Data($0) })
                mac.update(data: part)
            }
            return Data(mac.finalize())
        }
    }

    /// The four digits of a confirmation value.
    static func code(from confirmation: Data) -> String {
        let value = confirmation.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        return String(format: "%04u", value % 10_000)
    }

    static func randomNonce() -> Data {
        SymmetricKey(size: SymmetricKeySize(bitCount: nonceBytes * 8)).withUnsafeBytes { Data($0) }
    }

    static func commitment(to nonce: Data) -> Data {
        Data(SHA256.hash(data: commitmentContext + nonce))
    }

    static func openTVNonce(_ message: Data, key: SymmetricKey) throws -> Data {
        let box = try ChaChaPoly.SealedBox(combined: message)
        let nonce = try ChaChaPoly.open(box, using: key, authenticating: tvNonceContext)
        guard nonce.count == nonceBytes else { throw PairingError.malformed }
        return nonce
    }

    public static func openReply(_ data: Data, key: SymmetricKey) throws -> Reply {
        let box = try ChaChaPoly.SealedBox(combined: data)
        return try JSONDecoder().decode(Reply.self, from: ChaChaPoly.open(box, using: key, authenticating: replyContext))
    }

    public static func sealReply(_ reply: Reply, key: SymmetricKey) throws -> Data {
        try ChaChaPoly.seal(JSONEncoder().encode(reply), using: key, authenticating: replyContext).combined
    }

    // MARK: - iPhone

    /// The iPhone's side of one handover. `hello` goes first; `reveal(answering:)` takes the
    /// TV's answer and gives `code`. The servers are sealed with `seal(_:)` only after the person
    /// has checked that the TV shows the same code, so a fake code (a sticker over the TV,
    /// another screen) never gets them.
    public struct PhoneHandover {
        private var sender: HPKE.Sender
        private let transcript: Transcript
        private let phoneNonce: Data
        /// The first message, for the TV that showed the code.
        public let hello: Data
        /// Opens the TV's answers.
        public let replyKey: SymmetricKey
        /// Set once the TV has answered the hello.
        private(set) var confirmation: Data?

        /// The four digits both screens show, once the TV has answered the hello.
        public var code: String? { confirmation.map(TVPairing.code(from:)) }

        public init(invite: Invite) throws {
            let recipient = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: invite.publicKey)
            var sender = try HPKE.Sender(recipientKey: recipient, ciphersuite: TVPairing.ciphersuite, info: TVPairing.info)
            let sessionID = Data(invite.sessionID.utf8)
            phoneNonce = TVPairing.randomNonce()
            let commitment = TVPairing.commitment(to: phoneNonce)
            let ciphertext = try sender.seal(TVPairing.hello + commitment, authenticating: sessionID)
            hello = try JSONEncoder().encode(Envelope(v: 1, enc: sender.encapsulatedKey, ct: ciphertext))
            replyKey = try sender.exportSecret(context: TVPairing.replyContext, outputByteCount: 32)
            transcript = Transcript(
                secret: try sender.exportSecret(context: TVPairing.codeContext, outputByteCount: 32),
                encapsulatedKey: sender.encapsulatedKey,
                recipientKey: invite.publicKey,
                sessionID: sessionID,
                commitment: commitment
            )
            self.sender = sender
        }

        /// Takes the TV's answer to the hello, which gives `code`, and returns the message that
        /// gives the TV the same code.
        public mutating func reveal(answering message: Data) throws -> Data {
            try reveal(answering: message, revealing: phoneNonce)
        }

        /// Reveals `nonce`: only in a test is it ever another than the one the hello committed to.
        mutating func reveal(answering message: Data, revealing nonce: Data) throws -> Data {
            guard confirmation == nil else { throw PairingError.malformed }
            let tvNonce = try TVPairing.openTVNonce(message, key: replyKey)
            let reveal = try sender.seal(nonce, authenticating: transcript.sessionID)
            confirmation = transcript.confirmation(phoneNonce: phoneNonce, tvNonce: tvNonce)
            return reveal
        }

        /// The servers, as the last message of this handover, once there's a code.
        public mutating func seal(_ payload: Payload) throws -> Data {
            guard confirmation != nil else { throw PairingError.malformed }
            let message = try sender.seal(JSONEncoder().encode(payload), authenticating: transcript.sessionID)
            guard message.count <= TVPairing.maxMessageBytes else { throw PairingError.tooLarge }
            return message
        }
    }

    // MARK: - Apple TV

    /// One code on the TV: a fresh key pair that lives only in memory, for one handover.
    public struct Session: Sendable {
        private let privateKey: Curve25519.KeyAgreement.PrivateKey
        public let invite: Invite

        public init(requestedServerIDs: [UUID]) {
            privateKey = Curve25519.KeyAgreement.PrivateKey()
            var random = SystemRandomNumberGenerator()
            let sessionBytes = Data((0..<16).map { _ in UInt8.random(in: .min ... .max, using: &random) })
            invite = Invite(
                sessionID: sessionBytes.base64URLEncodedString(),
                publicKey: privateKey.publicKey.rawRepresentation,
                requestedServerIDs: requestedServerIDs
            )
        }

        /// Opens an iPhone's first message. Anything not sealed to this code's key fails here.
        public func openHello(_ message: Data) throws -> TVHandover {
            guard message.count <= maxMessageBytes else { throw PairingError.tooLarge }
            guard let envelope = try? JSONDecoder().decode(Envelope.self, from: message), envelope.v == 1 else {
                throw PairingError.malformed
            }
            let sessionID = Data(invite.sessionID.utf8)
            var recipient = try HPKE.Recipient(
                privateKey: privateKey,
                ciphersuite: ciphersuite,
                info: info,
                encapsulatedKey: envelope.enc
            )
            let hello = try recipient.open(envelope.ct, authenticating: sessionID)
            guard hello.count == TVPairing.hello.count + SHA256.byteCount,
                  hello.starts(with: TVPairing.hello)
            else { throw PairingError.malformed }
            let transcript = Transcript(
                secret: try recipient.exportSecret(context: codeContext, outputByteCount: 32),
                encapsulatedKey: envelope.enc,
                recipientKey: invite.publicKey,
                sessionID: sessionID,
                commitment: Data(hello.suffix(SHA256.byteCount))
            )
            return try TVHandover(
                recipient: recipient,
                transcript: transcript,
                replyKey: recipient.exportSecret(context: replyContext, outputByteCount: 32)
            )
        }
    }

    /// The TV's side of one handover, after the iPhone's hello: `nonceMessage` answers it, and
    /// `openReveal(_:)` takes the iPhone's reply to that and gives the code.
    public struct TVHandover {
        private var recipient: HPKE.Recipient
        private let transcript: Transcript
        private let tvNonce: Data
        /// The answer to the hello: this TV's nonce, chosen after the iPhone committed to its own.
        public let nonceMessage: Data
        /// Seals the TV's answers.
        public let replyKey: SymmetricKey
        /// Set once the iPhone has revealed its nonce.
        private(set) var confirmation: Data?

        /// The four digits both screens show, once the iPhone has revealed its nonce.
        public var code: String? { confirmation.map(TVPairing.code(from:)) }

        init(recipient: HPKE.Recipient, transcript: Transcript, replyKey: SymmetricKey) throws {
            self.recipient = recipient
            self.transcript = transcript
            self.replyKey = replyKey
            tvNonce = TVPairing.randomNonce()
            nonceMessage = try ChaChaPoly.seal(tvNonce, using: replyKey, authenticating: TVPairing.tvNonceContext).combined
        }

        /// Opens the iPhone's nonce, which must be the one its hello committed to, and returns
        /// the code.
        public mutating func openReveal(_ message: Data) throws -> String {
            guard confirmation == nil, message.count <= maxMessageBytes else { throw PairingError.malformed }
            let phoneNonce = try recipient.open(message, authenticating: transcript.sessionID)
            guard phoneNonce.count == TVPairing.nonceBytes, TVPairing.commitment(to: phoneNonce) == transcript.commitment else {
                throw PairingError.malformed
            }
            let confirmation = transcript.confirmation(phoneNonce: phoneNonce, tvNonce: tvNonce)
            self.confirmation = confirmation
            return TVPairing.code(from: confirmation)
        }

        /// Opens the servers, the last message of the same handover, once there's a code. A
        /// message from any other handover, or one replayed, fails here.
        public mutating func openPayload(_ message: Data) throws -> Payload {
            guard confirmation != nil else { throw PairingError.malformed }
            guard message.count <= maxMessageBytes else { throw PairingError.tooLarge }
            return try JSONDecoder().decode(Payload.self, from: recipient.open(message, authenticating: transcript.sessionID))
        }
    }
}

// MARK: - What the TV does with a request

extension TVPairing {
    /// What the TV will do with one server an iPhone sent, decided before anything goes out over
    /// the network.
    public enum Step: Equatable, Sendable {
        /// A server this TV doesn't have yet: added, and only if it still doesn't have it when
        /// it saves.
        case add(Server)
        /// One it has, set up the same way here: it gets the sign-in details. `existing` is this
        /// TV's copy, the one the person approves.
        case signIn(Server, existing: ServerProfile)
        /// One it has, set up differently here: the details aren't used, so a token never goes
        /// to an address the iPhone didn't send it for.
        case refuse(Server, Mismatch)

        public var server: Server {
            switch self {
            case .add(let server), .signIn(let server, _), .refuse(let server, _): server
            }
        }

        public var isRefused: Bool {
            if case .refuse = self { return true }
            return false
        }
    }

    public enum Mismatch: Equatable, Sendable {
        /// Another address on this TV.
        case address
        /// Another sign-in method, username or certificate setting on this TV.
        case settings
    }

    /// Checks what an iPhone sent against the servers this TV has. A request with anything this
    /// app would never send (no servers or too many, the same server twice, the demo, an address
    /// that isn't http or https, a header that could split a request) is refused whole.
    public static func plan(_ payload: Payload, existing: [ServerProfile]) throws -> [Step] {
        let servers = payload.servers
        guard (1...maxServers).contains(servers.count),
              Set(servers.map(\.id)).count == servers.count,
              servers.allSatisfy(isWellFormed)
        else { throw PairingError.malformed }

        return servers.map { server in
            guard let mine = existing.first(where: { $0.id == server.id }) else { return .add(server) }
            guard Self.address(of: server) == mine.normalizedBaseURL else { return .refuse(server, .address) }
            let sameUser = server.authMethod != .basicAuth || trimmed(server.username) == trimmed(mine.username)
            guard server.authMethod == mine.authMethod, server.allowInvalidTLS == mine.allowInvalidTLS, sameUser else {
                return .refuse(server, .settings)
            }
            return .signIn(server, existing: mine)
        }
    }

    /// The address a server would be reached at, as this app writes it.
    public static func address(of server: Server) -> URL? {
        ServerProfile(id: server.id, baseURL: server.baseURL).normalizedBaseURL
    }

    /// The address to show on a TV anyone in the room can see: no user name or password, query
    /// or fragment that may be in it.
    public static func displayAddress(of server: Server) -> String {
        displayAddress(of: server.baseURL)
    }

    public static func displayAddress(of baseURL: String) -> String {
        guard let url = ServerProfile(baseURL: baseURL).normalizedBaseURL,
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return "" }
        components.user = nil
        components.password = nil
        components.query = nil
        components.fragment = nil
        return components.string ?? url.host ?? ""
    }

    private static func isWellFormed(_ server: Server) -> Bool {
        guard server.id != ServerProfile.demoServerID,
              server.name.count <= 200,
              (server.username?.count ?? 0) <= 256,
              (server.secret?.count ?? 0) <= 16 * 1024,
              (server.iconName?.count ?? 0) <= 100,
              server.customHeaders.count <= 32,
              let url = address(of: server),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty
        else { return false }
        // A token goes into a header of its own.
        if server.authMethod == .bearerToken, let secret = server.secret, breaksLine(secret) { return false }
        return server.customHeaders.allSatisfy { header in
            let name = header.trimmedName
            let nameIsToken = name.unicodeScalars.allSatisfy { headerNameCharacters.contains($0) }
            // A header without a name is dropped when the server is saved, as on the iPhone.
            return !breaksLine(header.name + header.value) && (name.isEmpty || nameIsToken)
        }
    }

    private static func breaksLine(_ value: String) -> Bool {
        value.unicodeScalars.contains { $0 == "\r" || $0 == "\n" || $0 == "\0" }
    }

    /// The characters an HTTP header name may have (RFC 9110 `tchar`).
    private static let headerNameCharacters = CharacterSet(charactersIn:
        "!#$%&'*+-.^_`|~0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ")

    private static func trimmed(_ value: String?) -> String {
        value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
}

extension Data {
    init?(base64URL string: String) {
        var base64 = string.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        self.init(base64Encoded: base64)
    }

    func base64URLEncodedString() -> String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

extension UUID {
    var data: Data {
        withUnsafeBytes(of: uuid) { Data($0) }
    }

    init?(data: Data) {
        guard data.count == 16 else { return nil }
        let bytes = [UInt8](data)
        self.init(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }
}
