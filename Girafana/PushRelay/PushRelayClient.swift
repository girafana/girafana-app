import Foundation

/// Talks to the Girafana push relay (github: girafana-relay). The relay turns Alertmanager and
/// Grafana webhooks into push notifications for this device.
struct PushRelayClient: Sendable {
    let baseURL: URL
    var session: URLSession = .shared

    struct Registration: Decodable, Sendable {
        let deviceId: String
        let deviceSecret: String
    }

    struct Subscription: Decodable, Sendable, Equatable {
        let hookId: String
        let ref: String?
        let label: String?
        let critical: Bool
        let resolved: Bool
        let lastAlertAt: Date?
        let devices: Int?
        /// True once a relay the user runs has sent sealed alerts; the webhook then takes only those.
        let sealed: Bool?
        /// Only when the webhook was just made: the relay keeps neither.
        let webhookURL: String?
        let joinToken: String?
    }

    struct SubscriptionList: Decodable, Sendable {
        let subscriptions: [Subscription]
        /// False after Apple rejected this device's push token; sending it again fixes that.
        let pushReady: Bool
    }

    enum RelayError: LocalizedError, Equatable {
        /// The relay does not know this device (any more), or the secret is wrong.
        case unauthorized
        /// The webhook (or device) is gone.
        case notFound
        /// Any other refusal. `message` is the relay's own sentence, written to be shown as is.
        case server(status: Int, message: String?)
        case unreachable(String)
        case invalidResponse

        var errorDescription: String? {
            switch self {
            case .unauthorized:
                return "This device is no longer registered for Instant Push. Try again to register it."
            case .notFound:
                return "This webhook no longer exists. Turn Instant Push off and on again to get a new URL."
            case .server(429, nil):
                return "Too many requests. Wait a few minutes and try again."
            case .server(_, let message):
                return message ?? "Instant Push couldn't complete the request. Try again later."
            case .unreachable(let reason):
                return "Can't connect to Instant Push: \(reason)"
            case .invalidResponse:
                return "Instant Push sent an unexpected response. Make sure Girafana is up to date."
            }
        }

        /// The relay has no working push token for this device; sending the token again fixes it.
        var needsNewPushToken: Bool {
            if case .server(let status, _) = self { return status == 409 || status == 410 }
            return false
        }
    }

    // MARK: Devices

    func register(token: String, environment: String, platform: String) async throws -> Registration {
        try await send(
            "POST", "/v1/devices",
            body: ["token": token, "environment": environment, "platform": platform]
        )
    }

    func updateDevice(_ device: PushRelayDevice, token: String, environment: String) async throws {
        let _: Empty = try await send(
            "PUT", "/v1/devices/\(device.deviceID)", secret: device.secret,
            body: ["token": token, "environment": environment]
        )
    }

    func deleteDevice(_ device: PushRelayDevice) async throws {
        let _: Empty = try await send("DELETE", "/v1/devices/\(device.deviceID)", secret: device.secret)
    }

    // MARK: Subscriptions

    func subscriptions(_ device: PushRelayDevice) async throws -> SubscriptionList {
        try await send("GET", "/v1/devices/\(device.deviceID)/subscriptions", secret: device.secret)
    }

    /// Joins `webhook`, or makes a new webhook when it is nil; a new one comes back with its URL
    /// and join token. Calling it again updates this device's settings. A webhook the relay lost
    /// (when it lost its data) comes back under the same URL, from the tokens sent here.
    func subscribe(
        _ device: PushRelayDevice,
        webhook: PushRelayWebhook?,
        ref: String,
        label: String,
        critical: Bool,
        resolved: Bool
    ) async throws -> Subscription {
        var body: [String: Any] = ["ref": ref, "label": label, "critical": critical, "resolved": resolved]
        if let webhook {
            body["joinToken"] = webhook.joinToken
            if let token = webhook.token { body["webhookToken"] = token }
            // A lock this device saw the relay report locks the webhook again, also on a join:
            // another device with an older copy may have restored it open. The user's choice of
            // their own relay locks only a restored webhook; an existing one waits for the first
            // sealed alert, so direct alerts keep working until the user's relay does.
            if webhook.sealed == true { body["sealed"] = true }
            if webhook.ownRelay == true { body["ownRelay"] = true }
        }
        return try await send(
            "POST", "/v1/devices/\(device.deviceID)/subscriptions", secret: device.secret, body: body
        )
    }

    func unsubscribe(_ device: PushRelayDevice, hookID: String) async throws {
        let _: Empty = try await send(
            "DELETE", "/v1/devices/\(device.deviceID)/subscriptions/\(hookID)", secret: device.secret
        )
    }

    func sendTest(_ device: PushRelayDevice, hookID: String?, critical: Bool) async throws {
        var body: [String: Any] = ["critical": critical]
        if let hookID { body["hookId"] = hookID }
        let _: Empty = try await send("POST", "/v1/devices/\(device.deviceID)/test", secret: device.secret, body: body)
    }

    // MARK: Transport

    private struct Empty: Decodable {}

    private func send<T: Decodable>(
        _ method: String,
        _ path: String,
        secret: String? = nil,
        body: [String: Any]? = nil
    ) async throws -> T {
        var request = URLRequest(url: baseURL.appending(path: path))
        request.httpMethod = method
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let secret {
            request.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization")
        }
        if let body {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw RelayError.unreachable(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else { throw RelayError.invalidResponse }

        switch http.statusCode {
        case 200..<300:
            if T.self == Empty.self || data.isEmpty {
                if let empty = Empty() as? T { return empty }
            }
            do {
                return try Self.decoder.decode(T.self, from: data)
            } catch {
                throw RelayError.invalidResponse
            }
        case 401:
            throw RelayError.unauthorized
        case 404:
            throw RelayError.notFound
        case 400, 413:
            // A request Girafana should never send; the relay's text is for developers.
            throw RelayError.server(status: http.statusCode, message: nil)
        default:
            let message = (try? JSONDecoder().decode([String: String].self, from: data))?["error"]
            throw RelayError.server(status: http.statusCode, message: message)
        }
    }

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}
