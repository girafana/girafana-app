import CryptoKit
import Network
import XCTest
@testable import Girafana

final class TVPairingTests: XCTestCase {
    private let payload: TVPairing.Payload = {
        let profile = ServerProfile(
            name: "Production",
            baseURL: "https://grafana.example.com",
            authMethod: .basicAuth,
            username: "viewer"
        )
        return TVPairing.Payload(servers: [
            TVPairing.Server(
                profile: profile,
                secret: "s3cret",
                customHeaders: [CustomHTTPHeader(name: "CF-Access-Client-Id", value: "abc")]
            ),
        ])
    }()

    func testInviteSurvivesTheQRCodeLink() throws {
        let requested = [UUID(), UUID()]
        let session = TVPairing.Session(requestedServerIDs: requested)
        let url = session.invite.url

        XCTAssertEqual(url.scheme, "girafana")
        XCTAssertEqual(url.host, "tv-pair")
        XCTAssertLessThan(url.absoluteString.count, 200, "a short link keeps the code easy to scan")
        XCTAssertEqual(TVPairing.Invite(url: url), session.invite)
        XCTAssertEqual(TVPairing.Invite(url: url)?.requestedServerIDs, requested)
    }

    func testInviteRejectsOtherLinks() throws {
        let good = TVPairing.Session(requestedServerIDs: []).invite.url.absoluteString
        let bad = [
            good.replacingOccurrences(of: "tv-pair", with: "alerts"),
            good.replacingOccurrences(of: "v=1", with: "v=2"),
            good.replacingOccurrences(of: "girafana://", with: "https://"),
            "girafana://tv-pair?v=1&s=abcdefghijklmnopqrstuv&k=c2hvcnQ",
            "girafana://tv-pair?v=1&s=a%20b%20c%20d%20e%20f%20g%20h%20i&k=" + Data(count: 32).base64URLEncodedString(),
        ]
        for link in bad {
            XCTAssertNil(TVPairing.Invite(url: try XCTUnwrap(URL(string: link))), link)
        }
    }

    /// The TV answers the hello and the iPhone reveals its nonce: both now have the code.
    private func settle(_ phone: inout TVPairing.PhoneHandover, with onTV: inout TVPairing.TVHandover) throws {
        let reveal = try phone.reveal(answering: onTV.nonceMessage)
        _ = try onTV.openReveal(reveal)
    }

    func testOnlyTheTVThatShowedTheCodeOpensTheServers() throws {
        let tv = TVPairing.Session(requestedServerIDs: [])
        var phone = try TVPairing.PhoneHandover(invite: tv.invite)
        var onTV = try tv.openHello(phone.hello)
        try settle(&phone, with: &onTV)

        let servers = try phone.seal(payload)
        XCTAssertNil(String(data: servers, encoding: .utf8)?.range(of: "s3cret"), "the token never travels in the clear")
        XCTAssertEqual(try onTV.openPayload(servers), payload)

        let reply = TVPairing.Reply(results: [.init(id: payload.servers[0].id, name: "Production", error: nil)])
        XCTAssertEqual(try TVPairing.openReply(TVPairing.sealReply(reply, key: onTV.replyKey), key: phone.replyKey), reply)

        let declined = TVPairing.Reply(results: [], declined: true)
        XCTAssertEqual(try TVPairing.openReply(TVPairing.sealReply(declined, key: onTV.replyKey), key: phone.replyKey), declined)
        XCTAssertThrowsError(try TVPairing.openReply(onTV.nonceMessage, key: phone.replyKey), "a nonce is never taken for a reply")

        let otherTV = TVPairing.Session(requestedServerIDs: [])
        XCTAssertThrowsError(try otherTV.openHello(phone.hello))
    }

    func testBothScreensShowTheSameCodeBeforeAnythingSecretIsSent() throws {
        let tv = TVPairing.Session(requestedServerIDs: [])
        var phone = try TVPairing.PhoneHandover(invite: tv.invite)

        XCTAssertNil(String(data: phone.hello, encoding: .utf8)?.range(of: "s3cret"))
        var onTV = try tv.openHello(phone.hello)
        // No code before both nonces are in, and no servers before the code.
        XCTAssertNil(phone.code)
        XCTAssertNil(onTV.code)
        XCTAssertThrowsError(try phone.seal(payload))

        let reveal = try phone.reveal(answering: onTV.nonceMessage)
        let code = try XCTUnwrap(phone.code)
        XCTAssertEqual(try onTV.openReveal(reveal), code)
        XCTAssertEqual(onTV.code, code)
        XCTAssertEqual(code.count, 4)
        XCTAssertTrue(code.allSatisfy(\.isNumber))
    }

