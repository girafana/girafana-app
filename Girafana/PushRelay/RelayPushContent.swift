import CryptoKit
import Foundation
import UserNotifications

/// Prepares a relay push before the system shows it. The notification extension runs this on
/// every push with `mutable-content`; it never touches other notifications.
///
/// - A sealed push (from a relay the user runs) is opened with the webhook's key from the shared
///   Keychain. Its title and body replace the stand-in text relay.girafana.app sent. The push
///   arrives passive and silent; only once it opens does it get its sound and urgency, up to the
///   level the push asks for and never past what the sealed text allows. Text that doesn't open
///   is not shown, and the push stays quiet.
/// - Every relay push gets the server's name as its subtitle. relay.girafana.app doesn't know
///   the names, so they stay on the user's devices.
/// - What the push showed is noted for the background alert check, so the alert isn't announced
///   again after the user clears the notification.
enum RelayPushContent {
    /// The text a relay the user runs sealed. Mirrors `seal.Message` in girafana-relay.
    struct Message: Decodable, Equatable, Sendable {
        let v: Int
        /// Unix seconds, when the user's relay sealed it.
        let t: Int64
        let status: String
        let title: String
        let body: String?
        let critical: Bool?
        let count: Int
        let alerts: [String]?
    }

    enum OpenError: Error, Equatable {
        case badKey
        case doesNotOpen
    }

    enum Outcome: Equatable {
        /// Not a relay push.
        case notRelay
        /// A relay push with readable text.
        case plain
        /// A sealed push that opened.
        case opened
        /// A sealed push this device has no key for. Its stand-in text stays.
        case noKey
        /// A sealed push that didn't open, or is too old to trust. Its text is not shown.
        case unverified
    }

    static let keyPrefix = "gfk_"
    static let ingressPrefix = "gfi_"
    /// A sealed push older than this is treated as a replay of an old alert.
    static let maxAge: TimeInterval = 24 * 3600
    /// The user's relay may run a little ahead of this device's clock.
    static let maxClockSkew: TimeInterval = 10 * 60
    /// From this age on, the notification says when the alert was sent.
    static let lateAfter: TimeInterval = 10 * 60

    // MARK: Keys and sealing

    /// A new random seal key, in the form the relay reads: gfk_ and 43 base64url characters.
    static func makeKey() -> String {
        let key = SymmetricKey(size: .bits256)
        let raw = key.withUnsafeBytes { Data($0) }
        return keyPrefix + base64URL(raw)
    }

    /// Opens sealed text with a gfk_ key. Fails when the text was changed or sealed with
    /// another key: AES-GCM checks both.
    static func open(_ sealed: String, key: String) throws -> Message {
        let encryptionKey = try subkey(key, label: "girafana seal v1 encrypt")
        guard let data = Data(base64Encoded: sealed),
              let box = try? AES.GCM.SealedBox(combined: data),
              let plain = try? AES.GCM.open(box, using: encryptionKey, authenticating: Data(aad.utf8)),
              let message = try? JSONDecoder().decode(Message.self, from: plain)
        else {
            throw OpenError.doesNotOpen
        }
        return message
    }

    /// What Alertmanager or Grafana sends to the user's relay (Authorization: Bearer), derived
    /// from the seal key as the relay derives it, so neither needs another setting.
    static func ingressToken(forKey key: String) throws -> String {
        let token = try subkey(key, label: "girafana seal v1 ingress")
        return ingressPrefix + base64URL(token.withUnsafeBytes { Data($0) })
    }

    /// The format's label, bound into every seal so the text can't be taken for anything else.
    static let aad = "girafana-sealed-v1"

    /// Derives a separate key for each use, as the relay does, so the encryption key never
    /// doubles as a MAC key.
    static func subkey(_ key: String, label: String) throws -> SymmetricKey {
        guard key.hasPrefix(keyPrefix), let raw = dataFromBase64URL(String(key.dropFirst(keyPrefix.count))), raw.count == 32 else {
            throw OpenError.badKey
        }
        let mac = HMAC<SHA256>.authenticationCode(for: Data(label.utf8), using: SymmetricKey(data: raw))
        return SymmetricKey(data: Data(mac))
    }

    // MARK: Preparing a notification

