import Network
import XCTest
@testable import Girafana

/// The TV's side of signing in with an iPhone, over a real connection: what it does with the
/// hellos that come to the code on its screen.
final class TVPhoneSignInTests: XCTestCase {
    @MainActor
    func testAHandoverThatStopsBeforeTheRevealLeavesNoNewCode() async throws {
        let (signIn, invite, port) = try await listening()
        defer { signIn.close() }

        // Someone says hello, gets the TV's nonce, and goes away instead of revealing theirs: they
        // could tell the two codes wouldn't match.
        let connection = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
        connection.start(queue: .global())
        _ = try await hello(TVPairing.PhoneHandover(invite: invite), on: connection)
        connection.cancel()

        try await waitUntil { signIn.status != .waiting }
        XCTAssertEqual(signIn.status, .interrupted(TVPhoneSignIn.interruptedMessage))
        XCTAssertNil(signIn.invite, "no new code to try again with")
        XCTAssertNil(signIn.qrImage)

        // Nor does the renewal every few minutes bring one back, a listener failure that comes in
        // late, or the form appearing again.
        signIn.renewCode()
        XCTAssertNil(signIn.invite)
        signIn.listenerFailed()
        signIn.renewCode()
        XCTAssertNil(signIn.invite)
        XCTAssertEqual(signIn.status, .interrupted(TVPhoneSignIn.interruptedMessage))
        signIn.close()
        signIn.start()
        XCTAssertNil(signIn.invite)

        // Only someone at the TV does.
        signIn.startOver()
        XCTAssertEqual(signIn.status, .waiting)
        XCTAssertNotEqual(try XCTUnwrap(signIn.invite), invite)
    }

    @MainActor
    func testASecondHelloOnTheSameCodeIsTurnedAway() async throws {
        let (signIn, invite, port) = try await listening()
        defer { signIn.close() }

        // Two connect while the code is up.
        let first = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
        let second = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
        first.start(queue: .global())
        second.start(queue: .global())
        defer {
            first.cancel()
            second.cancel()
        }
        try await waitUntil { signIn.waitingConnections == 2 }

        // The first to say hello settles the code with the TV, and both show the same one.
        var phone = try TVPairing.PhoneHandover(invite: invite)
        let nonce = try await hello(phone, on: first)
        let reveal = try phone.reveal(answering: nonce)
        try await TVPairingWire.withTimeout(5, cancelling: first) {
            try await TVPairingWire.send(reveal, on: first)
        }
        try await waitUntil { signIn.approval != nil }
        let code = try XCTUnwrap(phone.code)
        XCTAssertEqual(signIn.approval?.code, code)

        // A hello on the very same code gets no answer: the TV closes that connection. It still
        // shows the first one's code.
        do {
            _ = try await hello(TVPairing.PhoneHandover(invite: invite), on: second)
            XCTFail("a second hello on the same code was answered")
        } catch TVPairingWire.WireError.timedOut {
            XCTFail("the TV left the second connection open instead of closing it")
        } catch {}
        XCTAssertEqual(signIn.approval?.code, code)
    }

    @MainActor
    func testClosingTheFormDuringAHandoverKeepsTheCodeAway() async throws {
        let (signIn, invite, port) = try await listening()
        defer { signIn.close() }

        let connection = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
        connection.start(queue: .global())
        defer { connection.cancel() }
        _ = try await hello(TVPairing.PhoneHandover(invite: invite), on: connection)
        XCTAssertTrue(signIn.isBusy)

        // The form goes away mid-handover and comes back: that handover didn't sign in.
        signIn.close()
        signIn.start()
        XCTAssertNil(signIn.invite)
        XCTAssertEqual(signIn.status, .interrupted(TVPhoneSignIn.interruptedMessage))

        signIn.startOver()
        XCTAssertNotNil(signIn.invite)
    }

    // MARK: - Helpers

    /// A TV showing a code, and where to reach it.
    @MainActor
    private func listening() async throws -> (TVPhoneSignIn, TVPairing.Invite, NWEndpoint.Port) {
        let signIn = TVPhoneSignIn(
            requestedServerIDs: [],
            advertises: false,
            plan: { _ in [] },
            apply: { _ in [] },
            onSignedIn: {}
        )
        signIn.start()
        let invite = try XCTUnwrap(signIn.invite)
        try await waitUntil { signIn.port != nil }
        return (signIn, invite, try XCTUnwrap(signIn.port))
    }

    /// Says `phone`'s hello on `connection` and returns the TV's answer.
    @MainActor
    private func hello(_ phone: TVPairing.PhoneHandover, on connection: NWConnection) async throws -> Data {
        let hello = phone.hello
        return try await TVPairingWire.withTimeout(5, cancelling: connection) {
            try await TVPairingWire.send(hello, on: connection)
            return try await TVPairingWire.receive(on: connection)
        }
    }

    @MainActor
    private func waitUntil(seconds: Double = 5, _ condition: @MainActor () -> Bool) async throws {
        let deadline = Date.now.addingTimeInterval(seconds)
        while !condition() {
            guard Date.now < deadline else {
                XCTFail("timed out waiting")
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}
