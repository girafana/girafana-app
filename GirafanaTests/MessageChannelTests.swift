import UserNotifications
import XCTest
@testable import Girafana

final class MessageChannelTests: XCTestCase {
    private var suiteName = ""
    private var store: CredentialStore!

    override func setUp() {
        super.setUp()
        suiteName = "app.girafana.tests.\(UUID().uuidString)"
        store = CredentialStore(service: suiteName, suiteName: suiteName, useKeychain: false)
    }

    override func tearDown() {
        UserDefaults.standard.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    private func webhook(_ name: String?, hook: String = UUID().uuidString) -> PushRelayWebhook {
        PushRelayWebhook(url: "https://relay.test/v1/webhook/gfr_\(hook)", joinToken: "gfj_\(hook)", hookID: hook, channelName: name)
    }

    func testChannelsAreTheWebhooksWithAName() {
        let server = ServerProfile(name: "Production", baseURL: "https://prod.example.com")
        store.upsertServer(server, token: "a", makeActive: true)
        store.saveRelayWebhook(webhook(nil), for: server.id)

        let backups = UUID()
        let deploys = UUID()
        store.saveRelayWebhook(webhook("deploys"), for: deploys)
        store.saveRelayWebhook(webhook("Backups"), for: backups)

        let channels = store.loadMessageChannels()
        XCTAssertEqual(channels.map(\.id), [backups, deploys], "channels only, sorted by name")
        XCTAssertEqual(channels.map(\.name), ["Backups", "deploys"])

        store.deleteRelayWebhook(for: backups)
        XCTAssertEqual(store.loadMessageChannels().map(\.id), [deploys])

        store.clearAll()
        XCTAssertTrue(store.loadMessageChannels().isEmpty)
    }

    func testWebhooksSavedBeforeChannelsStillDecode() throws {
        let old = #"{"url":"https://relay.test/v1/webhook/gfr_x","joinToken":"gfj_x","hookID":"h"}"#
        let decoded = try JSONDecoder().decode(PushRelayWebhook.self, from: Data(old.utf8))
        XCTAssertNil(decoded.channelName)

        let named = webhook("Cron")
        XCTAssertEqual(try JSONDecoder().decode(PushRelayWebhook.self, from: JSONEncoder().encode(named)), named)
    }

    func testChannelNamesAreTrimmedAndNeverEmpty() {
        XCTAssertEqual(PushRelayManager.channelName("  Backups \n"), "Backups")
        XCTAssertEqual(PushRelayManager.channelName("   "), "Messages")
        XCTAssertEqual(PushRelayManager.channelName(String(repeating: "a", count: 300)).count, 100)
    }

    private func messagePush(channel: UUID, click: String? = nil) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = "Backup failed"
        content.body = "nightly run stopped"
        var info: [String: Any] = ["hook": "h", "status": "firing", "count": 1, "kind": "message", "priority": 4]
        if let click { info["click"] = click }
        content.userInfo = ["girafana": info, "serverID": channel.uuidString]
        return content
    }

    func testMessagePushShowsTheChannelNameAndRecordsNothing() {
        let channel = UUID()
        store.saveRelayWebhook(webhook("Backups"), for: channel)
        let content = messagePush(channel: channel)

        XCTAssertEqual(RelayPushContent.prepare(content, store: store), .plain)
        XCTAssertEqual(content.subtitle, "Backups")
        XCTAssertEqual(content.title, "Backup failed")
        XCTAssertTrue(store.loadRelayShownPushes().isEmpty, "a message names no alerts for the background check to skip")
    }

    func testOnlyMessagesOpenTheirWebLink() {
        let channel = UUID()
        XCTAssertEqual(
            RelayPushContent.clickURL(messagePush(channel: channel, click: "https://example.com/runs/7").userInfo),
            URL(string: "https://example.com/runs/7")
        )
        XCTAssertNil(RelayPushContent.clickURL(messagePush(channel: channel, click: "girafana://settings").userInfo))
        XCTAssertNil(RelayPushContent.clickURL(messagePush(channel: channel, click: "javascript:alert(1)").userInfo))
        XCTAssertNil(RelayPushContent.clickURL(messagePush(channel: channel).userInfo))

        let alert: [AnyHashable: Any] = ["girafana": ["status": "firing", "click": "https://example.com"]]
        XCTAssertFalse(RelayPushContent.isMessage(alert))
        XCTAssertNil(RelayPushContent.clickURL(alert))
    }

    func testCurlCommandCarriesTheURL() {
        let command = MessageChannelView.curlCommand(url: "https://relay.test/v1/webhook/gfr_abc")
        XCTAssertTrue(command.hasPrefix("curl "))
        XCTAssertTrue(command.hasSuffix("https://relay.test/v1/webhook/gfr_abc"))
    }
}
