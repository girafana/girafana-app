import XCTest
@testable import Girafana

final class PushRelayTests: XCTestCase {
    override func tearDown() {
        StubRelayURLProtocol.reset()
        super.tearDown()
    }

    func testRelayStorageIsPerServerAndRemovedWithTheServer() {
        let suiteName = "app.girafana.tests.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        let store = CredentialStore(service: suiteName, suiteName: suiteName, useKeychain: false)

        let prod = ServerProfile(name: "Production", baseURL: "https://prod.example.com")
        let lab = ServerProfile(name: "Homelab", baseURL: "https://lab.example.com")
        store.upsertServer(prod, token: "a", makeActive: true)
        store.upsertServer(lab, token: "b")

        let prodHook = PushRelayWebhook(url: "https://relay.test/v1/webhook/gfr_prod", joinToken: "gfj_prod", hookID: "h1")
        store.saveRelayWebhook(prodHook, for: prod.id)
        store.saveRelayWebhook(PushRelayWebhook(url: "https://relay.test/v1/webhook/gfr_lab", joinToken: "gfj_lab", hookID: "h2"), for: lab.id)
        XCTAssertEqual(store.loadRelayWebhook(for: prod.id), prodHook)

        store.removeServer(id: lab.id)
        XCTAssertNil(store.loadRelayWebhook(for: lab.id))
        XCTAssertNotNil(store.loadRelayWebhook(for: prod.id))

        let device = PushRelayDevice(relayURL: "https://relay.test", deviceID: "dev1", secret: "s3cret")
        store.saveRelayDevice(device)
        XCTAssertEqual(store.loadRelayDevice(), device)
        store.deleteRelayDevice()
        XCTAssertNil(store.loadRelayDevice())

        var state = PushRelayState()
        state.criticalAlerts = true
        state.deliveringServerIDs = [prod.id]
        state.lastSentToken = "abcd"
        store.savePushRelayState(state)
        XCTAssertEqual(store.loadPushRelayState(), state)

        store.clearAll()
        XCTAssertNil(store.loadRelayWebhook(for: prod.id))
        XCTAssertEqual(store.loadPushRelayState(), PushRelayState())
    }

