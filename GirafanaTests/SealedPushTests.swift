import CryptoKit
import UserNotifications
import XCTest
@testable import Girafana

final class SealedPushTests: XCTestCase {
    /// The same vector as TestVectorForTheApp in girafana-relay/internal/seal; change both together.
    static let vectorKey = "gfk_AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8"
    static let vectorSealed = "AAECAwQFBgcICQoLSjqrr06OPJ8YakF8kUZAdly0FgHHhy51Rdg9OITSow9qdrbm32p+xEJWocKIWTZ2Yru+IjLvXI5OZJsdC8QfplfcDKK5WKWAe1B1Ry74XPK8OAfiLHBvLoTwF8hEzvutdcmbJVB0BCF69ZsYOsTk7DqqekoC8zEXUO0CIBUHu4E12w38YZHe/6gwz3vwCBPDDAkFL7lTs3Y8zA30NC1NDTRHn0M6pKt9D1R8VGBLF08="
    static let vectorSentAt = Date(timeIntervalSince1970: 1_764_800_000)

    private var suiteName = ""
    private var store: CredentialStore!
    private var server: ServerProfile!

    override func setUp() {
        super.setUp()
        suiteName = "app.girafana.tests.\(UUID().uuidString)"
        store = CredentialStore(service: suiteName, suiteName: suiteName, useKeychain: false)
        server = ServerProfile(name: "Homelab", baseURL: "https://lab.example.com")
        store.upsertServer(server, token: "t", makeActive: true)
        store.saveRelayWebhook(
            PushRelayWebhook(url: "https://relay.test/v1/webhook/gfr_abc", joinToken: "gfj_abc", hookID: "h1", sealKey: Self.vectorKey),
            for: server.id
        )
    }