    func testSomeoneInTheMiddleCantMakeTheCodesMatch() throws {
        // Their own QR code over the TV's: the iPhone settles a code with them, and they try the
        // real TV. They know the iPhone's code once it's settled…
        let tv = TVPairing.Session(requestedServerIDs: [])
        let fake = TVPairing.Session(requestedServerIDs: [])
        var phone = try TVPairing.PhoneHandover(invite: fake.invite)
        var asTV = try fake.openHello(phone.hello)
        try settle(&phone, with: &asTV)
        let target = try XCTUnwrap(phone.confirmation)
        XCTAssertEqual(asTV.confirmation, target)

        // …but which code a hello gives the TV isn't known until the TV answers it, after the
        // hello has committed them. The very same hello, tried again, gives another code.
        let hello = try TVPairing.PhoneHandover(invite: tv.invite)
        var seen = Set<Data>()
        var shown = Set<String>()
        for _ in 0..<20 {
            var asPhone = hello
            var onTV = try tv.openHello(asPhone.hello)
            try settle(&asPhone, with: &onTV)
            let confirmation = try XCTUnwrap(onTV.confirmation)
            XCTAssertEqual(asPhone.confirmation, confirmation)
            XCTAssertEqual(asPhone.code, onTV.code)
            seen.insert(confirmation)
            shown.insert(try XCTUnwrap(onTV.code))
        }
        XCTAssertEqual(seen.count, 20)
        XCTAssertFalse(seen.contains(target))
        // The four digits on screen change too: 20 the same would be a chance of 1 in 10^76.
        XCTAssertGreaterThan(shown.count, 1)
    }

    func testAnIPhoneMustRevealWhatItsHelloCommittedTo() throws {
        // Revealing another nonce after seeing the TV's would let it steer the code.
        let tv = TVPairing.Session(requestedServerIDs: [])
        var cheat = try TVPairing.PhoneHandover(invite: tv.invite)
        var onTV = try tv.openHello(cheat.hello)
        let reveal = try cheat.reveal(answering: onTV.nonceMessage, revealing: TVPairing.randomNonce())
        XCTAssertThrowsError(try onTV.openReveal(reveal))
        XCTAssertNil(onTV.code)
    }

    func testServersOnlyOpenInTheHandoverTheyWereSealedFor() throws {
        let tv = TVPairing.Session(requestedServerIDs: [])
        var phone = try TVPairing.PhoneHandover(invite: tv.invite)
        var someoneElse = try TVPairing.PhoneHandover(invite: tv.invite)
        var onTV = try tv.openHello(phone.hello)
        var theirs = try tv.openHello(someoneElse.hello)
        try settle(&phone, with: &onTV)
        try settle(&someoneElse, with: &theirs)

        // Another handover's servers, the hello again, or the same servers twice don't open here.
        let servers = try phone.seal(payload)
        XCTAssertEqual(try onTV.openPayload(servers), payload)
        XCTAssertThrowsError(try onTV.openPayload(servers))
        XCTAssertThrowsError(try onTV.openPayload(someoneElse.seal(payload)))
        XCTAssertThrowsError(try onTV.openPayload(phone.hello))
    }

    func testAHelloIsBoundToItsCode() throws {
        let tv = TVPairing.Session(requestedServerIDs: [])
        // The same key under another code's name, as a replay to a newer code would look.
        let lookalike = TVPairing.Invite(sessionID: "another-session-id-123", publicKey: tv.invite.publicKey, requestedServerIDs: [])
        let phone = try TVPairing.PhoneHandover(invite: lookalike)
        XCTAssertThrowsError(try tv.openHello(phone.hello))
        XCTAssertThrowsError(try tv.openHello(Data("not a request".utf8)))
    }

    // MARK: - What the TV does with a request

    private func server(
        _ profile: ServerProfile,
        baseURL: String? = nil,
        headers: [CustomHTTPHeader] = []
    ) -> TVPairing.Server {
        var server = TVPairing.Server(profile: profile, secret: "s3cret", customHeaders: headers)
        if let baseURL { server.baseURL = baseURL }
        return server
    }