    func testClientRequestsAndResponses() async throws {
        let client = PushRelayClient(baseURL: URL(string: "https://relay.test")!, session: StubRelayURLProtocol.session)
        let device = PushRelayDevice(relayURL: "https://relay.test", deviceID: "dev1", secret: "s3cret")

        StubRelayURLProtocol.respond("POST /v1/devices", 201, #"{"deviceId":"dev1","deviceSecret":"s3cret"}"#)
        let registration = try await client.register(token: "abcd", environment: "development", platform: "ios")
        XCTAssertEqual(registration.deviceId, "dev1")
        let registerRequest = try XCTUnwrap(StubRelayURLProtocol.requests.last)
        XCTAssertNil(registerRequest.authorization)
        XCTAssertEqual(registerRequest.json["token"] as? String, "abcd")
        XCTAssertEqual(registerRequest.json["environment"] as? String, "development")

        StubRelayURLProtocol.respond(
            "POST /v1/devices/dev1/subscriptions", 201,
            #"{"hookId":"h1","ref":"S","label":"Prod","critical":false,"resolved":true,"devices":1,"webhookURL":"https://relay.test/v1/webhook/gfr_x","joinToken":"gfj_x"}"#
        )
        let created = try await client.subscribe(device, webhook: nil, ref: "S", label: "Prod", critical: false, resolved: true)
        XCTAssertEqual(created.webhookURL, "https://relay.test/v1/webhook/gfr_x")
        XCTAssertEqual(created.joinToken, "gfj_x")
        XCTAssertNil(try XCTUnwrap(StubRelayURLProtocol.requests.last).json["joinToken"])

        StubRelayURLProtocol.respond(
            "POST /v1/devices/dev1/subscriptions", 200,
            #"{"hookId":"h1","ref":"S","label":"Prod","critical":false,"resolved":true,"lastAlertAt":"2026-12-03T20:43:49Z","devices":2}"#
        )
        let webhook = PushRelayWebhook(url: "https://relay.test/v1/webhook/gfr_x", joinToken: "gfj_x", hookID: "h1", sealed: true)
        let subscription = try await client.subscribe(
            device, webhook: webhook, ref: "S", label: "Prod", critical: false, resolved: true
        )
        XCTAssertEqual(subscription.hookId, "h1")
        XCTAssertEqual(subscription.devices, 2)
        XCTAssertNil(subscription.joinToken)
        XCTAssertEqual(subscription.lastAlertAt, Date(timeIntervalSince1970: 1_796_330_629))
        let subscribeRequest = try XCTUnwrap(StubRelayURLProtocol.requests.last)
        XCTAssertEqual(subscribeRequest.authorization, "Bearer s3cret")
        XCTAssertEqual(subscribeRequest.json["joinToken"] as? String, "gfj_x")
        // With these the relay can bring the webhook back under the same URL if it lost it.
        XCTAssertEqual(subscribeRequest.json["webhookToken"] as? String, "gfr_x")
        XCTAssertEqual(subscribeRequest.json["sealed"] as? Bool, true)
        XCTAssertNil(subscribeRequest.json["ownRelay"])
        XCTAssertEqual(subscribeRequest.json["resolved"] as? Bool, true)

        // Choosing Your Own Relay is not a lock yet: the relay applies it only to a restored
        // webhook, so direct alerts keep working until the user's relay sends one.
        StubRelayURLProtocol.respond(
            "POST /v1/devices/dev1/subscriptions", 200,
            #"{"hookId":"h1","ref":"S","critical":false,"resolved":true}"#
        )
        let chosen = PushRelayWebhook(url: "https://relay.test/v1/webhook/gfr_x", joinToken: "gfj_x", hookID: "h1", ownRelay: true)
        _ = try await client.subscribe(device, webhook: chosen, ref: "S", label: "", critical: false, resolved: true)
        let choiceRequest = try XCTUnwrap(StubRelayURLProtocol.requests.last)
        XCTAssertNil(choiceRequest.json["sealed"])
        XCTAssertEqual(choiceRequest.json["ownRelay"] as? Bool, true)

        StubRelayURLProtocol.respond(
            "GET /v1/devices/dev1/subscriptions", 200,
            #"{"subscriptions":[{"hookId":"h1","ref":"S","critical":false,"resolved":true,"devices":2}],"pushReady":false}"#
        )
        let list = try await client.subscriptions(device)
        XCTAssertEqual(list.subscriptions.map(\.hookId), ["h1"])
        XCTAssertFalse(list.pushReady)

        StubRelayURLProtocol.respond("DELETE /v1/devices/dev1/subscriptions/h1", 204, "")
        try await client.unsubscribe(device, hookID: "h1")

        StubRelayURLProtocol.respond("POST /v1/devices/dev1/test", 429, "")
        await assertRelayError(.server(status: 429, message: nil)) {
            try await client.sendTest(device, hookID: nil, critical: false)
        }
        XCTAssertEqual(
            PushRelayClient.RelayError.server(status: 429, message: nil).errorDescription,
            "Too many requests. Wait a few minutes and try again."
        )
        XCTAssertTrue(PushRelayClient.RelayError.server(status: 409, message: "x").needsNewPushToken)

        StubRelayURLProtocol.respond("GET /v1/devices/dev1/subscriptions", 401, #"{"error":"unknown device or wrong secret"}"#)
        await assertRelayError(.unauthorized) { _ = try await client.subscriptions(device) }

        StubRelayURLProtocol.respond("POST /v1/devices/dev1/subscriptions", 404, #"{"error":"this webhook no longer exists"}"#)
        await assertRelayError(.notFound) {
            _ = try await client.subscribe(device, webhook: webhook, ref: "S", label: "P", critical: false, resolved: true)
        }

        let cap = "This device already gets Instant Push for 50 servers."
        StubRelayURLProtocol.respond("POST /v1/devices/dev1/subscriptions", 403, #"{"error":"\#(cap)"}"#)
        await assertRelayError(.server(status: 403, message: cap)) {
            _ = try await client.subscribe(device, webhook: nil, ref: "S", label: "P", critical: false, resolved: true)
        }

        StubRelayURLProtocol.respond("POST /v1/devices/dev1/test", 502, #"{"error":"Apple didn't accept the notification (BadTopic)."}"#)
        await assertRelayError(.server(status: 502, message: "Apple didn't accept the notification (BadTopic).")) {
            try await client.sendTest(device, hookID: nil, critical: false)
        }
    }

    func testRelayedAlertsMatchByServerNameAndTime() {
        let server = UUID()
        let pushAt = Date(timeIntervalSince1970: 1_796_330_000)
        let firing = RelayedAlerts.Push(
            userInfo: [
                "aps": ["alert": ["title": "2 Alerts Firing"]],
                "serverID": server.uuidString,
                "girafana": ["hook": "h1", "status": "firing", "count": 2, "alerts": ["DiskFull", "HighCPU"]],
            ],
            date: pushAt
        )
        XCTAssertEqual(firing?.names, ["DiskFull", "HighCPU"])
        XCTAssertNil(RelayedAlerts.Push(userInfo: ["serverID": server.uuidString], date: pushAt), "not a relay push")
        let resolved = RelayedAlerts.Push(
            userInfo: ["serverID": server.uuidString, "girafana": ["hook": "h1", "status": "resolved", "count": 1]],
            date: pushAt
        )

        let relayed = RelayedAlerts(pushes: [firing, resolved].compactMap { $0 })
        let started = pushAt.addingTimeInterval(-60)
        XCTAssertTrue(relayed.showed(alertNamed: "DiskFull", serverID: server, startedAt: started))
        XCTAssertTrue(relayed.showed(alertNamed: "HighCPU", serverID: server, startedAt: nil))
        XCTAssertFalse(relayed.showed(alertNamed: "NodeDown", serverID: server, startedAt: started))
        XCTAssertFalse(relayed.showed(alertNamed: "DiskFull", serverID: UUID(), startedAt: started), "other server")
        XCTAssertFalse(
            relayed.showed(alertNamed: "DiskFull", serverID: server, startedAt: pushAt.addingTimeInterval(3600)),
            "the push was for an earlier time the alert fired"
        )

        XCTAssertTrue(relayed.reportedResolved(serverID: server.uuidString, since: pushAt.addingTimeInterval(-10)))
        XCTAssertFalse(relayed.reportedResolved(serverID: server.uuidString, since: pushAt.addingTimeInterval(10)))
    }

    func testEnableJoinsOnlyAnotherDevicesWebhook() {
        let old = PushRelayWebhook(url: "https://relay.test/v1/webhook/gfr_old", joinToken: "j", hookID: "old")
        var sealedOld = old
        sealedOld.sealed = true
        let other = PushRelayWebhook(url: "https://relay.test/v1/webhook/gfr_other", joinToken: "j", hookID: "other")
        var lostOther = other
        lostOther.lost = true

        // The first sealed alert changed the old record; that's not another device's webhook.
        XCTAssertNil(PushRelayManager.otherDevicesWebhook(sealedOld, replacing: old))
        XCTAssertNil(PushRelayManager.otherDevicesWebhook(old, replacing: old))
        XCTAssertNil(PushRelayManager.otherDevicesWebhook(nil, replacing: old))
        XCTAssertNil(PushRelayManager.otherDevicesWebhook(lostOther, replacing: old))
        XCTAssertEqual(PushRelayManager.otherDevicesWebhook(other, replacing: old), other)
        XCTAssertEqual(PushRelayManager.otherDevicesWebhook(other, replacing: nil), other)
    }

    func testAlertmanagerSnippetCarriesTheURL() {
        let snippet = PushRelayServerView.alertmanagerSnippet(url: "https://relay.test/v1/webhook/gfr_abc")
        XCTAssertTrue(snippet.contains("- url: https://relay.test/v1/webhook/gfr_abc"))
        XCTAssertTrue(snippet.contains("continue: true"))
        XCTAssertTrue(snippet.contains("send_resolved: true"))
        // The default receiver only gets alerts no route matched, so the snippet ends the routes
        // with one back to it; without that, a catch-all girafana route would starve it.
        let routes = snippet.components(separatedBy: "receivers:")[0]
            .split(separator: "\n").filter { $0.contains("- receiver:") }
        XCTAssertEqual(routes.count, 2)
        XCTAssertTrue(routes[0].hasSuffix("- receiver: girafana"))
        XCTAssertTrue(routes[1].contains("- receiver: default"))
    }

    private func assertRelayError(
        _ expected: PushRelayClient.RelayError,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ body: () async throws -> Void
    ) async {
        do {
            try await body()
            XCTFail("expected \(expected)", file: file, line: line)
        } catch let error as PushRelayClient.RelayError {
            XCTAssertEqual(error, expected, file: file, line: line)
        } catch {
            XCTFail("unexpected \(error)", file: file, line: line)
        }
    }
}

private final class StubRelayURLProtocol: URLProtocol {
    struct Captured {
        let method: String
        let path: String
        let authorization: String?
        let json: [String: Any]
    }

    nonisolated(unsafe) static var responses: [String: (Int, String)] = [:]
    nonisolated(unsafe) static var requests: [Captured] = []

    static var session: URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubRelayURLProtocol.self]
        return URLSession(configuration: config)
    }

    static func respond(_ route: String, _ status: Int, _ body: String) {
        responses[route] = (status, body)
    }

    static func reset() {
        responses = [:]
        requests = []
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let method = request.httpMethod ?? "GET"
        let path = request.url?.path ?? ""
        let body = Self.readBody(request)
        let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
        Self.requests.append(Captured(
            method: method,
            path: path,
            authorization: request.value(forHTTPHeaderField: "Authorization"),
            json: json
        ))
        let (status, responseBody) = Self.responses["\(method) \(path)"] ?? (404, "")
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(responseBody.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func readBody(_ request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return data
    }
}