    @discardableResult
    static func prepare(
        _ content: UNMutableNotificationContent,
        store: CredentialStore = .shared,
        now: Date = Date()
    ) -> Outcome {
        let userInfo = content.userInfo
        guard let info = userInfo["girafana"] as? [String: Any],
              let status = info["status"] as? String
        else {
            return .notRelay
        }
        let serverID = (userInfo["serverID"] as? String).flatMap(UUID.init(uuidString:))
        if let serverID, content.subtitle.isEmpty {
            if let server = store.loadServers().first(where: { $0.id == serverID }) {
                content.subtitle = server.displayName
            } else if let channel = store.loadRelayWebhook(for: serverID)?.channelName {
                // A message channel's push carries the channel's id where a server's id would be.
                content.subtitle = channel
            }
        }
        if isMessage(userInfo) {
            // A plain message to a channel names no alerts, so the background check has nothing
            // to skip because of it.
            return .plain
        }

        // When the push was sent, not when it arrived: a push that waited at Apple while the
        // device was offline mustn't hide a newer firing of the same alert.
        var shown = (status: status, names: info["alerts"] as? [String] ?? [], sent: sentAt(info) ?? now)
        var outcome = Outcome.plain
        if let sealed = info["sealed"] as? String {
            guard let serverID, let key = store.loadRelayWebhook(for: serverID)?.sealKey else {
                keepQuiet(content)
                return .noKey
            }
            guard let message = try? open(sealed, key: key), message.v == 1, isFresh(message, now: now) else {
                showUnverified(content)
                return .unverified
            }
            show(message, in: content, requested: level(info["level"] as? String), now: now)
            shown = (message.status, message.alerts ?? [], Date(timeIntervalSince1970: TimeInterval(message.t)))
            outcome = .opened
        }
        if let serverID {
            store.recordRelayShownPush(RelayShownPush(serverID: serverID.uuidString, status: shown.status, names: shown.names, date: shown.sent))
        }
        return outcome
    }

    /// True for a plain message sent to a message channel, as opposed to an alert.
    static func isMessage(_ userInfo: [AnyHashable: Any]) -> Bool {
        (userInfo["girafana"] as? [String: Any])?["kind"] as? String == "message"
    }

    /// The web page a message asked to open when it's tapped: an http or https URL only.
    static func clickURL(_ userInfo: [AnyHashable: Any]) -> URL? {
        guard isMessage(userInfo),
              let raw = (userInfo["girafana"] as? [String: Any])?["click"] as? String,
              let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              url.host?.isEmpty == false
        else {
            return nil
        }
        return url
    }

    /// The relay's send time (`girafana.t`, Unix seconds), when the push has one.
    static func sentAt(_ info: [String: Any]) -> Date? {
        (info["t"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
    }

    /// The urgency a sealed push asks for (`girafana.level`), which is what this device wants for
    /// that alert. Nil from a relay that doesn't send it.
    private static func level(_ name: String?) -> UNNotificationInterruptionLevel? {
        switch name {
        case "critical": .critical
        case "time-sensitive": .timeSensitive
        case "active": .active
        case "passive": .passive
        default: nil
        }
    }

    private static func isFresh(_ message: Message, now: Date) -> Bool {
        let age = now.timeIntervalSince1970 - TimeInterval(message.t)
        return age >= -maxClockSkew && age <= maxAge
    }

    private static func show(
        _ message: Message,
        in content: UNMutableNotificationContent,
        requested: UNNotificationInterruptionLevel?,
        now: Date
    ) {
        content.title = message.title
        var body = message.body ?? ""
        let sentAt = Date(timeIntervalSince1970: TimeInterval(message.t))
        if now.timeIntervalSince(sentAt) >= lateAfter {
            // Pushes wait at Apple while the device is offline. Say when this one was sent, so
            // an old alert isn't taken for a new one.
            let time = sentAt.formatted(date: Calendar.current.isDate(sentAt, inSameDayAs: now) ? .omitted : .abbreviated, time: .shortened)
            body += (body.isEmpty ? "" : "\n") + "Sent \(time)"
        }
        content.body = body

        // relay.girafana.app can't read the sealed text, so it sends the push quietly with the
        // level this device wants. Raise it to that level, never past what the sealed text allows.
        let allowed: UNNotificationInterruptionLevel
        if message.status == "resolved" {
            allowed = .passive
        } else if message.critical == true {
            allowed = .critical
        } else {
            allowed = .timeSensitive
        }
        // An older relay sent the level in the push itself.
        let wanted = requested ?? content.interruptionLevel
        let level = wanted.rawValue > allowed.rawValue ? allowed : wanted
        content.interruptionLevel = level
        switch level {
        case .critical:
            content.sound = .defaultCriticalSound(withAudioVolume: 1)
        case .passive:
            content.sound = nil
        default:
            content.sound = .default
        }
    }

    private static func showUnverified(_ content: UNMutableNotificationContent) {
        content.title = "Unverified Alert"
        content.body = "This alert couldn't be verified, so its text isn't shown. Open Girafana to check your alerts."
        keepQuiet(content)
    }

    /// A sealed push that didn't open never interrupts, whatever the push asked for.
    private static func keepQuiet(_ content: UNMutableNotificationContent) {
        content.interruptionLevel = .passive
        content.sound = nil
    }

    // MARK: Base64url

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func dataFromBase64URL(_ string: String) -> Data? {
        var base64 = string
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while base64.count % 4 != 0 { base64 += "=" }
        return Data(base64Encoded: base64)
    }
}