    func testAServerTheTVHasGetsOnlyItsSignInDetails() throws {
        let mine = ServerProfile(name: "Production", baseURL: "https://grafana.example.com/", authMethod: .basicAuth, username: "viewer")
        let fresh = ServerProfile(name: "Homelab", baseURL: "http://grafana.lan:3000")
        let steps = try TVPairing.plan(
            TVPairing.Payload(servers: [server(mine, baseURL: "https://grafana.example.com"), server(fresh)]),
            existing: [mine]
        )

        XCTAssertEqual(steps.count, 2)
        XCTAssertEqual(steps[0], .signIn(server(mine, baseURL: "https://grafana.example.com"), existing: mine))
        XCTAssertEqual(steps[1], .add(server(fresh)))
    }

    func testASecretIsNeverUsedForAnotherAddressOrSetup() throws {
        let mine = ServerProfile(name: "Production", baseURL: "https://grafana.example.com", authMethod: .basicAuth, username: "viewer")
        var otherUser = server(mine)
        otherUser.username = "admin"
        var otherTLS = server(mine)
        otherTLS.allowInvalidTLS = true
        var otherMethod = server(mine)
        otherMethod.authMethod = .bearerToken
        let moved = server(mine, baseURL: "https://grafana.example.org")

        for (sent, expected) in [
            (moved, TVPairing.Mismatch.address),
            (otherUser, .settings),
            (otherTLS, .settings),
            (otherMethod, .settings),
        ] {
            let steps = try TVPairing.plan(TVPairing.Payload(servers: [sent]), existing: [mine])
            XCTAssertEqual(steps, [.refuse(sent, expected)])
        }
    }

    func testARequestThisAppWouldNeverSendIsRefusedWhole() {
        let good = server(ServerProfile(name: "Production", baseURL: "https://grafana.example.com"))
        var demo = good
        demo.id = ServerProfile.demoServerID
        let notWeb = server(ServerProfile(baseURL: "file:///etc/passwd"))
        let splitHeader = server(
            ServerProfile(baseURL: "https://grafana.example.com"),
            headers: [CustomHTTPHeader(name: "X-Token", value: "a\r\nHost: evil.example")]
        )
        let badHeaderName = server(
            ServerProfile(baseURL: "https://grafana.example.com"),
            headers: [CustomHTTPHeader(name: "X Token: 1", value: "a")]
        )
        let tooMany = (0...TVPairing.maxServers).map { _ in server(ServerProfile(baseURL: "https://grafana.example.com")) }

        for servers in [[], [good, good], [demo], [notWeb], [splitHeader], [badHeaderName], tooMany] {
            XCTAssertThrowsError(try TVPairing.plan(TVPairing.Payload(servers: servers), existing: []))
        }
        XCTAssertNoThrow(try TVPairing.plan(TVPairing.Payload(servers: [good]), existing: []))
    }

    func testTheTVShowsAnAddressWithoutWhatShouldStayPrivate() {
        let sent = server(ServerProfile(baseURL: "https://viewer:hunter2@grafana.example.com:3000/grafana?token=abc#x"))
        XCTAssertEqual(TVPairing.displayAddress(of: sent), "https://grafana.example.com:3000/grafana")
    }

    func testABearerTokenThatCouldSplitARequestIsRefused() {
        var sent = server(ServerProfile(baseURL: "https://grafana.example.com"))
        sent.secret = "glsa_abc\r\nX-Evil: 1"
        XCTAssertThrowsError(try TVPairing.plan(TVPairing.Payload(servers: [sent]), existing: []))
    }

    func testMessagesCrossAConnectionWhole() async throws {
        let listener = try NWListener(using: .tcp, on: .any)
        let received = expectation(description: "the listener read one whole message")
        let big = Data((0..<100_000).map { UInt8($0 % 251) })
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            Task {
                do {
                    let message = try await TVPairingWire.receive(on: connection)
                    XCTAssertEqual(message, big)
                    try await TVPairingWire.send(Data("ok".utf8), on: connection)
                } catch {
                    XCTFail("listener side: \(error)")
                }
                received.fulfill()
            }
        }
        let ready = expectation(description: "listening")
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.fulfill() }
        }
        listener.start(queue: .global())
        defer { listener.cancel() }
        await fulfillment(of: [ready], timeout: 5)

        let port = try XCTUnwrap(listener.port)
        let connection = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
        connection.start(queue: .global())
        defer { connection.cancel() }
        let answer = try await TVPairingWire.withTimeout(10, cancelling: connection) {
            try await TVPairingWire.send(big, on: connection)
            return try await TVPairingWire.receive(on: connection)
        }
        XCTAssertEqual(answer, Data("ok".utf8))
        await fulfillment(of: [received], timeout: 5)
    }
}