    override func tearDown() {
        UserDefaults.standard.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    func testOpensRelayVector() throws {
        let message = try RelayPushContent.open(Self.vectorSealed, key: Self.vectorKey)
        XCTAssertEqual(message.title, "Critical Alert: DiskFull")
        XCTAssertEqual(message.body, "Disk / on db-1 is 97% full.")
        XCTAssertEqual(message.critical, true)
        XCTAssertEqual(message.alerts, ["DiskFull"])
        XCTAssertEqual(message.t, 1_764_800_000)
    }

    func testChangedOrForeignTextDoesNotOpen() throws {
        var data = try XCTUnwrap(Data(base64Encoded: Self.vectorSealed))
        data[data.count - 20] ^= 1
        XCTAssertThrowsError(try RelayPushContent.open(data.base64EncodedString(), key: Self.vectorKey))
        XCTAssertThrowsError(try RelayPushContent.open(Self.vectorSealed, key: RelayPushContent.makeKey()))
        XCTAssertThrowsError(try RelayPushContent.open(Self.vectorSealed, key: "gfr_notakey"))
    }

    func testNewKeysHaveTheRelayFormat() throws {
        let key = RelayPushContent.makeKey()
        XCTAssertTrue(key.hasPrefix("gfk_"))
        XCTAssertEqual(key.count, 4 + 43)
        XCTAssertNotEqual(key, RelayPushContent.makeKey())
        let sealed = try seal(#"{"v":1,"t":1,"status":"firing","title":"T","count":1}"#, key: key)
        XCTAssertEqual(try RelayPushContent.open(sealed, key: key).title, "T")
    }

    func testSealedPushOpensAndIsNeverLouderThanItsText() throws {
        // relay.girafana.app made it a Critical Alert, but the sealed text says it isn't critical.
        let sealed = try seal(#"{"v":1,"t":1764800000,"status":"firing","title":"Alert Firing: HighCPU","body":"CPU at 95% on web-1.","count":1,"alerts":["HighCPU"]}"#)
        let content = push(sealed: sealed, title: "Critical Alert", level: .critical)

        XCTAssertEqual(RelayPushContent.prepare(content, store: store, now: Self.vectorSentAt.addingTimeInterval(30)), .opened)
        XCTAssertEqual(content.title, "Alert Firing: HighCPU")
        XCTAssertEqual(content.body, "CPU at 95% on web-1.")
        XCTAssertEqual(content.subtitle, "Homelab")
        XCTAssertEqual(content.interruptionLevel, .timeSensitive)

        let shown = store.loadRelayShownPushes()
        XCTAssertEqual(shown.count, 1)
        XCTAssertEqual(shown.first?.names, ["HighCPU"])
        XCTAssertEqual(shown.first?.serverID, server.id.uuidString)
    }

    func testCriticalSealedPushStaysCritical() throws {
        let content = push(sealed: Self.vectorSealed, title: "Critical Alert", level: .critical)
        XCTAssertEqual(RelayPushContent.prepare(content, store: store, now: Self.vectorSentAt), .opened)
        XCTAssertEqual(content.interruptionLevel, .critical)
        XCTAssertEqual(content.title, "Critical Alert: DiskFull")
    }

    func testLatePushSaysWhenItWasSent() {
        let content = push(sealed: Self.vectorSealed, title: "Critical Alert", level: .critical)
        XCTAssertEqual(RelayPushContent.prepare(content, store: store, now: Self.vectorSentAt.addingTimeInterval(3600)), .opened)
        XCTAssertTrue(content.body.hasPrefix("Disk / on db-1 is 97% full.\nSent "), content.body)
    }

    func testQuietSealedPushGetsItsLevelOnlyOnceOpened() throws {
        // relay.girafana.app sends sealed pushes passive and silent, with the level this device
        // wants as a hint.
        let critical = push(sealed: Self.vectorSealed, title: "Critical Alert", level: .passive, hint: "critical")
        XCTAssertEqual(RelayPushContent.prepare(critical, store: store, now: Self.vectorSentAt), .opened)
        XCTAssertEqual(critical.interruptionLevel, .critical)
        XCTAssertNotNil(critical.sound)

        // This device didn't allow Critical Alerts, so it asked for less than the text allows.
        let timeSensitive = push(sealed: Self.vectorSealed, title: "Critical Alert", level: .passive, hint: "time-sensitive")
        XCTAssertEqual(RelayPushContent.prepare(timeSensitive, store: store, now: Self.vectorSentAt), .opened)
        XCTAssertEqual(timeSensitive.interruptionLevel, .timeSensitive)
        XCTAssertEqual(timeSensitive.sound, .default)

        // The hint asks for more than the sealed text allows.
        let sealed = try seal(#"{"v":1,"t":1764800000,"status":"firing","title":"Alert Firing: HighCPU","count":1}"#)
        let capped = push(sealed: sealed, title: "Critical Alert", level: .passive, hint: "critical")
        XCTAssertEqual(RelayPushContent.prepare(capped, store: store, now: Self.vectorSentAt), .opened)
        XCTAssertEqual(capped.interruptionLevel, .timeSensitive)

        let resolved = try seal(#"{"v":1,"t":1764800000,"status":"resolved","title":"Alert Resolved: HighCPU","count":1}"#)
        let quiet = push(sealed: resolved, title: "Alert Resolved", level: .passive, hint: "passive")
        XCTAssertEqual(RelayPushContent.prepare(quiet, store: store, now: Self.vectorSentAt), .opened)
        XCTAssertEqual(quiet.interruptionLevel, .passive)
        XCTAssertNil(quiet.sound)
    }

    func testOldOrForeignSealedTextIsNotShown() throws {
        // A replay of a day-old alert, from a relay that still set the level in the push.
        let old = push(sealed: Self.vectorSealed, title: "Critical Alert", level: .critical)
        old.sound = .defaultCritical
        XCTAssertEqual(RelayPushContent.prepare(old, store: store, now: Self.vectorSentAt.addingTimeInterval(25 * 3600)), .unverified)
        XCTAssertEqual(old.title, "Unverified Alert")
        XCTAssertFalse(old.body.contains("DiskFull"))
        XCTAssertEqual(old.interruptionLevel, .passive, "text that doesn't verify must not interrupt")
        XCTAssertNil(old.sound)

        // Sealed with a key that isn't this server's.
        let foreign = push(sealed: try seal(#"{"v":1,"t":1764800000,"status":"firing","title":"Fake","count":1}"#, key: RelayPushContent.makeKey()), title: "Alert Firing", level: .timeSensitive)
        XCTAssertEqual(RelayPushContent.prepare(foreign, store: store, now: Self.vectorSentAt), .unverified)
        XCTAssertNotEqual(foreign.title, "Fake")
        XCTAssertTrue(store.loadRelayShownPushes().isEmpty)
    }

    func testSealedPushWithoutKeyKeepsItsStandInText() {
        var webhook = store.loadRelayWebhook(for: server.id)!
        webhook.sealKey = nil
        store.saveRelayWebhook(webhook, for: server.id)
        let content = push(sealed: Self.vectorSealed, title: "Critical Alert", level: .critical)
        XCTAssertEqual(RelayPushContent.prepare(content, store: store, now: Self.vectorSentAt), .noKey)
        XCTAssertEqual(content.title, "Critical Alert")
        XCTAssertEqual(content.interruptionLevel, .passive)
    }

    func testShownPushesCountFromWhenTheyWereSent() throws {
        // Yesterday's push for DiskFull reaches the device only now, after DiskFull fired again.
        let firedAgain = Self.vectorSentAt.addingTimeInterval(20 * 3600)
        let late = push(sealed: Self.vectorSealed, title: "Critical Alert", level: .passive, hint: "critical")
        XCTAssertEqual(RelayPushContent.prepare(late, store: store, now: firedAgain.addingTimeInterval(60)), .opened)
        XCTAssertEqual(store.loadRelayShownPushes().first?.date, Self.vectorSentAt)
        let relayed = RelayedAlerts(pushes: store.loadRelayShownPushes().map(RelayedAlerts.Push.init))
        XCTAssertFalse(relayed.showed(alertNamed: "DiskFull", serverID: server.id, startedAt: firedAgain), "the old push hid the new firing")

        // A plain push carries the relay's send time too.
        let plain = UNMutableNotificationContent()
        plain.userInfo = [
            "girafana": ["hook": "h1", "status": "firing", "count": 1, "alerts": ["HighCPU"], "t": 1_764_800_000],
            "serverID": server.id.uuidString,
        ]
        XCTAssertEqual(RelayPushContent.prepare(plain, store: store, now: firedAgain), .plain)
        XCTAssertEqual(store.loadRelayShownPushes().last?.date, Self.vectorSentAt)
        let inCenter = RelayedAlerts.Push(userInfo: plain.userInfo, date: firedAgain)
        XCTAssertEqual(inCenter?.date, Self.vectorSentAt)
    }

    /// The same vector as TestIngressTokenForTheApp in girafana-relay/internal/seal; change both together.
    func testIngressTokenMatchesRelay() throws {
        XCTAssertEqual(try RelayPushContent.ingressToken(forKey: Self.vectorKey), "gfi_Y4iCyfdpMMKrZg3WdKwdaRx81zCJLyKOCYVRkg-pog0")
        XCTAssertThrowsError(try RelayPushContent.ingressToken(forKey: "gfr_notakey"))
    }

    func testPlainPushGetsServerNameAndIsNoted() {
        let content = UNMutableNotificationContent()
        content.title = "Alert Firing: HighCPU"
        content.userInfo = [
            "girafana": ["hook": "h1", "status": "firing", "count": 1, "alerts": ["HighCPU"]],
            "serverID": server.id.uuidString,
        ]
        XCTAssertEqual(RelayPushContent.prepare(content, store: store, now: Self.vectorSentAt), .plain)
        XCTAssertEqual(content.subtitle, "Homelab")
        XCTAssertEqual(content.title, "Alert Firing: HighCPU")

        let relayed = RelayedAlerts(pushes: store.loadRelayShownPushes().map(RelayedAlerts.Push.init))
        XCTAssertTrue(relayed.showed(alertNamed: "HighCPU", serverID: server.id, startedAt: Self.vectorSentAt.addingTimeInterval(-60)))

        let other = UNMutableNotificationContent()
        other.userInfo = ["aps": ["alert": "hi"]]
        XCTAssertEqual(RelayPushContent.prepare(other, store: store), .notRelay)
    }

    @MainActor
    func testOwnRelayCredentialsComeFromTheWebhook() {
        XCTAssertEqual(store.loadRelayWebhook(for: server.id)?.token, "gfr_abc")
        let snippet = PushRelayServerView.composeSnippet(token: "gfr_abc", key: Self.vectorKey, upstream: PushRelayManager.defaultRelayURL)
        XCTAssertTrue(snippet.contains("      RELAY_FORWARD_TOKEN: gfr_abc\n      RELAY_SEAL_KEY: \(Self.vectorKey)"), snippet)
        XCTAssertFalse(snippet.contains("RELAY_UPSTREAM"))
        let dev = PushRelayServerView.composeSnippet(token: "gfr_abc", key: Self.vectorKey, upstream: URL(string: "http://mac.local:8080")!)
        XCTAssertTrue(dev.hasSuffix("\n      RELAY_UPSTREAM: http://mac.local:8080"), dev)

        let alertmanager = PushRelayServerView.alertmanagerSnippet(url: PushRelayServerView.ownRelayWebhookURL, credentials: "gfi_x")
        XCTAssertTrue(alertmanager.hasSuffix("""
              - url: http://girafana-relay:8080/v1/webhook
                send_resolved: true
                http_config:
                  authorization:
                    credentials: gfi_x
        """), alertmanager)
        XCTAssertFalse(PushRelayServerView.alertmanagerSnippet(url: "https://relay.test/v1/webhook/gfr_abc").contains("http_config"))
    }

    func testWebhookRecordsFromOlderVersionsStillDecode() throws {
        let old = #"{"url":"https://relay.test/v1/webhook/gfr_abc","joinToken":"gfj_abc","hookID":"h1"}"#
        let webhook = try JSONDecoder().decode(PushRelayWebhook.self, from: Data(old.utf8))
        XCTAssertNil(webhook.ownRelay)
        XCTAssertNil(webhook.lost)
        XCTAssertFalse(webhook.sealedOnly)

        var chosen = webhook
        chosen.ownRelay = true
        XCTAssertTrue(chosen.sealedOnly, "a restore must keep a webhook the user moved to their own relay closed to direct alerts")
        let roundTrip = try JSONDecoder().decode(PushRelayWebhook.self, from: JSONEncoder().encode(chosen))
        XCTAssertEqual(roundTrip, chosen)
    }

    // MARK: Helpers

    /// A sealed push as the relay sends it. `hint` is `girafana.level`, which older relays didn't
    /// send: they set `level` in the push itself.
    private func push(
        sealed: String,
        title: String,
        level: UNNotificationInterruptionLevel,
        hint: String? = nil
    ) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = "Open Girafana to see the details."
        content.interruptionLevel = level
        var info: [String: Any] = ["hook": "h1", "status": "firing", "sealed": sealed]
        if let hint { info["level"] = hint }
        content.userInfo = ["girafana": info, "serverID": server.id.uuidString]
        return content
    }

    /// Seals like the relay does (internal/seal), for tests.
    private func seal(_ json: String, key: String = vectorKey) throws -> String {
        let box = try AES.GCM.seal(
            Data(json.utf8),
            using: RelayPushContent.subkey(key, label: "girafana seal v1 encrypt"),
            authenticating: Data(RelayPushContent.aad.utf8)
        )
        return try XCTUnwrap(box.combined).base64EncodedString()
    }
}
