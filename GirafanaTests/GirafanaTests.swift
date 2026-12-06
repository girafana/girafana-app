import Security
import StoreKit
import StoreKitTest
import XCTest
@testable import Girafana

final class GirafanaTests: XCTestCase {
    func testUnitFormatterHandlesGrafanaUnitsAndMappings() {
        XCTAssertEqual(UnitFormatter.format(value: 42.34, unit: "percent", decimals: 1).text, "42.3%")
        XCTAssertEqual(UnitFormatter.format(value: 0.256, unit: "percentunit", decimals: 1).text, "25.6%")
        XCTAssertEqual(UnitFormatter.format(value: 1500, unit: "ms", decimals: 1).text, "1.5 s")
        XCTAssertEqual(UnitFormatter.format(value: 0.42, unit: "s", decimals: 0).text, "420 ms")
        XCTAssertEqual(UnitFormatter.format(value: 2_500_000, unit: "decbytes", decimals: 1).text, "2.5 MB")

        let mapping = ValueMapping(
            type: "value",
            options: [
                "0": ValueMappingOption(text: "Down", color: "red"),
                "1": ValueMappingOption(text: "Up", color: "green"),
            ]
        )
        let up = UnitFormatter.format(value: 1, unit: "short", mappings: [mapping])
        XCTAssertEqual(up.text, "Up")
        XCTAssertEqual(up.mappedColor, .green)
    }

    func testThresholdColors() {
        let cfg = ThresholdConfig(mode: "absolute", steps: [
            ThresholdStep(color: "green", value: nil),
            ThresholdStep(color: "yellow", value: 70),
            ThresholdStep(color: "red", value: 85),
        ])
        XCTAssertEqual(UnitFormatter.thresholdColor(for: 40, config: cfg), .green)
        XCTAssertEqual(UnitFormatter.thresholdColor(for: 75, config: cfg), .yellow)
        XCTAssertEqual(UnitFormatter.thresholdColor(for: 92, config: cfg), .red)
    }

    func testTemplateInterpolationAndLegendFormatting() {
        let query = TemplateEngine.interpolate(
            "{role=~\"$role\", instance=~\"$instance\"} [$__interval]",
            variables: ["role": "api", "instance": "prod-api-1"],
            timeRange: .h1
        )
        XCTAssertEqual(query, "{role=~\"api\", instance=~\"prod-api-1\"} [30s]")

        let legend = TemplateEngine.formatLegend(
            "{{instance}} / {{unit}}",
            labels: ["instance": "prod-api-1", "unit": "api-rpc"],
            fallback: "series"
        )
        XCTAssertEqual(legend, "prod-api-1 / api-rpc")
    }

    func testParseStatAndTimeSeriesFrames() throws {
        let statPanel = GrafanaPanel(
            id: 1,
            title: "Host exporters",
            description: nil,
            type: "stat",
            datasource: DatasourceRef(type: "prometheus", uid: "prometheus-prd"),
            targets: nil,
            fieldConfig: FieldConfig(defaults: FieldDefaults(
                unit: "short",
                decimals: 0,
                thresholds: nil,
                mappings: [ValueMapping(type: "value", options: ["1": ValueMappingOption(text: "Up", color: "green")])],
                custom: nil
            )),
            options: nil,
            gridPos: nil,
            panels: nil
        )
        let frame = DataFrame(
            schema: DataFrameSchema(name: nil, refId: "A", fields: [
                DataFrameField(name: "Time", type: "time", labels: nil, config: nil),
                DataFrameField(name: "Value", type: "number", labels: ["instance": "prod-api-1"], config: nil),
            ]),
            data: DataFrameData(values: [
                [.number(1_700_000_000_000)],
                [.number(1)],
            ])
        )
        let target = PanelTarget(refId: "A", datasource: nil, expr: "up", rawSql: nil, rawQuery: nil, format: nil, legendFormat: "{{instance}}", instant: true, range: nil, hide: nil)
        let parsed = GrafanaClient.parsePanel(statPanel, frames: [(frame, target)])
        guard case .stat(let items) = parsed else {
            return XCTFail("Expected stat render data")
        }
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items[0].label, "prod-api-1")
        XCTAssertEqual(items[0].formattedValue, "Up")
        XCTAssertEqual(items[0].color, .green)
    }

    func testLogEntryPrettyJSONAndLevelInference() {
        let entry = LogEntry(
            id: "1",
            timestamp: Date(),
            line: "{\"event\":\"rpc_error\",\"code\":\"P0001\",\"ms\":42}",
            labels: ["level": "error", "unit": "api-rpc"]
        )
        XCTAssertEqual(entry.level, "error")
        XCTAssertEqual(entry.levelColor, .red)
        XCTAssertNotNil(entry.prettyJSON)
        XCTAssertTrue(entry.prettyJSON?.contains("\"P0001\"") == true)
        XCTAssertEqual(entry.structuredSummary?.headline, "rpc_error")
        XCTAssertEqual(entry.structuredSummary?.pairs.first?.key, "code")
        XCTAssertEqual(entry.structuredSummary?.pairs.first?.value, "P0001")
    }

    func testStructuredSummaryKeepsNumbersExact() {
        let entry = LogEntry(
            id: "1",
            timestamp: Date(),
            line: "{\"msg\":\"done\",\"a_noise\":96.40000000000001,\"b_tiny\":0.0000004,\"c_id\":9007199254740993,\"d_whole\":5.0}",
            labels: [:]
        )
        let pairs = Dictionary(uniqueKeysWithValues: (entry.structuredSummary?.pairs ?? []).map { ($0.key, $0.value) })
        XCTAssertEqual(pairs["a_noise"], "96.4")
        XCTAssertEqual(pairs["b_tiny"], "4e-07")
        XCTAssertEqual(pairs["c_id"], "9007199254740993")
        XCTAssertEqual(pairs["d_whole"], "5")
    }

    func testSingleDefaultBaseThresholdStaysNeutral() {
        let singleBase = ThresholdConfig(mode: "absolute", steps: [
            ThresholdStep(color: "green", value: nil),
        ])
        XCTAssertEqual(UnitFormatter.thresholdColor(for: 42, config: singleBase), .accent)
    }

    func testMultiServerStoreIsolationAndDeletion() throws {
        let suiteName = "app.girafana.tests.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

        let store = CredentialStore(service: suiteName, suiteName: suiteName, useKeychain: false)

        let prod = ServerProfile(name: "Production", baseURL: "https://prod.example.com", color: .orange)
        let homelab = ServerProfile(name: "Homelab", baseURL: "https://home.example.com", alertsEnabled: false, color: .blue)

        store.upsertServer(prod, token: "glsa_prod_token", makeActive: true)
        store.upsertServer(homelab, token: "glsa_home_token", makeActive: false)

        XCTAssertEqual(store.loadServers().count, 2)
        XCTAssertEqual(store.loadActiveServerID(), prod.id)
        XCTAssertEqual(store.loadToken(for: prod.id), "glsa_prod_token")
        XCTAssertEqual(store.loadToken(for: homelab.id), "glsa_home_token")

        // Favorites are scoped per server
        _ = store.toggleFavorite(uid: "dash-a", for: prod.id)
        _ = store.toggleFavorite(uid: "dash-b", for: homelab.id)
        XCTAssertEqual(store.loadFavorites(for: prod.id), ["dash-a"])
        XCTAssertEqual(store.loadFavorites(for: homelab.id), ["dash-b"])

        // Pinned panels are tagged per server and do not collide on identical dashboardUID/panelID
        let prodPin = PinnedPanelConfig(
            serverID: prod.id,
            serverName: prod.displayName,
            dashboardUID: "nodes",
            dashboardTitle: "Nodes",
            panelID: 1,
            panelTitle: "CPU"
        )
        let homePin = PinnedPanelConfig(
            serverID: homelab.id,
            serverName: homelab.displayName,
            dashboardUID: "nodes",
            dashboardTitle: "Nodes",
            panelID: 1,
            panelTitle: "CPU"
        )
        XCTAssertTrue(store.togglePin(prodPin))
        XCTAssertTrue(store.togglePin(homePin))
        XCTAssertEqual(store.loadPinnedPanels().count, 2)
        XCTAssertTrue(store.isPinned(serverID: prod.id, dashboardUID: "nodes", panelID: 1))
        XCTAssertTrue(store.isPinned(serverID: homelab.id, dashboardUID: "nodes", panelID: 1))

        // Client construction works for any server ID
        XCTAssertNoThrow(try GrafanaClient.fromStore(store, serverID: prod.id))
        XCTAssertNoThrow(try GrafanaClient.fromStore(store, serverID: homelab.id))

        // Removing active server falls back to remaining server and cleans up pins + token
        store.removeServer(id: prod.id)
        XCTAssertEqual(store.loadServers().map(\.id), [homelab.id])
        XCTAssertEqual(store.loadActiveServerID(), homelab.id)
        XCTAssertNil(store.loadToken(for: prod.id))
        XCTAssertEqual(store.loadPinnedPanels().map(\.serverID), [homelab.id])
    }

    func testLegacySingleServerMigration() throws {
        let suiteName = "app.girafana.tests.migration.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // Seed legacy single-server keys
        let legacyConfig = ServerConfig(baseURL: "https://legacy.example.com", defaultLokiUID: "loki-1")
        defaults.set(try JSONEncoder().encode(legacyConfig), forKey: "grafana-server-config")
        defaults.set("glsa_legacy_token", forKey: "grafana-service-account")
        defaults.set(["dash-legacy"], forKey: "girafana.favoriteDashboards")
        let legacyPin = PinnedPanelConfig(
            dashboardUID: "dash-legacy",
            dashboardTitle: "Legacy",
            panelID: 7,
            panelTitle: "Requests"
        )
        defaults.set(try JSONEncoder().encode([legacyPin]), forKey: "grafana-pinned-panels")

        let store = CredentialStore(service: suiteName, suiteName: suiteName, useKeychain: false)
        let migratedServers = store.loadServers()
        XCTAssertEqual(migratedServers.count, 1)
        let server = try XCTUnwrap(migratedServers.first)
        XCTAssertEqual(server.baseURL, "https://legacy.example.com")
        XCTAssertEqual(server.defaultLokiUID, "loki-1")
        XCTAssertEqual(store.loadActiveServerID(), server.id)
        XCTAssertEqual(store.loadToken(for: server.id), "glsa_legacy_token")
        XCTAssertEqual(store.loadFavorites(for: server.id), ["dash-legacy"])
        XCTAssertEqual(store.loadPinnedPanels().first?.serverID, server.id)
        XCTAssertTrue(store.isPinned(serverID: server.id, dashboardUID: "dash-legacy", panelID: 7))
    }

    func testBasicAuthAndCustomHeadersRequestBuilding() {
        let url = URL(string: "https://grafana.example.com/api/search")!

        // Bearer token + Cloudflare Access headers
        var bearerReq = URLRequest(url: url)
        GrafanaClient.applyRequestHeaders(
            to: &bearerReq,
            auth: .bearer("glsa_secret_123"),
            customHeaders: [
                CustomHTTPHeader(name: " CF-Access-Client-Id ", value: " client-id-abc "),
                CustomHTTPHeader(name: "CF-Access-Client-Secret", value: "client-secret-xyz"),
                CustomHTTPHeader(name: "   ", value: "ignored"),
            ]
        )
        XCTAssertEqual(bearerReq.value(forHTTPHeaderField: "Authorization"), "Bearer glsa_secret_123")
        XCTAssertEqual(bearerReq.value(forHTTPHeaderField: "CF-Access-Client-Id"), "client-id-abc")
        XCTAssertEqual(bearerReq.value(forHTTPHeaderField: "CF-Access-Client-Secret"), "client-secret-xyz")
        XCTAssertEqual(bearerReq.value(forHTTPHeaderField: "Accept"), "application/json")

        // Basic auth Base64 encoding
        var basicReq = URLRequest(url: url)
        GrafanaClient.applyRequestHeaders(
            to: &basicReq,
            auth: .basic(username: "admin", password: "s3cr3t!"),
            customHeaders: [CustomHTTPHeader(name: "X-Custom-Proxy", value: "homelab")]
        )
        let expectedBasic = "Basic " + Data("admin:s3cr3t!".utf8).base64EncodedString()
        XCTAssertEqual(basicReq.value(forHTTPHeaderField: "Authorization"), expectedBasic)
        XCTAssertEqual(basicReq.value(forHTTPHeaderField: "X-Custom-Proxy"), "homelab")
    }

    func testServerProfileBackwardCompatibilityAndCustomHeaderStorage() throws {
        // Legacy JSON missing authMethod, username, allowInvalidTLS, isDemo
        let legacyJSON = """
        {
            "id": "11111111-2222-3333-4444-555555555555",
            "name": "Legacy",
            "baseURL": "https://old.example.com",
            "alertsEnabled": true,
            "color": "orange"
        }
        """
        let decoded = try JSONDecoder().decode(ServerProfile.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decoded.authMethod, .bearerToken)
        XCTAssertNil(decoded.username)
        XCTAssertFalse(decoded.allowInvalidTLS)
        XCTAssertFalse(decoded.isDemo)

        let suiteName = "app.girafana.tests.auth.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        let store = CredentialStore(service: suiteName, suiteName: suiteName, useKeychain: false)

        let basicServer = ServerProfile(
            name: "Homelab",
            baseURL: "https://192.168.1.50:3000",
            authMethod: .basicAuth,
            username: "viewer",
            allowInvalidTLS: true
        )
        let headers = [
            CustomHTTPHeader(name: "CF-Access-Client-Id", value: "id-1"),
            CustomHTTPHeader(name: "CF-Access-Client-Secret", value: "sec-2"),
        ]
        store.upsertServer(basicServer, token: "my-password", customHeaders: headers, makeActive: true)

        XCTAssertTrue(store.hasCredentials(for: basicServer))
        XCTAssertEqual(store.loadCustomHeaders(for: basicServer.id).count, 2)
        XCTAssertNoThrow(try GrafanaClient.fromProfile(basicServer, store: store))

        // Basic auth without username should fail credential check
        var missingUser = basicServer
        missingUser.username = ""
        XCTAssertFalse(store.hasCredentials(for: missingUser))
        XCTAssertThrowsError(try GrafanaClient.fromProfile(missingUser, store: store))

        // Anonymous auth requires no stored secret and sends no Authorization header
        let anonServer = ServerProfile(
            name: "Grafana Play",
            baseURL: "https://play.grafana.org",
            authMethod: .anonymous
        )
        store.upsertServer(anonServer, token: nil, makeActive: false)
        XCTAssertTrue(store.hasCredentials(for: anonServer))
        XCTAssertNoThrow(try GrafanaClient.fromProfile(anonServer, store: store))
        XCTAssertNil(GrafanaAuth.anonymous.authorizationHeaderValue)

        // Removing server deletes custom headers too
        store.removeServer(id: basicServer.id)
        XCTAssertTrue(store.loadCustomHeaders(for: basicServer.id).isEmpty)
    }

    func testOfflineDemoClientEndToEnd() async throws {
        let suiteName = "app.girafana.tests.demo.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        let store = CredentialStore(service: suiteName, suiteName: suiteName, useKeychain: false)

        let demoProfile = ServerProfile.makeDemoProfile()
        store.upsertServer(demoProfile, token: nil, makeActive: true)
        XCTAssertTrue(store.hasCredentials(for: demoProfile))

        let client = try GrafanaClient.fromStore(store)
        let dashboards = try await client.listDashboards()
        XCTAssertGreaterThanOrEqual(dashboards.count, 2)
        XCTAssertTrue(dashboards.contains(where: { $0.uid == DemoDataProvider.productionDashboardUID }))

        let datasources = try await client.listDatasources()
        XCTAssertTrue(datasources.contains(where: { $0.type == "loki" }))
        XCTAssertTrue(datasources.contains(where: { $0.type == "prometheus" }))

        let doc = try await client.fetchDashboard(uid: DemoDataProvider.productionDashboardUID)
        let panels = doc.panels ?? []
        let rendered = await client.queryPanels(panels, timeRange: .h6)
        for panel in panels where panel.type != "row" {
            let data = rendered[panel.id]
            XCTAssertNotNil(data, "Missing demo render data for panel \(panel.id) (\(panel.displayTitle))")
            if case .empty = data {
                XCTFail("Unexpected empty demo data for panel \(panel.id)")
            }
        }

        // Loki demo label values & filtering
        let instances = try await client.lokiLabelValues(datasourceUID: "loki-demo", label: "instance", range: .h24)
        XCTAssertFalse(instances.isEmpty)

        let errorLogs = try await client.lokiQueryRange(
            datasourceUID: "loki-demo",
            query: "{level=\"error\"}",
            range: .h1
        )
        XCTAssertFalse(errorLogs.isEmpty)
        XCTAssertTrue(errorLogs.allSatisfy { $0.level == "error" })

        let nonSSHLogs = try await client.lokiQueryRange(
            datasourceUID: "loki-demo",
            query: "{instance=~\".+\", unit!=\"ssh\"}",
            range: .h1
        )
        XCTAssertTrue(nonSSHLogs.allSatisfy { $0.unit != "ssh" })

        let regexLogs = try await client.lokiQueryRange(
            datasourceUID: "loki-demo",
            query: "{instance=~\".+\"} |~ \"transcode_timeout\"",
            range: .h1
        )
        XCTAssertEqual(regexLogs.count, 1)

        // Alerts snapshot
        let alerts = await client.fetchAlertsSnapshot()
        XCTAssertGreaterThan(alerts.activeAlerts.count, 0)
        XCTAssertGreaterThan(alerts.rules.count, 0)
    }

    func testTableColumnSizingAndSmartSorting() {
        let columns = ["Endpoint", "Region", "P95", "RPS", "Status"]
        let rows = [
            ["/v2/feed/timeline", "eu-central", "34 ms", "1,240", "Healthy"],
            ["/v2/media/upload", "eu-central", "118 ms", "410", "Degraded"],
            ["/v2/auth/session", "eu-west", "19 ms", "890", "Healthy"],
            ["/v2/search/query", "us-east", "1.5 s", "630", "Healthy"],
            ["/v2/webhooks/stripe", "us-east", "290 ms", "95", "Error"],
        ]

        let numericFlags = TableLayoutHelper.detectNumericColumns(columnCount: columns.count, rows: rows)
        XCTAssertEqual(numericFlags, [false, false, false, true, false])

        // Auto-fit widths should give Endpoint noticeably more room than short columns and fill availableWidth
        let autoWidths = TableLayoutHelper.resolveColumnWidths(
            columns: columns,
            rows: rows,
            numericFlags: numericFlags,
            savedWidths: [:],
            availableWidth: 640,
            isWide: true,
            headerFontSize: 13,
            cellFontSize: 14,
            badgeFontSize: 12.5
        )
        XCTAssertEqual(autoWidths.count, 5)
        XCTAssertGreaterThan(autoWidths[0], autoWidths[2])
        XCTAssertGreaterThanOrEqual(autoWidths.reduce(0, +), 638)

        // Explicit user-resized widths are preserved and clamped
        let customWidths = TableLayoutHelper.resolveColumnWidths(
            columns: columns,
            rows: rows,
            numericFlags: numericFlags,
            savedWidths: ["Endpoint": 320, "P95": 20],
            availableWidth: 640,
            isWide: true,
            headerFontSize: 13,
            cellFontSize: 14,
            badgeFontSize: 12.5
        )
        XCTAssertEqual(customWidths[0], 320)
        XCTAssertEqual(customWidths[2], CGFloat(TablePanelLayout.minColumnWidth))

        // Unit-aware sorting: 19 ms < 34 ms < 118 ms < 290 ms < 1.5 s
        let sortedByP95Asc = TableLayoutHelper.sortRows(
            rows,
            columns: columns,
            sort: TableSortState(columnName: "P95", direction: .ascending)
        )
        XCTAssertEqual(sortedByP95Asc.map { $0[2] }, ["19 ms", "34 ms", "118 ms", "290 ms", "1.5 s"])

        // Comma-formatted numeric sorting descending: 1,240 > 890 > 630 > 410 > 95
        let sortedByRPSDesc = TableLayoutHelper.sortRows(
            rows,
            columns: columns,
            sort: TableSortState(columnName: "RPS", direction: .descending)
        )
        XCTAssertEqual(sortedByRPSDesc.map { $0[3] }, ["1,240", "890", "630", "410", "95"])
    }

    func testWallboardStepsFinishBeforeTheSwitch() {
        typealias Timing = WallboardScrollTiming
        // A 15-second turn and a dashboard four screens-worth below the screen: the end stands
        // still for 3 seconds, and the four moves share the 12 before that.
        let moves = Timing.schedule(stepping: true, timeLeft: 15, turn: 15, from: 0, to: 3200, viewport: 1000)
        XCTAssertEqual(moves, [
            .init(start: 2, seconds: 1, to: 800),
            .init(start: 5, seconds: 1, to: 1600),
            .init(start: 8, seconds: 1, to: 2400),
            .init(start: 11, seconds: 1, to: 3200)
        ])

        // Too tall for stops of a screen each: fewer, longer moves, still done in time.
        let tall = Timing.schedule(stepping: true, timeLeft: 15, turn: 15, from: 0, to: 8000, viewport: 1000)
        XCTAssertEqual(tall.count, 4)
        XCTAssertEqual(tall.last?.to, 8000)
        XCTAssertEqual(tall.last?.end ?? 0, 12, accuracy: 0.001)

        // A long turn: the stops it needs, each longer.
        let slow = Timing.schedule(stepping: true, timeLeft: 300, turn: 300, from: 0, to: 1600, viewport: 1000)
        XCTAssertEqual(slow.map(\.start), [147, 295])

        // Halfway down after a pause: the rest, in the time that's left.
        let resumed = Timing.schedule(stepping: true, timeLeft: 9, turn: 15, from: 1600, to: 3200, viewport: 1000)
        XCTAssertEqual(resumed.map(\.to), [2400, 3200])
        XCTAssertEqual(resumed.last?.end ?? 0, 6, accuracy: 0.001)
    }

    func testWallboardScheduleSurvivesLateStartsAndWakes() {
        typealias Timing = WallboardScrollTiming
        for stepping in [true, false] {
            for startDelay in [0.0, 0.004, 0.05, 0.2] {
                // The schedule is made a moment into the turn, and every wake is a little late.
                let timeLeft = 15 - startDelay
                let moves = Timing.schedule(
                    stepping: stepping,
                    timeLeft: timeLeft,
                    turn: 15,
                    topHold: stepping ? 0 : 3 - startDelay,
                    from: 0,
                    to: 3200,
                    viewport: 1000
                )
                XCTAssertEqual(moves.count, stepping ? 4 : 9, "start delay \(startDelay)")
                XCTAssertEqual(moves.last?.to, 3200)
                for wakeDelay in [0.0, 0.03, 0.4] {
                    for move in moves {
                        let startsWith = timeLeft - move.start - wakeDelay
                        let seconds = Timing.clipped(move.seconds, timeLeft: startsWith)
                        XCTAssertLessThanOrEqual(seconds, max(0, startsWith) + 0.0001)
                    }
                    // The end is reached with the end hold (3 s) still to come, bar the late wake.
                    let last = moves[moves.count - 1]
                    XCTAssertLessThanOrEqual(last.end + wakeDelay, timeLeft - 3 + wakeDelay + 0.0001)
                }
            }
        }
    }

    func testWallboardLateMovesNeverPassTheSwitch() {
        typealias Timing = WallboardScrollTiming
        // More below the screen once the end hold has begun: straight there, in the time left.
        for stepping in [true, false] {
            let late = Timing.schedule(stepping: stepping, timeLeft: 0.6, turn: 15, from: 3000, to: 3300, viewport: 1000)
            XCTAssertEqual(late, [.init(start: 0, seconds: 0.6, to: 3300)])

            // Too little to animate: a jump.
            let last = Timing.schedule(stepping: stepping, timeLeft: 0.1, turn: 15, from: 3000, to: 3300, viewport: 1000)
            XCTAssertEqual(last, [.init(start: 0, seconds: 0, to: 3300)])

            // The turn is over: nothing.
            XCTAssertEqual(Timing.schedule(stepping: stepping, timeLeft: 0, turn: 15, from: 3000, to: 3300, viewport: 1000), [])
            XCTAssertEqual(Timing.schedule(stepping: stepping, timeLeft: -0.2, turn: 15, from: 3000, to: 3300, viewport: 1000), [])
            // Already at the end: nothing.
            XCTAssertEqual(Timing.schedule(stepping: stepping, timeLeft: 10, turn: 15, from: 3300, to: 3300, viewport: 1000), [])
        }
        XCTAssertEqual(Timing.clipped(1, timeLeft: 0.6), 0.6)
        XCTAssertEqual(Timing.clipped(1, timeLeft: 0.1), 0)
        XCTAssertEqual(Timing.clipped(1, timeLeft: -1), 0)
    }

    func testWallboardGlideReachesTheEndBeforeTheSwitch() {
        // 30 seconds: 4 at the top, 4 kept for the end, and 22 one-second moves between.
        let moves = WallboardScrollTiming.schedule(
            stepping: false,
            timeLeft: 30,
            turn: 30,
            topHold: 4,
            from: 0,
            to: 2200,
            viewport: 1000
        )
        XCTAssertEqual(moves.count, 22)
        XCTAssertEqual(moves.first, .init(start: 4, seconds: 1, to: 100))
        XCTAssertEqual(moves.last?.to, 2200)
        XCTAssertEqual(moves.last?.end ?? 0, 26, accuracy: 0.001)
    }

    func testTheTVNamesAServerItCantReach() {
        // No answer from the address at all: the TV says it's the TV that can't get there.
        for code in [URLError.timedOut, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed] {
            XCTAssertTrue(TVServerError.isUnreachable(URLError(code)), "\(code)")
            XCTAssertEqual(TVServerError.message(for: URLError(code)), TVServerError.unreachableMessage)
        }
        // The TV offline, a certificate it won't take, or an answer from Grafana: as before.
        for code in [URLError.notConnectedToInternet, .serverCertificateUntrusted, .secureConnectionFailed, .networkConnectionLost] {
            XCTAssertFalse(TVServerError.isUnreachable(URLError(code)), "\(code)")
        }
        let refused = GrafanaError.httpStatus(401, "")
        XCTAssertFalse(TVServerError.isUnreachable(refused))
        XCTAssertEqual(TVServerError.message(for: refused), refused.localizedDescription)
    }

    func testRotationPreferencesSavedBeforeScrollingStillLoad() throws {
        // What earlier versions saved: no scroll setting.
        let saved = Data(#"{"interval":60,"scope":"Favorites Only","keepScreenAwake":false}"#.utf8)
        let prefs = try JSONDecoder().decode(RotationPreferences.self, from: saved)
        XCTAssertEqual(prefs.interval, .s60)
        XCTAssertEqual(prefs.scope, .favorites)
        XCTAssertFalse(prefs.keepScreenAwake)
        XCTAssertEqual(prefs.scroll, .smooth)

        // A value from a newer version doesn't cost the settings this one knows.
        let newer = Data(#"{"interval":60,"scope":"Favorites Only","keepScreenAwake":false,"scroll":"sideways"}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(RotationPreferences.self, from: newer), prefs)

        var chosen = prefs
        chosen.scroll = .steps
        let roundTrip = try JSONDecoder().decode(RotationPreferences.self, from: JSONEncoder().encode(chosen))
        XCTAssertEqual(roundTrip, chosen)
    }

    func testLocalLayoutPreferencesPersistenceAndServerCleanup() throws {
        let suiteName = "app.girafana.tests.layout.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

        let store = CredentialStore(service: suiteName, suiteName: suiteName, useKeychain: false)
        let serverA = ServerProfile(name: "Prod", baseURL: "https://prod.example.com")
        let serverB = ServerProfile(name: "Stage", baseURL: "https://stage.example.com")
        store.upsertServer(serverA, token: "tok-a", makeActive: true)
        store.upsertServer(serverB, token: "tok-b", makeActive: false)

        let keyA = LocalLayoutPreferences.makeDashboardKey(serverID: serverA.id, dashboardUID: "api-dash")
        let keyB = LocalLayoutPreferences.makeDashboardKey(serverID: serverB.id, dashboardUID: "api-dash")

        var prefs = LocalLayoutPreferences()
        XCTAssertFalse(prefs.logsLiveTailEnabled)
        prefs.dashboardSidebarWidth = LocalLayoutPreferences.clampSidebarWidth(340)
        prefs.logsInspectorWidth = LocalLayoutPreferences.clampLogsInspectorWidth(420)
        prefs.logsLiveTailEnabled = true
        prefs.lastDashboardUIDByServer[serverA.id.uuidString] = "api-dash"
        prefs.lastDashboardUIDByServer[serverB.id.uuidString] = "nodes-dash"
        prefs.dashboards[keyA] = DashboardLayoutState(
            collapsedSections: ["Overview"],
            timeRange: .h24,
            fullWidthPanelIDs: [21],
            panelHeights: [21: 310],
            tableLayouts: [
                31: TablePanelLayout(
                    columnWidths: ["Endpoint": 265],
                    sort: TableSortState(columnName: "P95", direction: .descending),
                    wrapText: true,
                    rowLimit: 0
                ),
            ]
        )
        prefs.dashboards[keyB] = DashboardLayoutState(collapsedSections: ["Compute"])

        store.saveLocalLayoutPreferences(prefs)
        let reloaded = store.loadLocalLayoutPreferences()
        XCTAssertEqual(reloaded, prefs)
        XCTAssertTrue(reloaded.logsLiveTailEnabled)
        XCTAssertTrue(reloaded.hasVisualCustomizations)
        XCTAssertEqual(reloaded.dashboards[keyA]?.tableLayouts[31]?.columnWidths["Endpoint"], 265)
        XCTAssertEqual(reloaded.dashboards[keyA]?.tableLayouts[31]?.wrapText, true)
        XCTAssertEqual(reloaded.dashboards[keyA]?.timeRange, .h24)

        // Removing server A removes server A's dashboard layout & last dashboard while keeping server B and global prefs
        store.removeServer(id: serverA.id)
        let afterDelete = store.loadLocalLayoutPreferences()
        XCTAssertNil(afterDelete.dashboards[keyA])
        XCTAssertNil(afterDelete.lastDashboardUIDByServer[serverA.id.uuidString])
        XCTAssertNotNil(afterDelete.dashboards[keyB])
        XCTAssertEqual(afterDelete.lastDashboardUIDByServer[serverB.id.uuidString], "nodes-dash")
        XCTAssertEqual(afterDelete.dashboardSidebarWidth, 340)
        XCTAssertEqual(afterDelete.logsInspectorWidth, 420)
        XCTAssertTrue(afterDelete.logsLiveTailEnabled)

        // Legacy persisted JSON without logsLiveTailEnabled decodes safely as false, and live tail alone is not a visual customization
        let legacyJSON = Data(#"{"dashboardSidebarWidth":300,"lastDashboardUIDByServer":{},"dashboards":{}}"#.utf8)
        let decodedLegacy = try JSONDecoder().decode(LocalLayoutPreferences.self, from: legacyJSON)
        XCTAssertEqual(decodedLegacy.dashboardSidebarWidth, 300)
        XCTAssertFalse(decodedLegacy.logsLiveTailEnabled)

        let liveOnly = LocalLayoutPreferences(logsLiveTailEnabled: true)
        XCTAssertFalse(liveOnly.hasVisualCustomizations)
    }

    func testProEntitlementResolutionPrecedenceAndExpiry() {
        let now = Date()
        let future = now.addingTimeInterval(3600 * 24 * 30)
        let past = now.addingTimeInterval(-60)

        // Empty -> Free
        XCTAssertFalse(PurchaseManager.resolveEntitlement(from: [], now: now).isPro)

        // Revoked & expired transactions are ignored
        let ignored = PurchaseManager.resolveEntitlement(
            from: [
                .init(productID: ProProductID.lifetime.rawValue, revocationDate: past, expirationDate: nil),
                .init(productID: ProProductID.annual.rawValue, revocationDate: nil, expirationDate: past),
            ],
            now: now
        )
        XCTAssertFalse(ignored.isPro)

        // The retired Monthly plan, like any unknown product, gives no Pro; Annual still counts
        let annualWins = PurchaseManager.resolveEntitlement(
            from: [
                .init(productID: "app.girafana.pro.monthly", revocationDate: nil, expirationDate: future),
                .init(productID: ProProductID.annual.rawValue, revocationDate: nil, expirationDate: future),
            ],
            now: now
        )
        XCTAssertTrue(annualWins.isPro)
        XCTAssertEqual(annualWins.productID, ProProductID.annual.rawValue)
        XCTAssertEqual(annualWins.expirationDate, future)

        // Lifetime wins over Annual and has nil expiration
        let lifetimeWins = PurchaseManager.resolveEntitlement(
            from: [
                .init(productID: ProProductID.annual.rawValue, revocationDate: nil, expirationDate: future),
                .init(productID: ProProductID.lifetime.rawValue, revocationDate: nil, expirationDate: nil),
            ],
            now: now
        )
        XCTAssertTrue(lifetimeWins.isPro)
        XCTAssertTrue(lifetimeWins.isLifetime)
        XCTAssertNil(lifetimeWins.expirationDate)
    }

    func testProEntitlementPersistsAcrossSignOut() {
        let suiteName = "app.girafana.tests.pro.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

        let store = CredentialStore(service: suiteName, suiteName: suiteName, useKeychain: false)
        XCTAssertFalse(store.loadProEntitlement().isPro)

        let proStatus = ProEntitlementStatus(
            isPro: true,
            productID: ProProductID.lifetime.rawValue,
            planName: "Lifetime"
        )
        store.saveProEntitlement(proStatus)
        XCTAssertTrue(store.loadProEntitlement().isPro)
        XCTAssertTrue(store.loadProEntitlement().isLifetime)

        // Signing out of Grafana servers must preserve the user's paid Pro entitlement
        let srv = ServerProfile(name: "Prod", baseURL: "https://prod.example.com")
        store.upsertServer(srv, token: "glsa_123", makeActive: true)
        store.clearAll()
        XCTAssertTrue(store.loadServers().isEmpty)
        XCTAssertTrue(store.loadProEntitlement().isPro)
    }

    @MainActor
    func testFreeTierGatingAllowsFirstRealServerAndDemoMode() {
        let appState = AppState()
        appState.servers = [ServerProfile.makeDemoProfile()]
        appState.activeServerID = ServerProfile.demoServerID

        // Demo server does not consume the 1 free real-server slot
        XCTAssertEqual(appState.realServerCount, 0)
        XCTAssertTrue(appState.canAddAnotherRealServer(isPro: false))
        // Demo server allows trying Wallboard & Live Tail freely
        XCTAssertTrue(appState.canUseWallboardRotation(isPro: false))
        XCTAssertTrue(appState.canUseLiveTail(isPro: false))

        // Adding 1 real server consumes the free slot and gates Pro features on that real server
        let prod = ServerProfile(name: "Prod", baseURL: "https://prod.example.com")
        appState.servers.append(prod)
        appState.activeServerID = prod.id

        XCTAssertEqual(appState.realServerCount, 1)
        XCTAssertFalse(appState.canAddAnotherRealServer(isPro: false))
        XCTAssertTrue(appState.canAddAnotherRealServer(isPro: true))
        XCTAssertFalse(appState.canUseWallboardRotation(isPro: false))
        XCTAssertTrue(appState.canUseWallboardRotation(isPro: true))
        XCTAssertFalse(appState.canUseLiveTail(isPro: false))
        XCTAssertTrue(appState.canUseLiveTail(isPro: true))
    }

    @MainActor
    func testLocalStoreKitConfigurationLoadsAndPurchases() async throws {
        let session = try SKTestSession(configurationFileNamed: "Girafana")
        session.resetToDefaultState()
        session.disableDialogs = true
        session.clearTransactions()
        defer {
            session.clearTransactions()
            session.resetToDefaultState()
        }

        let suiteName = "app.girafana.tests.storekit.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

        let store = CredentialStore(service: suiteName, suiteName: suiteName, useKeychain: false)
        let manager = PurchaseManager(store: store)

        await manager.loadProducts()
        XCTAssertEqual(manager.productsByID.count, 2)
        XCTAssertNotNil(manager.product(for: .lifetime))
        XCTAssertNotNil(manager.product(for: .annual))
        XCTAssertFalse(manager.isPro)

        // Ensure a Force Free override is cleared when a real StoreKit purchase succeeds
        manager.setDebugProOverride(false)
        XCTAssertEqual(manager.debugOverrideState, false)

        let outcome = await manager.purchase(.annual)
        XCTAssertEqual(outcome, .purchased)
        XCTAssertFalse(manager.isPurchasing)
        XCTAssertNil(manager.debugOverrideState)
        XCTAssertTrue(manager.isPro)
        XCTAssertEqual(manager.entitlement.productID, ProProductID.annual.rawValue)
    }

    func testCloudSyncEngineMergesServersFavoritesPinsAndRespectsTombstonesAndLocalPrefs() {
        let macSuite = "app.girafana.tests.icloud.mac.\(UUID().uuidString)"
        let phoneSuite = "app.girafana.tests.icloud.phone.\(UUID().uuidString)"
        defer {
            UserDefaults.standard.removePersistentDomain(forName: macSuite)
            UserDefaults.standard.removePersistentDomain(forName: phoneSuite)
        }

        let cloud = InMemoryCloudKVStore()
        let macStore = CredentialStore(service: macSuite, suiteName: macSuite, useKeychain: false)
        let phoneStore = CredentialStore(service: phoneSuite, suiteName: phoneSuite, useKeychain: false)
        let macSync = CloudSyncEngine(store: macStore, cloud: cloud)
        let phoneSync = CloudSyncEngine(store: phoneStore, cloud: cloud)

        let t0 = Date(timeIntervalSince1970: 1_750_000_000)

        // Mac adds Prod + local Demo + Mac-specific DisplayPreferences
        let prod = ServerProfile(name: "Production", baseURL: "https://prod.example.com", color: .blue)
        macStore.upsertServer(prod, token: "glsa_prod", makeActive: true)
        macSync.recordServerUpsert(prod, at: t0)

        let demo = ServerProfile.makeDemoProfile()
        macStore.upsertServer(demo, token: nil, makeActive: true) // active on Mac is Demo
        macSync.recordServerUpsert(demo, at: t0)

        _ = macStore.toggleFavorite(uid: "dash-cpu", for: prod.id)
        macSync.recordFavoritesChange(for: prod.id, at: t0)

        let pin = PinnedPanelConfig(
            serverID: prod.id,
            serverName: prod.displayName,
            dashboardUID: "dash-cpu",
            dashboardTitle: "CPU",
            panelID: 1,
            panelTitle: "Load"
        )
        _ = macStore.togglePin(pin)
        macSync.recordPinnedPanelsChange(at: t0)

        var macDisplay = DisplayPreferences()
        macDisplay.scale = .wallboard
        macStore.saveDisplayPreferences(macDisplay)

        // iPhone has its own local DisplayPreferences and no servers yet
        var phoneDisplay = DisplayPreferences()
        phoneDisplay.scale = .compact
        phoneStore.saveDisplayPreferences(phoneDisplay)

        // iPhone syncs from iCloud
        let phonePull = phoneSync.syncNow(at: t0.addingTimeInterval(5))
        XCTAssertTrue(phonePull.didChangeLocalState)
        XCTAssertEqual(phonePull.addedServerIDs, [prod.id])
        XCTAssertEqual(phoneStore.loadServers().map(\.id), [prod.id]) // Demo did NOT sync
        XCTAssertEqual(phoneStore.loadFavorites(for: prod.id), ["dash-cpu"])
        XCTAssertEqual(phoneStore.loadPinnedPanels().count, 1)
        // Display preferences and active selection stay device-local
        XCTAssertEqual(phoneStore.loadDisplayPreferences().scale, .compact)
        XCTAssertEqual(macStore.loadActiveServerID(), demo.id)
        XCTAssertEqual(phoneStore.loadActiveServerID(), prod.id)

        // iPhone renames Prod and updates favorites at t0 + 20
        var renamed = prod
        renamed.name = "Prod EU"
        phoneStore.upsertServer(renamed, makeActive: false)
        phoneSync.recordServerUpsert(renamed, at: t0.addingTimeInterval(20))
        _ = phoneStore.toggleFavorite(uid: "dash-mem", for: prod.id)
        phoneSync.recordFavoritesChange(for: prod.id, at: t0.addingTimeInterval(20))

        // Mac syncs and receives the rename + favorite, while keeping local Demo & active server
        let macPull = macSync.syncNow(at: t0.addingTimeInterval(25))
        XCTAssertTrue(macPull.didChangeLocalState)
        XCTAssertEqual(macStore.server(id: prod.id)?.name, "Prod EU")
        XCTAssertEqual(macStore.loadFavorites(for: prod.id), ["dash-cpu", "dash-mem"])
        XCTAssertTrue(macStore.loadServers().contains(where: \.isDemo))
        XCTAssertEqual(macStore.loadActiveServerID(), demo.id)

        // Mac deletes Prod at t0 + 40; iPhone syncs and removes Prod without resurrecting it
        macStore.removeServer(id: prod.id)
        macSync.recordServerRemoval(id: prod.id, at: t0.addingTimeInterval(40))

        let phoneDeletePull = phoneSync.syncNow(at: t0.addingTimeInterval(45))
        XCTAssertTrue(phoneDeletePull.didChangeLocalState)
        XCTAssertEqual(phoneDeletePull.removedServerIDs, [prod.id])
        XCTAssertTrue(phoneStore.loadServers().isEmpty)
        XCTAssertTrue(phoneStore.loadFavorites(for: prod.id).isEmpty)
        XCTAssertTrue(phoneStore.loadPinnedPanels().isEmpty)

        // Disabling sync on iPhone makes syncNow a no-op
        _ = phoneSync.setEnabled(false, at: t0.addingTimeInterval(50))
        let staging = ServerProfile(name: "Staging", baseURL: "https://staging.example.com")
        macStore.upsertServer(staging, token: "glsa_stg", makeActive: false)
        macSync.recordServerUpsert(staging, at: t0.addingTimeInterval(55))
        let disabledResult = phoneSync.syncNow(at: t0.addingTimeInterval(60))
        XCTAssertFalse(disabledResult.didChangeLocalState)
        XCTAssertTrue(phoneStore.loadServers().isEmpty)
    }

    func testPinnedDashboardsPersistenceCleanupAndCloudSync() throws {
        let macSuite = "app.girafana.tests.pinnedDash.mac.\(UUID().uuidString)"
        let ipadSuite = "app.girafana.tests.pinnedDash.ipad.\(UUID().uuidString)"
        defer {
            UserDefaults.standard.removePersistentDomain(forName: macSuite)
            UserDefaults.standard.removePersistentDomain(forName: ipadSuite)
        }

        let cloud = InMemoryCloudKVStore()
        let macStore = CredentialStore(service: macSuite, suiteName: macSuite, useKeychain: false)
        let ipadStore = CredentialStore(service: ipadSuite, suiteName: ipadSuite, useKeychain: false)
        let macSync = CloudSyncEngine(store: macStore, cloud: cloud)
        let ipadSync = CloudSyncEngine(store: ipadStore, cloud: cloud)

        let t0 = Date(timeIntervalSince1970: 1_760_000_000)

        let prod = ServerProfile(name: "Production", baseURL: "https://prod.example.com", color: .orange)
        let homelab = ServerProfile(name: "Homelab", baseURL: "https://home.example.com", color: .blue)
        let demo = ServerProfile.makeDemoProfile()

        macStore.upsertServer(prod, token: "glsa_prod", makeActive: true)
        macSync.recordServerUpsert(prod, at: t0)
        macStore.upsertServer(homelab, token: "glsa_home", makeActive: false)
        macSync.recordServerUpsert(homelab, at: t0)
        macStore.upsertServer(demo, token: nil, makeActive: false)

        // Pin dashboards across servers, including identical UID on two different servers
        let prodLogs = PinnedDashboardConfig(
            serverID: prod.id,
            serverName: prod.displayName,
            dashboardUID: "overview",
            dashboardTitle: "Production logs",
            tags: ["hetzner", "logs"]
        )
        let homeOverview = PinnedDashboardConfig(
            serverID: homelab.id,
            serverName: homelab.displayName,
            dashboardUID: "overview",
            dashboardTitle: "Homelab servers",
            tags: ["node"]
        )
        let demoDash = PinnedDashboardConfig(
            serverID: demo.id,
            serverName: demo.displayName,
            dashboardUID: DemoDataProvider.productionDashboardUID,
            dashboardTitle: "Orbit Cloud · Production",
            tags: ["demo"]
        )

        XCTAssertEqual(prodLogs.iconName, "text.alignleft")
        XCTAssertEqual(homeOverview.iconName, "server.rack")
        XCTAssertEqual(demoDash.iconName, "chart.bar.xaxis")

        XCTAssertTrue(macStore.togglePinnedDashboard(prodLogs))
        XCTAssertTrue(macStore.togglePinnedDashboard(homeOverview))
        XCTAssertTrue(macStore.togglePinnedDashboard(demoDash))
        macSync.recordPinnedDashboardsChange(at: t0)

        XCTAssertEqual(macStore.loadPinnedDashboards().map(\.id), [prodLogs.id, homeOverview.id, demoDash.id])
        XCTAssertTrue(macStore.isDashboardPinned(serverID: prod.id, dashboardUID: "overview"))
        XCTAssertTrue(macStore.isDashboardPinned(serverID: homelab.id, dashboardUID: "overview"))

        // Renaming a server updates cached serverName on its pinned dashboards
        var renamedProd = prod
        renamedProd.name = "Production EU"
        macStore.upsertServer(renamedProd, makeActive: false)
        macSync.recordServerUpsert(renamedProd, at: t0.addingTimeInterval(5))
        XCTAssertEqual(
            macStore.loadPinnedDashboards().first(where: { $0.id == prodLogs.id })?.serverName,
            "Production EU"
        )

        // iPad pulls real pinned dashboards (excluding Demo) in the same order
        let ipadPull = ipadSync.syncNow(at: t0.addingTimeInterval(10))
        XCTAssertTrue(ipadPull.didChangeLocalState)
        XCTAssertEqual(ipadStore.loadPinnedDashboards().map(\.id), [prodLogs.id, homeOverview.id])

        // Toggling an already-pinned dashboard unpins it
        XCTAssertFalse(ipadStore.togglePinnedDashboard(homeOverview))
        ipadSync.recordPinnedDashboardsChange(at: t0.addingTimeInterval(20))
        XCTAssertEqual(ipadStore.loadPinnedDashboards().map(\.id), [prodLogs.id])

        // Mac syncs the unpin while keeping its local Demo pin intact
        let macPull = macSync.syncNow(at: t0.addingTimeInterval(25))
        XCTAssertTrue(macPull.didChangeLocalState)
        XCTAssertEqual(macStore.loadPinnedDashboards().map(\.id), [prodLogs.id, demoDash.id])

        // Removing Prod deletes its pinned dashboard locally and propagates to iPad
        macStore.removeServer(id: prod.id)
        macSync.recordServerRemoval(id: prod.id, at: t0.addingTimeInterval(35))
        XCTAssertEqual(macStore.loadPinnedDashboards().map(\.id), [demoDash.id])

        let ipadDeletePull = ipadSync.syncNow(at: t0.addingTimeInterval(40))
        XCTAssertTrue(ipadDeletePull.didChangeLocalState)
        XCTAssertTrue(ipadStore.loadPinnedDashboards().isEmpty)
    }
    func testAlertsSnapshotMarksFailedSourcesInsteadOfReportingAllClear() async throws {
        // Alertmanager times out (503), the Grafana rules endpoint answers, and the one
        // Prometheus datasource has no ruler (404).
        StubAlertsURLProtocol.responses = [
            "/api/alertmanager/grafana/api/v2/alerts": (503, "upstream timeout"),
            "/api/prometheus/grafana/api/v1/rules": (200, #"{"data":{"groups":[]}}"#),
            "/api/datasources/proxy/uid/prom-a/api/v1/rules": (404, "not found"),
        ]
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubAlertsURLProtocol.self]
        let client = GrafanaClient(
            baseURL: URL(string: "https://grafana.test")!,
            auth: .bearer("t"),
            session: URLSession(configuration: config)
        )

        let partial = await client.fetchAlertsSnapshot(prometheusUIDs: ["prom-a"])
        XCTAssertEqual(partial.failedSources, ["Grafana"])
        XCTAssertFalse(partial.isComplete)

        StubAlertsURLProtocol.responses["/api/alertmanager/grafana/api/v2/alerts"] = (200, "[]")
        let complete = await client.fetchAlertsSnapshot(prometheusUIDs: ["prom-a"])
        XCTAssertTrue(complete.isComplete, "A 404 from a datasource without a ruler is a real empty answer")
    }

    func testAlertsSnapshotCarriesForwardAlertsOfFailedSources() {
        func alert(_ id: String, _ source: String) -> GrafanaActiveAlert {
            GrafanaActiveAlert(
                id: id, name: id, summary: "", description: "", severity: .critical, state: "active",
                source: source, startsAt: nil, labels: [:], annotations: [:], generatorURL: nil
            )
        }
        let previous = AlertsSnapshot(
            activeAlerts: [alert("am-1", "Grafana"), alert("prom:a:x", "Prometheus")],
            rules: []
        )
        let failedGrafana = AlertsSnapshot(activeAlerts: [], rules: [], failedSources: ["Grafana"])
        XCTAssertEqual(failedGrafana.carryingForward(from: previous).activeAlerts.map(\.id), ["am-1"])

        let complete = AlertsSnapshot(activeAlerts: [], rules: [])
        XCTAssertTrue(complete.carryingForward(from: previous).activeAlerts.isEmpty)
    }

    @MainActor
    func testRemovingServerClearsNotificationBadgeAndSeenFiringIDs() async {
        let suiteName = "app.girafana.tests.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        let store = CredentialStore(service: suiteName, suiteName: suiteName, useKeychain: false)

        let prod = ServerProfile(name: "Production", baseURL: "https://prod.example.com", alertsEnabled: true)
        let lab = ServerProfile(name: "Homelab", baseURL: "https://lab.example.com", alertsEnabled: true)
        store.upsertServer(prod, token: "tok-prod", makeActive: true)
        store.upsertServer(lab, token: "tok-lab")
        store.saveNotificationPreferences(NotificationPreferences(enabled: true, notifyOnResolved: true))
        store.recordRelayShownPush(RelayShownPush(serverID: prod.id.uuidString, status: "firing", names: ["a1"], date: Date()))
        store.recordRelayShownPush(RelayShownPush(serverID: lab.id.uuidString, status: "firing", names: ["b1"], date: Date()))

        var recordedBadges: [Int] = []
        var removedDeliveredIDs: [[String]] = []
        var postedTitles: [String] = []
        var deliveredInCenter: [AlertNotificationManager.DeliveredNotificationInfo] = [
            .init(identifier: "notif-prod", serverID: prod.id.uuidString),
            .init(identifier: "notif-lab", serverID: lab.id.uuidString),
            .init(identifier: "notif-resolved", serverID: nil),
        ]

        let manager = AlertNotificationManager(
            store: store,
            fetchSettings: { .init(authorized: true, canBadge: true) },
            setBadgeCount: { recordedBadges.append($0) },
            fetchDeliveredNotifications: { deliveredInCenter },
            removeDeliveredNotifications: { ids in
                removedDeliveredIDs.append(ids)
                let idSet = Set(ids)
                deliveredInCenter.removeAll { idSet.contains($0.identifier) }
            },
            fetchRelayedAlerts: { RelayedAlerts() },
            postNotification: { _, title, _, _, _, _ in postedTitles.append(title) }
        )

        func makeAlert(_ id: String) -> GrafanaActiveAlert {
            GrafanaActiveAlert(
                id: id, name: id, summary: "", description: "", severity: .critical, state: "active",
                source: "Grafana", startsAt: nil, labels: [:], annotations: [:], generatorURL: nil
            )
        }

        await manager.processServerSnapshots([
            (server: prod, snapshot: AlertsSnapshot(activeAlerts: [makeAlert("a1"), makeAlert("a2")], rules: [])),
            (server: lab, snapshot: AlertsSnapshot(activeAlerts: [makeAlert("b1")], rules: [])),
        ], runID: manager.beginPoll(), announceNew: false)

        XCTAssertEqual(recordedBadges, [3])
        XCTAssertEqual(store.loadNotificationPreferences().seenFiringIDs.count, 3)

        // Removing prod immediately drops its alerts and relay history, and clears its delivered notification.
        store.removeServer(id: prod.id)
        XCTAssertEqual(store.loadNotificationPreferences().seenFiringIDs, ["\(lab.id.uuidString)::b1"])
        XCTAssertEqual(store.loadRelayShownPushes().map(\.serverID), [lab.id.uuidString])

        await manager.reconcileMonitoredServers()
        XCTAssertEqual(recordedBadges, [3, 1])
        XCTAssertEqual(removedDeliveredIDs.last, ["notif-prod"])

        // Removing the last remaining server clears the badge to 0 and clears all delivered notifications.
        store.removeServer(id: lab.id)
        XCTAssertTrue(store.loadNotificationPreferences().seenFiringIDs.isEmpty)
        XCTAssertTrue(store.loadRelayShownPushes().isEmpty)

        await manager.reconcileMonitoredServers()
        XCTAssertEqual(recordedBadges, [3, 1, 0])
        XCTAssertEqual(Set(removedDeliveredIDs.last ?? []), ["notif-lab", "notif-resolved"])
        XCTAssertTrue(postedTitles.isEmpty)
    }

    @MainActor
    func testProcessServerSnapshotsPrunesRemovedAndPreservesMutedHistoryWithoutFalseAlerts() async {
        let suiteName = "app.girafana.tests.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        let store = CredentialStore(service: suiteName, suiteName: suiteName, useKeychain: false)

        let deletedID = UUID()
        let deletedServer = ServerProfile(id: deletedID, name: "Removed", baseURL: "https://old.example.com", alertsEnabled: true)
        let unmonitored = ServerProfile(name: "Unmonitored", baseURL: "https://muted.example.com", alertsEnabled: false)
        let monitored = ServerProfile(name: "Monitored", baseURL: "https://live.example.com", alertsEnabled: true)
        store.upsertServer(unmonitored, token: "tok-u", makeActive: true)
        store.upsertServer(monitored, token: "tok-m")

        // Seed stale firing IDs from a deleted server, a muted server, and a monitored server.
        store.saveNotificationPreferences(NotificationPreferences(
            enabled: true,
            notifyOnResolved: true,
            lastCheckedAt: Date().addingTimeInterval(-300),
            seenFiringIDs: [
                "\(deletedID.uuidString)::ghost-1",
                "\(unmonitored.id.uuidString)::muted-1",
                "\(monitored.id.uuidString)::live-1",
                "\(monitored.id.uuidString)::live-2",
            ]
        ))

        var recordedBadges: [Int] = []
        var postedTitles: [String] = []
        let manager = AlertNotificationManager(
            store: store,
            fetchSettings: { .init(authorized: true, canBadge: true) },
            setBadgeCount: { recordedBadges.append($0) },
            fetchDeliveredNotifications: { [] },
            removeDeliveredNotifications: { _ in },
            fetchRelayedAlerts: { RelayedAlerts() },
            postNotification: { _, title, _, _, _, _ in postedTitles.append(title) }
        )

        func makeAlert(_ id: String) -> GrafanaActiveAlert {
            GrafanaActiveAlert(
                id: id, name: id, summary: "", description: "", severity: .critical, state: "active",
                source: "Grafana", startsAt: nil, labels: [:], annotations: [:], generatorURL: nil
            )
        }

        // Deleted server is pruned and ignored; muted server is excluded from the badge while
        // keeping its firing history; monitored server with partial failure retains its alerts.
        await manager.processServerSnapshots([
            (server: deletedServer, snapshot: AlertsSnapshot(activeAlerts: [makeAlert("ghost-1")], rules: [])),
            (server: monitored, snapshot: AlertsSnapshot(activeAlerts: [], rules: [], failedSources: ["Grafana"])),
        ], runID: manager.beginPoll(), announceNew: true)

        XCTAssertEqual(recordedBadges, [2])
        XCTAssertEqual(
            Set(store.loadNotificationPreferences().seenFiringIDs),
            ["\(unmonitored.id.uuidString)::muted-1", "\(monitored.id.uuidString)::live-1", "\(monitored.id.uuidString)::live-2"]
        )
        XCTAssertTrue(postedTitles.isEmpty, "Pruning removed/muted servers must not post resolved notifications")

        // Turning off alertsEnabled drops the server from the badge while preserving its history.
        var disabled = monitored
        disabled.alertsEnabled = false
        store.upsertServer(disabled, makeActive: false)
        await manager.reconcileMonitoredServers()
        XCTAssertEqual(recordedBadges, [2, 0])

        // Re-enabling alertsEnabled does not re-announce live-1 (still firing), and reports live-2 resolved.
        var reenabled = disabled
        reenabled.alertsEnabled = true
        store.upsertServer(reenabled, makeActive: false)
        await manager.processServerSnapshots([
            (server: reenabled, snapshot: AlertsSnapshot(activeAlerts: [makeAlert("live-1")], rules: [])),
        ], runID: manager.beginPoll(), announceNew: true)

        XCTAssertEqual(recordedBadges, [2, 0, 1])
        XCTAssertEqual(postedTitles, ["Alert Resolved"])
    }

    @MainActor
    func testCancelledOrSupersededPollDoesNotResurrectRemovedAlertsOrOverwriteNewerPoll() async {
        let suiteName = "app.girafana.tests.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        let store = CredentialStore(service: suiteName, suiteName: suiteName, useKeychain: false)

        let serverA = ServerProfile(name: "Server A", baseURL: "https://a.example.com", alertsEnabled: true)
        let serverB = ServerProfile(name: "Server B", baseURL: "https://b.example.com", alertsEnabled: true)
        store.upsertServer(serverA, token: "tok-a", makeActive: true)
        store.upsertServer(serverB, token: "tok-b")
        store.saveNotificationPreferences(NotificationPreferences(
            enabled: true,
            notifyOnResolved: true,
            lastCheckedAt: Date().addingTimeInterval(-300),
            seenFiringIDs: ["\(serverB.id.uuidString)::b1"]
        ))

        func makeAlert(_ id: String) -> GrafanaActiveAlert {
            GrafanaActiveAlert(
                id: id, name: id, summary: "", description: "", severity: .critical, state: "active",
                source: "Grafana", startsAt: nil, labels: [:], annotations: [:], generatorURL: nil
            )
        }

        let settingsGate = AlertTestGate<AlertNotificationManager.NotificationDeliverySettings>()
        var pauseNextSettingsFetch = true
        var recordedBadges: [Int] = []
        var postedTitles: [String] = []

        let manager = AlertNotificationManager(
            store: store,
            fetchSettings: {
                if pauseNextSettingsFetch {
                    pauseNextSettingsFetch = false
                    return await settingsGate.pause()
                }
                return .init(authorized: true, canBadge: true)
            },
            setBadgeCount: { recordedBadges.append($0) },
            fetchDeliveredNotifications: { [] },
            removeDeliveredNotifications: { _ in },
            fetchRelayedAlerts: { RelayedAlerts() },
            postNotification: { _, title, _, _, _, _ in postedTitles.append(title) }
        )

        // Part 1: Cancelled poll for A and B must not post A's alert or overwrite a newer poll for B.
        let cancelledPoll = Task { @MainActor in
            await manager.processServerSnapshots([
                (server: serverA, snapshot: AlertsSnapshot(activeAlerts: [makeAlert("a1")], rules: [])),
                (server: serverB, snapshot: AlertsSnapshot(activeAlerts: [makeAlert("b1")], rules: [])),
            ], runID: manager.beginPoll(), announceNew: true)
        }
        await settingsGate.waitUntilPaused()

        cancelledPoll.cancel()
        store.removeServer(id: serverA.id)
        await manager.reconcileMonitoredServers()
        await manager.processServerSnapshots([
            (server: serverB, snapshot: AlertsSnapshot(activeAlerts: [makeAlert("b1"), makeAlert("b2")], rules: [])),
        ], runID: manager.beginPoll(), announceNew: false)

        settingsGate.resume(returning: .init(authorized: true, canBadge: true))
        await cancelledPoll.value

        XCTAssertTrue(postedTitles.isEmpty, "Cancelled poll must not post alerts for deleted server A")
        XCTAssertEqual(
            Set(store.loadNotificationPreferences().seenFiringIDs),
            ["\(serverB.id.uuidString)::b1", "\(serverB.id.uuidString)::b2"]
        )
        XCTAssertEqual(recordedBadges.last, 2)

        // A foreground poll clears B while the older background poll is still waiting for A.
        store.upsertServer(serverA, token: "tok-a")
        let fetchGate = AlertTestGate<Void>()
        let olderRunID = manager.beginPoll()
        let olderPoll = Task { @MainActor in
            await fetchGate.pause()
            await manager.processServerSnapshots([
                (server: serverA, snapshot: AlertsSnapshot(activeAlerts: [makeAlert("a2")], rules: [])),
                (server: serverB, snapshot: AlertsSnapshot(activeAlerts: [makeAlert("stale")], rules: [])),
            ], runID: olderRunID, announceNew: false)
        }
        await fetchGate.waitUntilPaused()

        await manager.processServerSnapshots([
            (server: serverB, snapshot: AlertsSnapshot(activeAlerts: [], rules: [])),
        ], runID: manager.beginPoll(), announceNew: false)

        fetchGate.resume(returning: ())
        await olderPoll.value

        XCTAssertTrue(postedTitles.isEmpty, "Superseded poll must not post stale alerts or false resolves")
        XCTAssertEqual(store.loadNotificationPreferences().seenFiringIDs, ["\(serverA.id.uuidString)::a2"])
        XCTAssertEqual(recordedBadges.last, 1)
    }

    @MainActor
    func testCancelledPostLeavesOtherServersAlertsAvailableForTheNextPoll() async {
        let suiteName = "app.girafana.tests.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        let store = CredentialStore(service: suiteName, suiteName: suiteName, useKeychain: false)
        let serverA = ServerProfile(name: "Server A", baseURL: "https://a.example.com", alertsEnabled: true)
        let serverB = ServerProfile(name: "Server B", baseURL: "https://b.example.com", alertsEnabled: true)
        store.upsertServer(serverA)
        store.upsertServer(serverB)
        store.saveNotificationPreferences(.init(enabled: true, lastCheckedAt: .distantPast))

        let postGate = AlertTestGate<Void>()
        var delivered: [UUID] = []
        var badge = 0
        let manager = AlertNotificationManager(
            store: store,
            fetchSettings: { .init(authorized: true, canBadge: true) },
            setBadgeCount: { badge = $0 },
            fetchRelayedAlerts: { RelayedAlerts() },
            postNotification: { _, _, _, _, serverID, _ in
                if serverID == serverA.id {
                    await postGate.pause()
                    try Task.checkCancellation()
                }
                if let serverID { delivered.append(serverID) }
            }
        )
        let a = alertSnapshot("a")
        let b = alertSnapshot("b")
        let cancelled = Task {
            await manager.processServerSnapshots([(serverA, a), (serverB, b)], runID: manager.beginPoll())
        }
        await postGate.waitUntilPaused()

        XCTAssertTrue(store.loadNotificationPreferences().seenFiringIDs.isEmpty)
        cancelled.cancel()
        await Task.detached {
            store.applySyncedServers([serverB], removedIDs: [serverA.id])
        }.value
        postGate.resume(returning: ())
        await cancelled.value

        await manager.processServerSnapshots([(serverB, b)], runID: manager.beginPoll(), announceNew: false)
        XCTAssertTrue(store.loadNotificationPreferences().seenFiringIDs.isEmpty)
        await manager.processServerSnapshots([(serverB, b)], runID: manager.beginPoll())
        XCTAssertEqual(delivered, [serverB.id])
        XCTAssertEqual(store.loadNotificationPreferences().seenFiringIDs, ["\(serverB.id.uuidString)::b"])
        XCTAssertEqual(badge, 1)
    }

    @MainActor
    func testSuccessivePollsDoNotDuplicateAnInFlightPostOrAnnounceAResolvedAlert() async {
        let suiteName = "app.girafana.tests.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        let store = CredentialStore(service: suiteName, suiteName: suiteName, useKeychain: false)
        let server = ServerProfile(name: "Grafana", baseURL: "https://grafana.example.com", alertsEnabled: true)
        store.upsertServer(server)
        store.saveNotificationPreferences(.init(enabled: true, lastCheckedAt: .distantPast))

        let postGate = AlertTestGate<Void>()
        var posted: [String] = []
        var badge = 0
        let manager = AlertNotificationManager(
            store: store,
            fetchSettings: { .init(authorized: true, canBadge: true) },
            setBadgeCount: { badge = $0 },
            fetchRelayedAlerts: { RelayedAlerts() },
            postNotification: { id, _, _, _, _, _ in
                posted.append(id)
                if posted.count == 1 { await postGate.pause() }
            }
        )
        let both = alertSnapshot("first", "second")
        let first = alertSnapshot("first")
        let oldPoll = Task {
            await manager.processServerSnapshots([(server, both)], runID: manager.beginPoll())
        }
        await postGate.waitUntilPaused()

        await manager.processServerSnapshots([(server, first)], runID: manager.beginPoll())
        XCTAssertEqual(badge, 1)
        postGate.resume(returning: ())
        await oldPoll.value

        let key = "\(server.id.uuidString)::first"
        XCTAssertEqual(posted, ["alert-fire-\(key)"])
        XCTAssertEqual(store.loadNotificationPreferences().seenFiringIDs, [key])
        XCTAssertEqual(badge, 1)
    }

    @MainActor
    func testReviewResolvedNoticeSurvivesNewerPollDuringFiringPost() async {
        let suiteName = "app.girafana.tests.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        let store = CredentialStore(service: suiteName, suiteName: suiteName, useKeychain: false)
        let server = ServerProfile(name: "Grafana", baseURL: "https://grafana.example.com", alertsEnabled: true)
        store.upsertServer(server)
        let x = "\(server.id.uuidString)::x"
        let z = "\(server.id.uuidString)::z"
        store.saveNotificationPreferences(.init(enabled: true, lastCheckedAt: .distantPast, seenFiringIDs: [x]))

        let postGate = AlertTestGate<Void>()
        var posted: [String] = []
        let manager = AlertNotificationManager(
            store: store,
            fetchSettings: { .init(authorized: true, canBadge: true) },
            setBadgeCount: { _ in },
            removeDeliveredNotifications: { _ in },
            fetchRelayedAlerts: { RelayedAlerts() },
            postNotification: { id, title, _, _, _, _ in
                if id == "alert-fire-\(z)" && !posted.contains(id) { await postGate.pause() }
                posted.append(id.hasPrefix("alert-resolved-") ? title : id)
            }
        )

        // Poll A sees x resolve and z fire, and stalls while posting z.
        let pollA = Task {
            await manager.processServerSnapshots([(server, alertSnapshot("z"))], runID: manager.beginPoll())
        }
        await postGate.waitUntilPaused()

        // Poll B commits the same state while A's post is still in flight.
        await manager.processServerSnapshots([(server, alertSnapshot("z"))], runID: manager.beginPoll())
        postGate.resume(returning: ())
        await pollA.value

        XCTAssertEqual(posted.filter { $0 == "Alert Resolved" }.count, 1)
        XCTAssertEqual(posted.filter { $0 == "alert-fire-\(z)" }.count, 1)
        XCTAssertEqual(posted.count, 2)
        XCTAssertEqual(store.loadNotificationPreferences().seenFiringIDs, [z])

        // Nothing is left to announce afterwards.
        await manager.processServerSnapshots([(server, alertSnapshot("z"))], runID: manager.beginPoll())
        XCTAssertEqual(posted.count, 2)
    }

    @MainActor
    func testReviewResolvedNoticeSurvivesCancelledPollDuringFiringPost() async {
        let suiteName = "app.girafana.tests.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        let store = CredentialStore(service: suiteName, suiteName: suiteName, useKeychain: false)
        let server = ServerProfile(name: "Grafana", baseURL: "https://grafana.example.com", alertsEnabled: true)
        store.upsertServer(server)
        let x = "\(server.id.uuidString)::x"
        let z = "\(server.id.uuidString)::z"
        store.saveNotificationPreferences(.init(enabled: true, lastCheckedAt: .distantPast, seenFiringIDs: [x]))

        let postGate = AlertTestGate<Void>()
        var stallFirePost = true
        var posted: [String] = []
        let manager = AlertNotificationManager(
            store: store,
            fetchSettings: { .init(authorized: true, canBadge: true) },
            setBadgeCount: { _ in },
            removeDeliveredNotifications: { _ in },
            fetchRelayedAlerts: { RelayedAlerts() },
            postNotification: { id, title, _, _, _, _ in
                if id == "alert-fire-\(z)" && stallFirePost {
                    stallFirePost = false
                    await postGate.pause()
                }
                posted.append(id.hasPrefix("alert-resolved-") ? title : id)
            }
        )

        // A pull-to-refresh cancels poll A while it posts z; A must not take x's notice with it.
        let pollA = Task {
            await manager.processServerSnapshots([(server, alertSnapshot("z"))], runID: manager.beginPoll())
        }
        await postGate.waitUntilPaused()
        pollA.cancel()
        postGate.resume(returning: ())
        await pollA.value

        XCTAssertEqual(posted, ["alert-fire-\(z)"], "The cancelled poll posts no resolved notice itself")
        XCTAssertEqual(store.loadNotificationPreferences().seenFiringIDs, [z])

        // The refresh that replaced it announces x once.
        await manager.processServerSnapshots([(server, alertSnapshot("z"))], runID: manager.beginPoll())
        XCTAssertEqual(posted, ["alert-fire-\(z)", "Alert Resolved"])

        await manager.processServerSnapshots([(server, alertSnapshot("z"))], runID: manager.beginPoll())
        XCTAssertEqual(posted, ["alert-fire-\(z)", "Alert Resolved"])
    }

    @MainActor
    func testReviewPendingResolvedNoticeIsDroppedWhenResolvedNoticesAreTurnedOff() async {
        let suiteName = "app.girafana.tests.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        let store = CredentialStore(service: suiteName, suiteName: suiteName, useKeychain: false)
        let server = ServerProfile(name: "Grafana", baseURL: "https://grafana.example.com", alertsEnabled: true)
        store.upsertServer(server)
        let x = "\(server.id.uuidString)::x"
        let z = "\(server.id.uuidString)::z"
        store.saveNotificationPreferences(.init(enabled: true, lastCheckedAt: .distantPast, seenFiringIDs: [x]))

        let postGate = AlertTestGate<Void>()
        var stallFirePost = true
        var posted: [String] = []
        let manager = AlertNotificationManager(
            store: store,
            fetchSettings: { .init(authorized: true, canBadge: true) },
            setBadgeCount: { _ in },
            removeDeliveredNotifications: { _ in },
            fetchRelayedAlerts: { RelayedAlerts() },
            postNotification: { id, title, _, _, _, _ in
                if id == "alert-fire-\(z)" && stallFirePost {
                    stallFirePost = false
                    await postGate.pause()
                }
                posted.append(id.hasPrefix("alert-resolved-") ? title : id)
            }
        )

        // Poll A is cancelled while it posts z, so x's resolve stays pending.
        let pollA = Task {
            await manager.processServerSnapshots([(server, alertSnapshot("z"))], runID: manager.beginPoll())
        }
        await postGate.waitUntilPaused()
        pollA.cancel()
        postGate.resume(returning: ())
        await pollA.value
        XCTAssertEqual(posted, ["alert-fire-\(z)"])

        // Resolved notices go off and on again between polls; the old resolve isn't announced later.
        manager.setNotifyOnResolved(false)
        manager.setNotifyOnResolved(true)

        await manager.processServerSnapshots([(server, alertSnapshot("z"))], runID: manager.beginPoll())
        XCTAssertEqual(posted, ["alert-fire-\(z)"])
    }

    @MainActor
    func testReviewResolvedNoticeSurvivesRefreshThatRunsDuringCancelledFiringPost() async {
        let suiteName = "app.girafana.tests.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        let store = CredentialStore(service: suiteName, suiteName: suiteName, useKeychain: false)
        let server = ServerProfile(name: "Grafana", baseURL: "https://grafana.example.com", alertsEnabled: true)
        store.upsertServer(server)
        let x = "\(server.id.uuidString)::x"
        let z = "\(server.id.uuidString)::z"
        store.saveNotificationPreferences(.init(enabled: true, lastCheckedAt: .distantPast, seenFiringIDs: [x]))

        let postGate = AlertTestGate<Void>()
        var stallFirePost = true
        var posted: [String] = []
        let manager = AlertNotificationManager(
            store: store,
            fetchSettings: { .init(authorized: true, canBadge: true) },
            setBadgeCount: { _ in },
            removeDeliveredNotifications: { _ in },
            fetchRelayedAlerts: { RelayedAlerts() },
            postNotification: { id, title, _, _, _, _ in
                if id == "alert-fire-\(z)" && stallFirePost {
                    stallFirePost = false
                    await postGate.pause()
                    try Task.checkCancellation()
                }
                posted.append(id.hasPrefix("alert-resolved-") ? title : id)
            }
        )

        let pollA = Task {
            await manager.processServerSnapshots([(server, alertSnapshot("z"))], runID: manager.beginPoll())
        }
        await postGate.waitUntilPaused()
        pollA.cancel()

        // The replacing refresh runs to the end while A's cancelled post is still in flight.
        await manager.processServerSnapshots([(server, alertSnapshot("z"))], runID: manager.beginPoll())
        XCTAssertEqual(posted, ["Alert Resolved"])

        postGate.resume(returning: ())
        await pollA.value
        XCTAssertEqual(posted, ["Alert Resolved"], "A's post was cancelled, so z waits for the next poll")

        await manager.processServerSnapshots([(server, alertSnapshot("z"))], runID: manager.beginPoll())
        XCTAssertEqual(posted, ["Alert Resolved", "alert-fire-\(z)"])
        XCTAssertEqual(store.loadNotificationPreferences().seenFiringIDs, [z])
    }

    @MainActor
    func testReviewInFlightFiringPostIsWithdrawnWhenNewerPollResolvesIt() async {
        let suiteName = "app.girafana.tests.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        let store = CredentialStore(service: suiteName, suiteName: suiteName, useKeychain: false)
        let server = ServerProfile(name: "Grafana", baseURL: "https://grafana.example.com", alertsEnabled: true)
        store.upsertServer(server)
        store.saveNotificationPreferences(.init(enabled: true, lastCheckedAt: .distantPast))
        let z = "\(server.id.uuidString)::z"

        let postGate = AlertTestGate<Void>()
        var posted: [String] = []
        var removed: [[String]] = []
        var badge = -1
        let manager = AlertNotificationManager(
            store: store,
            fetchSettings: { .init(authorized: true, canBadge: true) },
            setBadgeCount: { badge = $0 },
            removeDeliveredNotifications: { removed.append($0) },
            fetchRelayedAlerts: { RelayedAlerts() },
            postNotification: { id, _, _, _, _, _ in
                if posted.isEmpty { await postGate.pause() }
                posted.append(id)
            }
        )

        let pollA = Task {
            await manager.processServerSnapshots([(server, alertSnapshot("z"))], runID: manager.beginPoll())
        }
        await postGate.waitUntilPaused()

        // A newer poll sees z resolve before A's banner is delivered.
        await manager.processServerSnapshots([(server, alertSnapshot())], runID: manager.beginPoll())
        XCTAssertTrue(removed.isEmpty)
        postGate.resume(returning: ())
        await pollA.value

        XCTAssertEqual(posted, ["alert-fire-\(z)"], "z was never seen, so it gets no resolved notice")
        XCTAssertEqual(removed, [["alert-fire-\(z)"]])
        XCTAssertTrue(store.loadNotificationPreferences().seenFiringIDs.isEmpty)
        XCTAssertEqual(badge, 0)
    }

    @MainActor
    func testReconcileDoesNotRemoveServerRestoredByDetachedSyncDuringBadgeUpdate() async {
        let suiteName = "app.girafana.tests.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        let store = CredentialStore(service: suiteName, suiteName: suiteName, useKeychain: false)
        let restored = ServerProfile(name: "Restored", baseURL: "https://restored.example.com", alertsEnabled: true)
        let active = ServerProfile(name: "Active", baseURL: "https://active.example.com", alertsEnabled: true)
        let removedID = UUID()
        store.upsertServer(active, makeActive: true)
        store.saveNotificationPreferences(.init(enabled: true))

        let badgeGate = AlertTestGate<Void>()
        var removed: [[String]] = []
        var recordedBadges: [Int] = []
        let manager = AlertNotificationManager(
            store: store,
            fetchSettings: { .init(authorized: true, canBadge: true) },
            setBadgeCount: { count in
                recordedBadges.append(count)
                if recordedBadges.count == 1 { await badgeGate.pause() }
            },
            fetchDeliveredNotifications: { [
                .init(identifier: "push-restored", serverID: restored.id.uuidString),
                .init(identifier: "push-removed", serverID: removedID.uuidString),
            ] },
            removeDeliveredNotifications: { removed.append($0) }
        )
        let reconcile = Task { await manager.reconcileMonitoredServers() }
        await badgeGate.waitUntilPaused()

        // Publish new firing history while the badge update is suspended, then apply the
        // detached cloud merge while reconciliation still has an earlier delivered list.
        let firingKey = "\(active.id.uuidString)::new"
        let checkedAt = Date()
        store.updateNotificationPreferences {
            $0.seenFiringIDs = ["\(removedID.uuidString)::old", firingKey]
            $0.lastCheckedAt = checkedAt
            $0.notifyOnResolved = false
        }
        await Task.detached {
            store.applySyncedServers([active, restored], removedIDs: [removedID])
        }.value
        store.recordRelayShownPush(.init(serverID: restored.id.uuidString, status: "firing", names: ["DiskFull"], date: checkedAt))
        store.recordRelayShownPush(.init(serverID: removedID.uuidString, status: "firing", names: ["OldAlert"], date: checkedAt))
        badgeGate.resume(returning: ())
        await reconcile.value

        XCTAssertEqual(removed, [["push-removed"]])
        XCTAssertEqual(store.loadRelayShownPushes().map(\.serverID), [restored.id.uuidString])
        XCTAssertEqual(store.loadNotificationPreferences(), .init(
            enabled: true, notifyOnResolved: false, lastCheckedAt: checkedAt, seenFiringIDs: [firingKey]
        ))
        XCTAssertEqual(recordedBadges, [0, 1])
    }

    func testRelayHistoryPrunesLegacyAndIndividualKeychainRecords() throws {
        let suiteName = "app.girafana.tests.\(UUID().uuidString)"
        let store = CredentialStore(service: suiteName, suiteName: suiteName)
        let writer = CredentialStore(service: suiteName, suiteName: "\(suiteName).writer")
        defer {
            store.clearAll()
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
            UserDefaults.standard.removePersistentDomain(forName: "\(suiteName).writer")
        }

        let date = Date()
        let removed = RelayShownPush(serverID: UUID().uuidString, status: "firing", names: ["old"], date: date)
        let kept = RelayShownPush(
            serverID: UUID().uuidString, status: "firing", names: ["legacy"], date: date.addingTimeInterval(1)
        )
        let new = RelayShownPush(serverID: kept.serverID, status: "firing", names: ["new"], date: date.addingTimeInterval(2))
        let legacyItem: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: suiteName,
            kSecAttrAccount as String: "girafana-relay-shown-v1",
            kSecValueData as String: try JSONEncoder().encode([removed, kept]),
        ]
        XCTAssertEqual(SecItemAdd(legacyItem as CFDictionary, nil), errSecSuccess)

        writer.recordRelayShownPush(removed)
        writer.recordRelayShownPush(new)
        // `removed` is both in the legacy array and recorded on its own; it's read once.
        XCTAssertEqual(store.loadRelayShownPushes(), [removed, kept, new])
        store.pruneRelayShownPushes(keepingServerIDs: [kept.serverID])
        XCTAssertEqual(store.loadRelayShownPushes(), [kept, new])
    }

    func testRelayHistoryMigratesLegacyArrayAndDeletesUndecodableItems() throws {
        let suiteName = "app.girafana.tests.\(UUID().uuidString)"
        let store = CredentialStore(service: suiteName, suiteName: suiteName)
        defer {
            store.clearAll()
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
        }
        func itemExists(_ account: String) -> Bool {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: suiteName,
                kSecAttrAccount as String: account,
            ]
            return SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess
        }

        let legacyAccount = "girafana-relay-shown-v1"
        let fresh = RelayShownPush(serverID: UUID().uuidString, status: "firing", names: ["fresh"], date: Date())
        let stale = RelayShownPush(
            serverID: fresh.serverID, status: "firing", names: ["stale"], date: Date().addingTimeInterval(-3 * 24 * 3600)
        )
        func addLegacy(_ pushes: [RelayShownPush]) throws {
            let item: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: suiteName,
                kSecAttrAccount as String: legacyAccount,
                kSecValueData as String: try JSONEncoder().encode(pushes),
            ]
            XCTAssertEqual(SecItemAdd(item as CFDictionary, nil), errSecSuccess)
        }

        // The legacy array moves to one item per entry, so its age can't make history disappear.
        let older = RelayShownPush(
            serverID: fresh.serverID, status: "resolved", names: ["older"], date: Date().addingTimeInterval(-3600)
        )
        try addLegacy([stale, older, fresh])
        XCTAssertEqual(store.loadRelayShownPushes(), [older, fresh])
        XCTAssertFalse(itemExists(legacyAccount))
        XCTAssertEqual(store.loadRelayShownPushes(), [older, fresh], "Migrated entries are still read")

        // Migrating the same entries again (a retry after a partial copy, or the extension at the
        // same time) adds no duplicates, not even in the Keychain.
        func historyItemCount() -> Int {
            var result: AnyObject?
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: suiteName,
                kSecAttrGeneric as String: Data(legacyAccount.utf8),
                kSecReturnAttributes as String: true,
                kSecMatchLimit as String: kSecMatchLimitAll,
            ]
            guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return 0 }
            return (result as? [[String: Any]])?.count ?? 0
        }
        XCTAssertEqual(historyItemCount(), 3)
        try addLegacy([older, fresh])
        XCTAssertEqual(store.loadRelayShownPushes(), [older, fresh])
        XCTAssertEqual(historyItemCount(), 3)
        store.recordRelayShownPush(fresh)
        XCTAssertEqual(store.loadRelayShownPushes(), [older, fresh])

        // An old entry that no longer counts is still kept until normal pruning ages it out.
        store.clearAll()
        try addLegacy([stale])
        XCTAssertEqual(store.loadRelayShownPushes(), [stale])
        XCTAssertFalse(itemExists(legacyAccount))

        // A legacy array that can't be read is deleted.
        store.clearAll()
        XCTAssertEqual(SecItemAdd([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: suiteName,
            kSecAttrAccount as String: legacyAccount,
            kSecValueData as String: Data("not json".utf8),
        ] as CFDictionary, nil), errSecSuccess)
        XCTAssertEqual(store.loadRelayShownPushes(), [])
        XCTAssertFalse(itemExists(legacyAccount))

        // An individual item that cannot be decoded is deleted when history is cleaned up.
        store.clearAll()
        let brokenAccount = "\(legacyAccount).broken"
        let broken: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: suiteName,
            kSecAttrAccount as String: brokenAccount,
            kSecAttrGeneric as String: Data(legacyAccount.utf8),
            kSecValueData as String: Data("not json".utf8),
        ]
        XCTAssertEqual(SecItemAdd(broken as CFDictionary, nil), errSecSuccess)
        store.recordRelayShownPush(fresh)
        XCTAssertFalse(itemExists(brokenAccount))
        XCTAssertEqual(store.loadRelayShownPushes(), [fresh])
    }

    func testClearAllAndSyncedRemovalPruneSeenFiringIDs() {
        let suiteName = "app.girafana.tests.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        let store = CredentialStore(service: suiteName, suiteName: suiteName, useKeychain: false)

        let prod = ServerProfile(name: "Production", baseURL: "https://prod.example.com", alertsEnabled: true)
        let staging = ServerProfile(name: "Staging", baseURL: "https://staging.example.com", alertsEnabled: true)
        store.upsertServer(prod, token: "a", makeActive: true)
        store.upsertServer(staging, token: "b")
        store.saveNotificationPreferences(NotificationPreferences(
            enabled: true,
            notifyOnResolved: false,
            lastCheckedAt: Date(),
            seenFiringIDs: ["\(prod.id.uuidString)::p1", "\(staging.id.uuidString)::s1"]
        ))

        // Removing prod via iCloud sync drops prod's firing IDs while keeping staging's.
        store.applySyncedServers([staging], removedIDs: [prod.id])
        XCTAssertEqual(store.loadNotificationPreferences().seenFiringIDs, ["\(staging.id.uuidString)::s1"])

        // clearAll clears seenFiringIDs and lastCheckedAt while preserving user notification preferences.
        store.clearAll()
        let prefs = store.loadNotificationPreferences()
        XCTAssertTrue(prefs.enabled)
        XCTAssertFalse(prefs.notifyOnResolved)
        XCTAssertNil(prefs.lastCheckedAt)
        XCTAssertTrue(prefs.seenFiringIDs.isEmpty)
    }

    @MainActor
    func testOrderedDashboardsPutsFavoritesFirstAndMatchesRotationPlaylist() {
        let state = AppState()
        let alpha = DashboardSummary(uid: "alpha", title: "Alpha")
        let beta = DashboardSummary(uid: "beta", title: "Beta")
        let gamma = DashboardSummary(uid: "gamma", title: "Gamma")
        let delta = DashboardSummary(uid: "delta", title: "Delta")
        state.dashboards = [alpha, beta, gamma, delta]
        state.favorites = ["gamma", "beta"]

        XCTAssertEqual(state.orderedDashboards.map(\.uid), ["beta", "gamma", "alpha", "delta"])

        state.rotationPrefs.scope = .all
        XCTAssertEqual(state.rotationPlaylist.map(\.uid), ["beta", "gamma", "alpha", "delta"])

        state.rotationPrefs.scope = .favorites
        XCTAssertEqual(state.rotationPlaylist.map(\.uid), ["beta", "gamma"])
    }

    @MainActor
    func testDashboardCacheStoresEvictsAndClearsByServer() {
        let state = AppState()
        let serverA = UUID()
        let serverB = UUID()
        state.activeServerID = serverA

        func makeSnapshot(uid: String, serverID: UUID) -> CachedDashboardState {
            CachedDashboardState(
                serverID: serverID,
                dashboardUID: uid,
                document: DashboardDocument(uid: uid, title: uid, tags: nil, panels: nil, templating: nil),
                panelData: [:],
                variableValues: ["env": "prod"],
                dynamicVariableOptions: [:],
                timeRange: .h6,
                loadDurationMs: 42,
                updatedAt: Date()
            )
        }

        // Fill past the 10-entry LRU limit; re-caching d0 keeps it alive while d1 gets evicted.
        for i in 0..<10 {
            state.cacheDashboard(makeSnapshot(uid: "d\(i)", serverID: serverA))
        }
        state.cacheDashboard(makeSnapshot(uid: "d0", serverID: serverA))
        state.cacheDashboard(makeSnapshot(uid: "d10", serverID: serverA))

        XCTAssertNotNil(state.cachedDashboard(for: "d0", serverID: serverA))
        XCTAssertNil(state.cachedDashboard(for: "d1", serverID: serverA))
        XCTAssertNotNil(state.cachedDashboard(for: "d10", serverID: serverA))

        // Server-scoped clear removes only that server's snapshots.
        state.cacheDashboard(makeSnapshot(uid: "other", serverID: serverB))
        state.clearDashboardCache(for: serverA)
        XCTAssertNil(state.cachedDashboard(for: "d10", serverID: serverA))
        XCTAssertNotNil(state.cachedDashboard(for: "other", serverID: serverB))

        state.clearDashboardCache()
        XCTAssertNil(state.cachedDashboard(for: "other", serverID: serverB))
    }

    #if os(iOS)
    @MainActor
    func testBackgroundRefreshRunsAndExpiresOffMainThread() async {
        let queue = DispatchQueue(label: "app.girafana.tests.bgrefresh")

        // 1. Normal completion launched from a background queue (matching BGTaskScheduler using: nil).
        let successTask = FakeBackgroundRefreshTask()
        let completed = XCTestExpectation(description: "Background refresh completed")
        successTask.onComplete = { _ in completed.fulfill() }

        let launchedOnBackground = XCTestExpectation(description: "Launch ran off main thread")
        let ranRefreshOnMain = XCTestExpectation(description: "Refresh ran on MainActor")
        queue.async {
            XCTAssertFalse(Thread.isMainThread)
            AlertNotificationManager.startBackgroundRefresh(successTask) {
                MainActor.assertIsolated()
                ranRefreshOnMain.fulfill()
                return true
            }
            launchedOnBackground.fulfill()
        }

        await fulfillment(of: [launchedOnBackground, ranRefreshOnMain, completed], timeout: 5)
        XCTAssertTrue(successTask.hadExpirationHandlerAtCompletion)
        XCTAssertEqual(successTask.completionResults, [true])

        // 2. Expiration invoked from a background queue cancels in-flight work and reports failure.
        let expiringTask = FakeBackgroundRefreshTask()
        let started = XCTestExpectation(description: "Expiring refresh started")
        let cancelled = XCTestExpectation(description: "Expiring refresh observed cancellation")
        let expiredCompleted = XCTestExpectation(description: "Expiring refresh completed")
        expiringTask.onComplete = { _ in expiredCompleted.fulfill() }

        queue.async {
            XCTAssertFalse(Thread.isMainThread)
            AlertNotificationManager.startBackgroundRefresh(expiringTask) {
                started.fulfill()
                try? await Task.sleep(for: .seconds(10))
                if Task.isCancelled { cancelled.fulfill() }
                return true
            }
        }

        await fulfillment(of: [started], timeout: 5)
        let expiredOnBackground = XCTestExpectation(description: "Expiration ran off main thread")
        queue.async {
            XCTAssertFalse(Thread.isMainThread)
            expiringTask.expirationHandler?()
            expiredOnBackground.fulfill()
        }

        await fulfillment(of: [expiredOnBackground, cancelled, expiredCompleted], timeout: 5)
        XCTAssertEqual(expiringTask.completionResults, [false])
    }
    #endif

    func testPanelRenderDataCodableAndEquatableRoundTrip() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let samples: [PanelRenderData] = [
            .stat([StatItem(id: "s1", label: "CPU", formattedValue: "42%", rawValue: 42, color: .green, sparkline: [10, 20, 42])]),
            .gauge([GaugeItem(id: "g1", label: "Mem", formattedValue: "70%", rawValue: 70, minValue: 0, maxValue: 100, color: .yellow)]),
            .barGauge([GaugeItem(id: "b1", label: "Disk", formattedValue: "85%", rawValue: 85, minValue: 0, maxValue: 100, color: .red)]),
            .pieChart([PieSlice(id: "p1", label: "API", value: 120, formattedValue: "120")]),
            .timeSeries([TimeSeriesLine(id: "l1", name: "req/s", points: [TimeSeriesPoint(id: 0, date: now, value: 12.5)])], barStyle: false, unit: "reqps", decimals: 1),
            .table(columns: ["Host", "Status"], rows: [["web-1", "OK"]]),
            .logs([LogEntry(id: "log1", timestamp: now, line: "started", labels: ["level": "info"])]),
            .empty,
            .error("timeout"),
        ]

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970

        let encoded = try encoder.encode(samples)
        let decoded = try decoder.decode([PanelRenderData].self, from: encoded)
        XCTAssertEqual(decoded, samples)
    }

    func testDashboardCacheStorePersistsEvictsAndPrunesOnDisk() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("girafana-cache-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = DashboardCacheStore(directory: tempDir, maxDiskDashboards: 3)
        let serverA = UUID()
        let serverB = UUID()

        let catalog = CachedServerCatalog(
            serverID: serverA,
            dashboards: [DashboardSummary(uid: "d1", title: "Overview")],
            datasources: [DatasourceInfo(id: 1, uid: "prom", name: "Prometheus", type: "prometheus", isDefault: true)],
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        await store.saveCatalog(catalog)
        let loadedCatalog = await store.loadCatalog(for: serverA)
        XCTAssertEqual(loadedCatalog?.dashboards.map(\.uid), ["d1"])
        XCTAssertEqual(loadedCatalog?.datasources.map(\.uid), ["prom"])

        func makeSnapshot(uid: String, serverID: UUID) -> CachedDashboardState {
            CachedDashboardState(
                serverID: serverID,
                dashboardUID: uid,
                document: DashboardDocument(uid: uid, title: "Title \(uid)", tags: nil, panels: nil, templating: nil),
                panelData: [1: .stat([StatItem(id: "x", label: "Val", formattedValue: "99", rawValue: 99, color: .green)])],
                variableValues: ["env": "prod"],
                dynamicVariableOptions: ["env": ["prod", "staging"]],
                timeRange: .h6,
                loadDurationMs: 35,
                updatedAt: Date(timeIntervalSince1970: 1_700_000_000)
            )
        }

        // Save 4 snapshots with a 3-file disk cap (no sleeps — deterministic monotonic tie-breaker).
        for i in 0..<4 {
            await store.saveDashboard(makeSnapshot(uid: "d\(i)", serverID: serverA))
        }
        let recent = await store.loadRecentDashboards(for: serverA, limit: 10)
        XCTAssertEqual(recent.count, 3)
        XCTAssertEqual(recent.map(\.dashboardUID), ["d3", "d2", "d1"])

        // Server-scoped pruning removes serverB while preserving serverA.
        await store.saveDashboard(makeSnapshot(uid: "other", serverID: serverB))
        await store.prune(keepingServerIDs: [serverA])
        let removedB = await store.loadDashboard(uid: "other", serverID: serverB)
        XCTAssertNil(removedB)

        await store.clear(for: serverA)
        let clearedCatalog = await store.loadCatalog(for: serverA)
        XCTAssertNil(clearedCatalog)
    }

    @MainActor
    func testAppStateLoadsDashboardFromDiskCacheAndPromotesToMemory() async {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("girafana-appstate-cache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let diskStore = DashboardCacheStore(directory: tempDir, maxDiskDashboards: 20)
        let serverID = UUID()
        let snapshot = CachedDashboardState(
            serverID: serverID,
            dashboardUID: "disk-only",
            document: DashboardDocument(uid: "disk-only", title: "Disk Cached", tags: nil, panels: nil, templating: nil),
            panelData: [7: .empty],
            variableValues: [:],
            dynamicVariableOptions: [:],
            timeRange: .h1,
            loadDurationMs: 50,
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        await diskStore.saveDashboard(snapshot)

        let state = AppState(cacheStore: diskStore)
        state.activeServerID = serverID
        XCTAssertNil(state.cachedDashboard(for: "disk-only", serverID: serverID))

        let hydrated = await state.loadCachedDashboard(for: "disk-only", serverID: serverID)
        XCTAssertEqual(hydrated?.document.title, "Disk Cached")
        XCTAssertEqual(hydrated?.panelData, [7: .empty])
        XCTAssertNotNil(state.cachedDashboard(for: "disk-only", serverID: serverID))
    }

    @MainActor
    func testServerConnectionChangeInvalidatesRevisionAndCache() async {
        let suiteName = "app.girafana.tests.connrev.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("girafana-connrev-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let credStore = CredentialStore(service: suiteName, suiteName: suiteName, useKeychain: false)
        let diskStore = DashboardCacheStore(directory: tempDir, maxDiskDashboards: 20)
        let serverID = UUID()
        let initialProfile = ServerProfile(id: serverID, name: "Prod", baseURL: "https://old.example.com")
        let initialHeaders = [CustomHTTPHeader(name: "X-Proxy-Role", value: "viewer")]
        credStore.upsertServer(initialProfile, token: "glsa_old", customHeaders: initialHeaders, makeActive: true)

        let state = AppState(store: credStore, cacheStore: diskStore)
        let revBefore = state.connectionRevision(for: serverID)
        let oldHash = try! XCTUnwrap(state.resolvedConnectionHash(for: serverID))
        let oldSnapshot = CachedDashboardState(
            serverID: serverID,
            dashboardUID: "overview",
            document: DashboardDocument(uid: "overview", title: "Old Overview", tags: nil, panels: nil, templating: nil),
            panelData: [1: .stat([StatItem(id: "a", label: "RPS", formattedValue: "10", rawValue: 10, color: .green)])],
            variableValues: [:],
            dynamicVariableOptions: [:],
            timeRange: .h6,
            loadDurationMs: 25,
            updatedAt: Date()
        )
        state.cacheDashboard(oldSnapshot, expectedRevision: revBefore)
        XCTAssertNotNil(state.cachedDashboard(for: "overview", serverID: serverID))

        // Saving identical credentials/headers/endpoint must NOT wipe the cache or bump revision.
        var renamedOnly = initialProfile
        renamedOnly.name = "Prod Renamed"
        state.updateServerMetadata(renamedOnly, customHeaders: initialHeaders)
        XCTAssertEqual(state.connectionRevision(for: serverID), revBefore)
        XCTAssertNotNil(state.cachedDashboard(for: "overview", serverID: serverID))

        // Changing a proxy header under the SAME server UUID invalidates cache & revision immediately.
        let updatedHeaders = [CustomHTTPHeader(name: "X-Proxy-Role", value: "admin")]
        state.updateServerMetadata(renamedOnly, customHeaders: updatedHeaders)
        let revAfterHeader = state.connectionRevision(for: serverID)
        XCTAssertGreaterThan(revAfterHeader, revBefore)
        XCTAssertNil(state.cachedDashboard(for: "overview", serverID: serverID))
        let loadedAfterHeader = await state.loadCachedDashboard(for: "overview", serverID: serverID)
        XCTAssertNil(loadedAfterHeader)

        // Re-cache under updated headers, then change endpoint URL.
        state.cacheDashboard(oldSnapshot, expectedRevision: revAfterHeader)
        XCTAssertNotNil(state.cachedDashboard(for: "overview", serverID: serverID))
        var updatedProfile = renamedOnly
        updatedProfile.baseURL = "https://new.example.com"
        state.updateServerMetadata(updatedProfile)

        let revAfterURL = state.connectionRevision(for: serverID)
        XCTAssertGreaterThan(revAfterURL, revAfterHeader)
        XCTAssertNil(state.cachedDashboard(for: "overview", serverID: serverID))

        // A late in-flight save from an old connection revision must be rejected.
        state.cacheDashboard(oldSnapshot, expectedRevision: revBefore)
        XCTAssertNil(state.cachedDashboard(for: "overview", serverID: serverID))

        // Disk cache written under the old connection hash cannot be read under the new hash.
        await diskStore.saveDashboard(oldSnapshot, connectionHash: oldHash)
        let loadedAfterEdit = await state.loadCachedDashboard(for: "overview", serverID: serverID)
        XCTAssertNil(loadedAfterEdit)

        // Credential-only Keychain change (without profile change) invalidates cache on foreground check.
        state.cacheDashboard(oldSnapshot, expectedRevision: revAfterURL)
        XCTAssertNotNil(state.cachedDashboard(for: "overview", serverID: serverID))
        credStore.saveToken("glsa_rotated_via_icloud", for: serverID)
        await state.refreshActiveServerConnectionHashIfNeeded()
        XCTAssertGreaterThan(state.connectionRevision(for: serverID), revAfterURL)
        XCTAssertNil(state.cachedDashboard(for: "overview", serverID: serverID))
        let loadedAfterRotation = await state.loadCachedDashboard(for: "overview", serverID: serverID)
        XCTAssertNil(loadedAfterRotation)
    }

    func testDashboardCacheStoreFIFOOrderingAndCredentialHashIsolation() async {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("girafana-fifo-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = DashboardCacheStore(directory: tempDir, maxDiskDashboards: 20)
        let serverA = UUID()
        let serverB = UUID()

        func makeSnapshot(uid: String, title: String, serverID: UUID) -> CachedDashboardState {
            CachedDashboardState(
                serverID: serverID,
                dashboardUID: uid,
                document: DashboardDocument(uid: uid, title: title, tags: nil, panels: nil, templating: nil),
                panelData: [1: .empty],
                variableValues: [:],
                dynamicVariableOptions: [:],
                timeRange: .h6,
                loadDurationMs: 10,
                updatedAt: Date(timeIntervalSince1970: 1_700_000_000)
            )
        }

        // 1. Read before clear: synchronous enqueue save -> async read -> synchronous enqueue clear -> next read nil.
        store.enqueueSaveDashboard(makeSnapshot(uid: "d1", title: "BeforeClear", serverID: serverA), connectionHash: "h1")
        let readBeforeClear = await store.loadDashboard(uid: "d1", serverID: serverA, connectionHash: "h1")
        XCTAssertEqual(readBeforeClear?.document.title, "BeforeClear")
        store.enqueueClear(for: serverA)
        let readAfterClear = await store.loadDashboard(uid: "d1", serverID: serverA, connectionHash: "h1")
        XCTAssertNil(readAfterClear)

        // 2. Synchronous clear before newer save: FIFO guarantees clear does NOT delete the newer save.
        store.enqueueSaveDashboard(makeSnapshot(uid: "d1", title: "OldV1", serverID: serverA), connectionHash: "h1")
        store.enqueueClear(for: serverA)
        store.enqueueSaveDashboard(makeSnapshot(uid: "d1", title: "FreshV2", serverID: serverA), connectionHash: "h1")
        let afterClearThenSave = await store.loadDashboard(uid: "d1", serverID: serverA, connectionHash: "h1")
        XCTAssertEqual(afterClearThenSave?.document.title, "FreshV2")

        // 3. Prune before newer save: FIFO prunes old serverA files first, then preserves newer write.
        store.enqueueSaveDashboard(makeSnapshot(uid: "d-old", title: "Pruned", serverID: serverA), connectionHash: "h1")
        store.enqueuePrune(keepingServerIDs: [serverB])
        store.enqueueSaveDashboard(makeSnapshot(uid: "d-new", title: "ReAdded", serverID: serverA), connectionHash: "h2")
        let prunedOld = await store.loadDashboard(uid: "d-old", serverID: serverA, connectionHash: "h1")
        let keptNew = await store.loadDashboard(uid: "d-new", serverID: serverA, connectionHash: "h2")
        XCTAssertNil(prunedOld)
        XCTAssertEqual(keptNew?.document.title, "ReAdded")

        // 4. Global clear before newer save: clears prior files, then preserves subsequent save.
        store.enqueueSaveDashboard(makeSnapshot(uid: "d3", title: "BeforeSignOut", serverID: serverB), connectionHash: "hb1")
        store.enqueueClear(for: nil)
        store.enqueueSaveDashboard(makeSnapshot(uid: "d3", title: "AfterSignIn", serverID: serverB), connectionHash: "hb2")
        let oldAfterGlobal = await store.loadDashboard(uid: "d3", serverID: serverB, connectionHash: "hb1")
        let newAfterGlobal = await store.loadDashboard(uid: "d3", serverID: serverB, connectionHash: "hb2")
        XCTAssertNil(oldAfterGlobal)
        XCTAssertEqual(newAfterGlobal?.document.title, "AfterSignIn")

        // 5. Credential-hash isolation: two hashes for the same (serverID, uid) never cross-read.
        store.enqueueSaveDashboard(makeSnapshot(uid: "shared", title: "TokenOne", serverID: serverA), connectionHash: "hash-token-1")
        store.enqueueSaveDashboard(makeSnapshot(uid: "shared", title: "TokenTwo", serverID: serverA), connectionHash: "hash-token-2")
        let read1 = await store.loadDashboard(uid: "shared", serverID: serverA, connectionHash: "hash-token-1")
        let read2 = await store.loadDashboard(uid: "shared", serverID: serverA, connectionHash: "hash-token-2")
        let read3 = await store.loadDashboard(uid: "shared", serverID: serverA, connectionHash: "hash-token-3")
        XCTAssertEqual(read1?.document.title, "TokenOne")
        XCTAssertEqual(read2?.document.title, "TokenTwo")
        XCTAssertNil(read3)
    }

    func testDashboardCacheStoreEncryptsAtRestStripsLogsTextboxesAndCleansCorruptedFiles() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("girafana-sec-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = DashboardCacheStore(directory: tempDir, maxDiskDashboards: 10)
        let serverID = UUID()
        let lokiTablePanel = GrafanaPanel(
            id: 3,
            title: "Loki Table",
            description: nil,
            type: "table",
            datasource: DatasourceRef(type: "loki", uid: "loki-1"),
            targets: nil,
            fieldConfig: nil,
            options: nil,
            gridPos: nil,
            panels: nil
        )
        let doc = DashboardDocument(
            uid: "ops",
            title: "Sensitive Ops Dashboard",
            tags: nil,
            panels: [lokiTablePanel],
            templating: TemplatingSection(list: [
                TemplateVariable(
                    name: "query",
                    label: "Search",
                    type: "textbox",
                    query: .string("secret-textbox-query-default"),
                    includeAll: nil,
                    allValue: nil,
                    current: VariableCurrent(text: .string("secret-textbox-default"), value: .string("secret-textbox-default"))
                ),
                TemplateVariable(name: "env", label: "Env", type: "custom", query: .string("prod,staging"), includeAll: true, allValue: ".+", current: nil),
            ])
        )
        let snapshot = CachedDashboardState(
            serverID: serverID,
            dashboardUID: "ops",
            document: doc,
            panelData: [
                1: .stat([StatItem(id: "ok", label: "Up", formattedValue: "1", rawValue: 1, color: .green)]),
                2: .logs([LogEntry(id: "l1", timestamp: Date(timeIntervalSince1970: 1_700_000_000), line: "Authorization: Bearer glsa_secret_log_token", labels: ["level": "info"])]),
                3: .table(columns: ["Line"], rows: [["Authorization: Bearer glsa_loki_table_secret"]]),
            ],
            variableValues: ["query": "secret-search-filter", "env": "prod"],
            dynamicVariableOptions: [:],
            timeRange: .h6,
            loadDurationMs: 20,
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000),
            documentFetchedAt: Date(timeIntervalSince1970: 1_699_999_000)
        )

        let saved = await store.saveDashboard(snapshot, connectionHash: "h-sec")
        XCTAssertTrue(saved)

        // Raw bytes on disk must be encrypted (no plaintext title, token, or textbox filter) AND
        // filenames must use a keyed HMAC rather than embedding the unkeyed connectionHash.
        let files = try FileManager.default.contentsOfDirectory(at: tempDir, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.count, 1)
        let savedFilename = files[0].lastPathComponent
        XCTAssertFalse(savedFilename.contains("h-sec"))
        let rawBytes = try Data(contentsOf: files[0])
        let rawText = String(decoding: rawBytes, as: UTF8.self)
        XCTAssertFalse(rawText.contains("Sensitive Ops Dashboard"))
        XCTAssertFalse(rawText.contains("glsa_secret_log_token"))
        XCTAssertFalse(rawText.contains("glsa_loki_table_secret"))
        XCTAssertFalse(rawText.contains("secret-search-filter"))
        XCTAssertFalse(rawText.contains("secret-textbox-default"))
        XCTAssertFalse(rawText.contains("secret-textbox-query-default"))

        // Decoded snapshot retains non-log panels, custom variables, and documentFetchedAt, while
        // stripping raw log payloads AND Loki-backed table panels (flagging needsRevalidation) and
        // redacting textbox values in variableValues, current, and query.
        let loaded = await store.loadDashboard(uid: "ops", serverID: serverID, connectionHash: "h-sec")
        let decoded = try XCTUnwrap(loaded)
        XCTAssertNotNil(decoded.panelData[1])
        XCTAssertNil(decoded.panelData[2])
        XCTAssertNil(decoded.panelData[3])
        XCTAssertTrue(decoded.needsRevalidation)
        XCTAssertEqual(decoded.variableValues["env"], "prod")
        XCTAssertEqual(decoded.variableValues["query"], "")
        let textboxVar = decoded.document.templating?.list?.first(where: { $0.name == "query" })
        XCTAssertNil(textboxVar?.current)
        XCTAssertNil(textboxVar?.query)
        XCTAssertEqual(decoded.documentFetchedAt, Date(timeIntervalSince1970: 1_699_999_000))

        // Reopening a redacted snapshot must require a live document refetch without preserving
        // redacted empty textbox variables AND must block panel-only queries (e.g. time-range changes).
        let rehydratedState = DashboardRefreshState(initialSnapshot: decoded)
        XCTAssertFalse(rehydratedState.canRunPanelOnlyQuery(isStateAligned: true))
        let revalDecision = rehydratedState.evaluateFreshness(
            savedTimeRange: .h6,
            cachedTimeRange: decoded.timeRange,
            forceRefetch: false,
            isRotating: false,
            cacheFreshnessInterval: 30,
            documentRefreshInterval: 600,
            now: decoded.updatedAt.addingTimeInterval(5)
        )
        XCTAssertFalse(revalDecision.isFresh)
        XCTAssertTrue(revalDecision.needsDocumentFetch)
        XCTAssertFalse(revalDecision.preserveUserVariables)

        // A snapshot with ONLY a Loki-backed table panel (no .logs, no textbox) still strips & revalidates.
        let lokiTableOnlyDoc = DashboardDocument(uid: "lt", title: "LT", tags: nil, panels: [lokiTablePanel], templating: nil)
        let lokiTableOnlySnap = CachedDashboardState(
            serverID: serverID,
            dashboardUID: "lt",
            document: lokiTableOnlyDoc,
            panelData: [3: .table(columns: ["Line"], rows: [["raw loki line"]])],
            variableValues: [:],
            dynamicVariableOptions: [:],
            timeRange: .h6,
            loadDurationMs: 10,
            updatedAt: Date()
        )
        let sanitizedLokiTable = lokiTableOnlySnap.sanitizedForDiskPersistence()
        XCTAssertNil(sanitizedLokiTable.panelData[3])
        XCTAssertTrue(sanitizedLokiTable.needsRevalidation)

        // Redacting ONLY a textbox (with zero log panels) must still set needsRevalidation = true.
        let textboxOnlySnapshot = CachedDashboardState(
            serverID: serverID,
            dashboardUID: "textbox-only",
            document: doc,
            panelData: [1: .stat([StatItem(id: "ok", label: "Up", formattedValue: "1", rawValue: 1, color: .green)])],
            variableValues: ["query": "secret-only-textbox", "env": "prod"],
            dynamicVariableOptions: [:],
            timeRange: .h6,
            loadDurationMs: 15,
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        XCTAssertTrue(textboxOnlySnapshot.sanitizedForDiskPersistence().needsRevalidation)

        // Bulk hydration removes undecryptable/corrupted cache files instead of leaving them behind.
        let parts = savedFilename.split(separator: "_", omittingEmptySubsequences: false)
        XCTAssertEqual(parts.count, 4)
        let corruptedFilename = "\(parts[0])_\(parts[1])_\(parts[2])_corrupted00000000.cache"
        let corruptedURL = tempDir.appendingPathComponent(corruptedFilename)
        try Data("not-valid-aes-gcm".utf8).write(to: corruptedURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: corruptedURL.path))
        let hydrated = await store.loadRecentDashboards(for: serverID, connectionHash: "h-sec", limit: 10)
        XCTAssertEqual(hydrated.map(\.dashboardUID), ["ops"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: corruptedURL.path))
    }

    func testEffectiveConnectionHashIsUnambiguousAndMatchesLastWinsHeaders() {
        let profile = ServerProfile(name: "Prod", baseURL: "https://grafana.example.com", authMethod: .bearerToken)

        // Delimiter ambiguity check: `X-Auth: a&x-scope=b` vs `X-Auth: a` + `X-Scope: b`.
        let hashSingle = ServerProfile.effectiveConnectionHash(
            profile: profile,
            token: "tok",
            customHeaders: [CustomHTTPHeader(name: "X-Auth", value: "a&x-scope=b")]
        )
        let hashSplit = ServerProfile.effectiveConnectionHash(
            profile: profile,
            token: "tok",
            customHeaders: [
                CustomHTTPHeader(name: "X-Auth", value: "a"),
                CustomHTTPHeader(name: "X-Scope", value: "b"),
            ]
        )
        XCTAssertNotEqual(hashSingle, hashSplit)

        // Last-wins duplicate header semantics matching `GrafanaClient.applyRequestHeaders`.
        let hashViewerThenAdmin = ServerProfile.effectiveConnectionHash(
            profile: profile,
            token: "tok",
            customHeaders: [
                CustomHTTPHeader(name: "X-Role", value: "viewer"),
                CustomHTTPHeader(name: "X-Role", value: "admin"),
            ]
        )
        let hashAdminThenViewer = ServerProfile.effectiveConnectionHash(
            profile: profile,
            token: "tok",
            customHeaders: [
                CustomHTTPHeader(name: "X-Role", value: "admin"),
                CustomHTTPHeader(name: "X-Role", value: "viewer"),
            ]
        )
        let hashAdminOnly = ServerProfile.effectiveConnectionHash(
            profile: profile,
            token: "tok",
            customHeaders: [CustomHTTPHeader(name: "x-role", value: "admin")]
        )
        XCTAssertNotEqual(hashViewerThenAdmin, hashAdminThenViewer)
        XCTAssertEqual(hashViewerThenAdmin, hashAdminOnly)
    }

    @MainActor
    func testStaleForegroundCredentialVerifierDoesNotOverwriteNewerCredentials() async throws {
        let suiteName = "app.girafana.tests.stalefg.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("girafana-stalefg-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let credStore = CredentialStore(service: suiteName, suiteName: suiteName, useKeychain: false)
        let diskStore = DashboardCacheStore(directory: tempDir, maxDiskDashboards: 10)
        let server = ServerProfile(name: "Prod", baseURL: "https://a.example.com", authMethod: .bearerToken)
        credStore.upsertServer(server, token: "glsa_A", customHeaders: [CustomHTTPHeader(name: "X-Role", value: "a")], makeActive: true)

        let hashB = ServerProfile.effectiveConnectionHash(
            profile: server,
            token: "glsa_B",
            customHeaders: [CustomHTTPHeader(name: "X-Role", value: "b")]
        )
        let gate = AlertTestGate<VerifiedServerCredentials>()
        let state = AppState(store: credStore, cacheStore: diskStore) { _, _ in
            await gate.pause()
        }

        // Start foreground check (simulating it reading credentials B and suspending).
        let fgTask = Task {
            await state.refreshActiveServerConnectionHashIfNeeded()
        }
        await gate.waitUntilPaused()

        // Meanwhile, the user saves credentials/headers C and caches a dashboard under C.
        state.updateServerMetadata(server, customHeaders: [CustomHTTPHeader(name: "X-Role", value: "c")])
        let hashC = try XCTUnwrap(state.resolvedConnectionHash(for: server.id))
        let revC = state.connectionRevision(for: server.id)
        let snapC = CachedDashboardState(
            serverID: server.id,
            dashboardUID: "fresh-c",
            document: DashboardDocument(uid: "fresh-c", title: "Fresh C", tags: nil, panels: nil, templating: nil),
            panelData: [1: .empty],
            variableValues: [:],
            dynamicVariableOptions: [:],
            timeRange: .h6,
            loadDurationMs: 10,
            updatedAt: Date()
        )
        state.cacheDashboard(snapC, expectedRevision: revC)
        XCTAssertNotNil(state.cachedDashboard(for: "fresh-c", serverID: server.id))

        // Stale foreground verifier now resumes with B: must be dropped without overwriting C.
        gate.resume(returning: .verified(connectionHash: hashB))
        await fgTask.value

        XCTAssertEqual(state.resolvedConnectionHash(for: server.id), hashC)
        XCTAssertEqual(state.connectionRevision(for: server.id), revC)
        XCTAssertNotNil(state.cachedDashboard(for: "fresh-c", serverID: server.id))
    }

    @MainActor
    func testPinnedDashboardForInactiveServerDoesNotBypassCredentialGateOnRAMHit() async {
        let suiteName = "app.girafana.tests.pinnedgate.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("girafana-pinnedgate-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let credStore = CredentialStore(service: suiteName, suiteName: suiteName, useKeychain: false)
        let diskStore = DashboardCacheStore(directory: tempDir, maxDiskDashboards: 10)
        let serverA = ServerProfile(name: "A", baseURL: "https://a.example.com", authMethod: .bearerToken)
        let serverB = ServerProfile(name: "B", baseURL: "https://b.example.com", authMethod: .bearerToken)
        credStore.upsertServer(serverA, token: "glsa_a", makeActive: false)
        credStore.upsertServer(serverB, token: "glsa_b", makeActive: true)

        let state = AppState(store: credStore, cacheStore: diskStore)
        let snapB = CachedDashboardState(
            serverID: serverB.id,
            dashboardUID: "b-pinned",
            document: DashboardDocument(uid: "b-pinned", title: "Server B Pinned", tags: nil, panels: nil, templating: nil),
            panelData: [1: .empty],
            variableValues: [:],
            dynamicVariableOptions: [:],
            timeRange: .h6,
            loadDurationMs: 10,
            updatedAt: Date()
        )
        // Warm server B in RAM while active.
        state.cacheDashboard(snapB)
        XCTAssertNotNil(state.cachedDashboard(for: "b-pinned", serverID: serverB.id))

        // Switch to server A so server B is now inactive while still warm in RAM.
        await state.switchServer(to: serverA.id)

        // Synchronous read for inactive server B must return nil (forces async credential gate).
        XCTAssertNil(state.cachedDashboard(for: "b-pinned", serverID: serverB.id))

        // While server B's credentials remain valid, async gate verifies Keychain and returns RAM hit.
        let validAsyncHit = await state.loadCachedDashboard(for: "b-pinned", serverID: serverB.id)
        XCTAssertEqual(validAsyncHit?.document.title, "Server B Pinned")

        // Delete server B's token in Keychain while A is active: both sync AND async reads must reject.
        credStore.deleteToken(for: serverB.id)
        XCTAssertNil(state.cachedDashboard(for: "b-pinned", serverID: serverB.id))
        let revokedAsyncHit = await state.loadCachedDashboard(for: "b-pinned", serverID: serverB.id)
        XCTAssertNil(revokedAsyncHit)
    }

    func testDashboardCacheStoreRecoversAfterCacheDirectoryPurgeAndBoundsQueue() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("girafana-recover-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = DashboardCacheStore(directory: tempDir, maxDiskDashboards: 20, maxPendingSaves: 4)
        let serverID = UUID()

        func makeSnapshot(uid: String, title: String) -> CachedDashboardState {
            CachedDashboardState(
                serverID: serverID,
                dashboardUID: uid,
                document: DashboardDocument(uid: uid, title: title, tags: nil, panels: nil, templating: nil),
                panelData: [1: .empty],
                variableValues: [:],
                dynamicVariableOptions: [:],
                timeRange: .h6,
                loadDurationMs: 10,
                updatedAt: Date(timeIntervalSince1970: 1_700_000_000)
            )
        }

        // 1. Initial write creates directory.
        let saved1 = await store.saveDashboard(makeSnapshot(uid: "d1", title: "Before Purge"), connectionHash: "h1")
        XCTAssertTrue(saved1)

        // 2. Simulate OS purging Caches/ directory mid-run (e.g. long-running tvOS wallboard).
        try FileManager.default.removeItem(at: tempDir)
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempDir.path))

        // 3. Subsequent write recreates the directory and succeeds on retry.
        let saved2 = await store.saveDashboard(makeSnapshot(uid: "d2", title: "After Purge"), connectionHash: "h1")
        XCTAssertTrue(saved2)
        let loaded2 = await store.loadDashboard(uid: "d2", serverID: serverID, connectionHash: "h1")
        XCTAssertEqual(loaded2?.document.title, "After Purge")

        // 4. Rapid burst of repeated fire-and-forget saves coalesces cleanly to the newest version.
        for i in 1...40 {
            store.enqueueSaveDashboard(makeSnapshot(uid: "burst", title: "Version \(i)"), connectionHash: "h1")
        }
        await store.drain()
        let burstLoaded = await store.loadDashboard(uid: "burst", serverID: serverID, connectionHash: "h1")
        XCTAssertEqual(burstLoaded?.document.title, "Version 40")
    }

    @MainActor
    func testFIFOQueueCoalescingRecencyAndReadBarrierProtection() async {
        let tempDir1 = FileManager.default.temporaryDirectory
            .appendingPathComponent("girafana-coalesce-1-\(UUID().uuidString)", isDirectory: true)
        let tempDir2 = FileManager.default.temporaryDirectory
            .appendingPathComponent("girafana-coalesce-2-\(UUID().uuidString)", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: tempDir1)
            try? FileManager.default.removeItem(at: tempDir2)
        }

        let serverID = UUID()
        func makeSnap(uid: String, title: String) -> CachedDashboardState {
            CachedDashboardState(
                serverID: serverID,
                dashboardUID: uid,
                document: DashboardDocument(uid: uid, title: title, tags: nil, panels: nil, templating: nil),
                panelData: [1: .empty],
                variableValues: [:],
                dynamicVariableOptions: [:],
                timeRange: .h6,
                loadDurationMs: 10,
                updatedAt: Date(timeIntervalSince1970: 1_700_000_000)
            )
        }

        // 1. Cap = 2 with sequence A1, B1, A2, C1: A2 moves to tail so C1 evicts B1, keeping A2 & C1.
        let gate1 = AlertTestGate<Void>()
        let store1 = DashboardCacheStore(
            directory: tempDir1,
            maxDiskDashboards: 20,
            maxPendingSaves: 2,
            startGate: { await gate1.pause() }
        )
        await gate1.waitUntilPaused()
        store1.enqueueSaveDashboard(makeSnap(uid: "A", title: "A1"), connectionHash: "h1")
        store1.enqueueSaveDashboard(makeSnap(uid: "B", title: "B1"), connectionHash: "h1")
        store1.enqueueSaveDashboard(makeSnap(uid: "A", title: "A2"), connectionHash: "h1")
        store1.enqueueSaveDashboard(makeSnap(uid: "C", title: "C1"), connectionHash: "h1")
        gate1.resume(returning: ())
        await store1.drain()

        let loadedA = await store1.loadDashboard(uid: "A", serverID: serverID, connectionHash: "h1")
        let loadedB = await store1.loadDashboard(uid: "B", serverID: serverID, connectionHash: "h1")
        let loadedC = await store1.loadDashboard(uid: "C", serverID: serverID, connectionHash: "h1")
        XCTAssertEqual(loadedA?.document.title, "A2")
        XCTAssertNil(loadedB)
        XCTAssertEqual(loadedC?.document.title, "C1")

        // 2. A save sitting in front of a queued read must NEVER be evicted by tail saves exceeding cap.
        let gate2 = AlertTestGate<Void>()
        let readEnqueued = expectation(description: "Read barrier enqueued in FIFOQueue")
        let store2 = DashboardCacheStore(
            directory: tempDir2,
            maxDiskDashboards: 20,
            maxPendingSaves: 2,
            startGate: { await gate2.pause() },
            onBarrierEnqueued: { readEnqueued.fulfill() }
        )
        await gate2.waitUntilPaused()
        store2.enqueueSaveDashboard(makeSnap(uid: "A", title: "BeforeRead"), connectionHash: "h1")
        let queuedRead = Task {
            await store2.loadDashboard(uid: "A", serverID: serverID, connectionHash: "h1")
        }
        await fulfillment(of: [readEnqueued], timeout: 5)
        store2.enqueueSaveDashboard(makeSnap(uid: "B", title: "B1"), connectionHash: "h1")
        store2.enqueueSaveDashboard(makeSnap(uid: "C", title: "C1"), connectionHash: "h1")
        store2.enqueueSaveDashboard(makeSnap(uid: "D", title: "D1"), connectionHash: "h1")
        gate2.resume(returning: ())

        let readResult = await queuedRead.value
        XCTAssertEqual(readResult?.document.title, "BeforeRead")
    }

    @MainActor
    func testCacheWriteRejectsMismatchedClientConnectionHash() async throws {
        let suiteName = "app.girafana.tests.clienthash.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("girafana-clienthash-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let credStore = CredentialStore(service: suiteName, suiteName: suiteName, useKeychain: false)
        let diskStore = DashboardCacheStore(directory: tempDir, maxDiskDashboards: 10)
        let server = ServerProfile(name: "Prod", baseURL: "https://a.example.com", authMethod: .bearerToken)
        credStore.upsertServer(server, token: "glsa_token_A", makeActive: true)

        let state = AppState(store: credStore, cacheStore: diskStore)
        let hashA = try XCTUnwrap(state.resolvedConnectionHash(for: server.id))
        let rev = state.connectionRevision(for: server.id)

        // Simulate Keychain rotating from token A to token B before makeClientWithHashAsync runs.
        credStore.saveToken("glsa_token_B", for: server.id)
        let authClient = try await state.makeClientWithHashAsync(for: server.id)
        XCTAssertNotEqual(authClient.connectionHash, hashA)

        // Attempt to cache response built from client B while AppState still holds verified hash A:
        // must be rejected so B's data is never stored under A's key.
        let snapFromB = CachedDashboardState(
            serverID: server.id,
            dashboardUID: "from-b",
            document: DashboardDocument(uid: "from-b", title: "From B", tags: nil, panels: nil, templating: nil),
            panelData: [1: .empty],
            variableValues: [:],
            dynamicVariableOptions: [:],
            timeRange: .h6,
            loadDurationMs: 10,
            updatedAt: Date()
        )
        state.cacheDashboard(snapFromB, expectedRevision: rev, expectedConnectionHash: authClient.connectionHash)
        XCTAssertNil(state.cachedDashboard(for: "from-b", serverID: server.id))
        await diskStore.drain()
        let diskUnderA = await diskStore.loadDashboard(uid: "from-b", serverID: server.id, connectionHash: hashA)
        XCTAssertNil(diskUnderA)
    }

    @MainActor
    func testOutOfOrderInactiveCredentialCheckCannotRestoreRevokedCache() async {
        let suiteName = "app.girafana.tests.inactiveorder.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("girafana-inactiveorder-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let credStore = CredentialStore(service: suiteName, suiteName: suiteName, useKeychain: false)
        let diskStore = DashboardCacheStore(directory: tempDir, maxDiskDashboards: 10)
        let serverA = ServerProfile(name: "A", baseURL: "https://a.example.com", authMethod: .bearerToken)
        let serverB = ServerProfile(name: "B", baseURL: "https://b.example.com", authMethod: .bearerToken)
        credStore.upsertServer(serverA, token: "glsa_a", makeActive: true)
        credStore.upsertServer(serverB, token: "glsa_b", makeActive: false)

        let hashB = ServerProfile.effectiveConnectionHash(profile: serverB, token: "glsa_b", customHeaders: [])
        let snapB = CachedDashboardState(
            serverID: serverB.id,
            dashboardUID: "b-dash",
            document: DashboardDocument(uid: "b-dash", title: "Secret B", tags: nil, panels: nil, templating: nil),
            panelData: [1: .empty],
            variableValues: [:],
            dynamicVariableOptions: [:],
            timeRange: .h6,
            loadDurationMs: 10,
            updatedAt: Date(),
            connectionHash: hashB
        )
        await diskStore.saveDashboard(snapB, connectionHash: hashB)

        // Cold launch: serverB has previousHash == nil.
        // Call 1 (Check A) suspends with valid credentials; Call 2 (Check B) finishes first with revoked credentials.
        final class CallCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var count = 0
            func next() -> Int { lock.withLock { count += 1; return count } }
        }
        let counter = CallCounter()
        let gateA = AlertTestGate<VerifiedServerCredentials>()
        let state = AppState(store: credStore, cacheStore: diskStore) { profile, store in
            if profile.id == serverB.id {
                let n = counter.next()
                if n == 1 {
                    return await gateA.pause()
                }
                return .missing
            }
            return await AppState.defaultCredentialVerifier(for: profile, store: store)
        }

        let checkA = Task {
            await state.loadCachedDashboard(for: "b-dash", serverID: serverB.id)
        }
        await gateA.waitUntilPaused()

        // Check B runs after revocation and completes before Check A resumes.
        let resultB = await state.loadCachedDashboard(for: "b-dash", serverID: serverB.id)
        XCTAssertNil(resultB)

        // Check A now resumes returning stale valid credentials: must be dropped by per-server token & revision.
        gateA.resume(returning: .verified(connectionHash: hashB))
        let resultA = await checkA.value
        XCTAssertNil(resultA)
        XCTAssertNil(state.resolvedConnectionHash(for: serverB.id))
    }

    @MainActor
    func testTransientKeychainErrorPreservesServerCacheForRetry() async throws {
        let suiteName = "app.girafana.tests.transientkc.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("girafana-transientkc-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let credStore = CredentialStore(service: suiteName, suiteName: suiteName, useKeychain: false)
        let diskStore = DashboardCacheStore(directory: tempDir, maxDiskDashboards: 10)
        let server = ServerProfile(name: "Prod", baseURL: "https://a.example.com", authMethod: .bearerToken)
        credStore.upsertServer(server, token: "glsa_valid", makeActive: true)

        let state = AppState(store: credStore, cacheStore: diskStore) { _, _ in
            .transientError
        }
        let hashBefore = try XCTUnwrap(state.resolvedConnectionHash(for: server.id))
        let snap = CachedDashboardState(
            serverID: server.id,
            dashboardUID: "keep-me",
            document: DashboardDocument(uid: "keep-me", title: "Keep Me", tags: nil, panels: nil, templating: nil),
            panelData: [1: .empty],
            variableValues: [:],
            dynamicVariableOptions: [:],
            timeRange: .h6,
            loadDurationMs: 10,
            updatedAt: Date()
        )
        state.cacheDashboard(snap)
        await diskStore.drain()

        // Foreground credential check hits a transient Keychain error: cache & auth state must stay intact.
        await state.refreshActiveServerConnectionHashIfNeeded()
        XCTAssertTrue(state.hasToken)
        XCTAssertEqual(state.resolvedConnectionHash(for: server.id), hashBefore)
        XCTAssertNotNil(state.cachedDashboard(for: "keep-me", serverID: server.id))
        let diskStillPresent = await diskStore.loadDashboard(uid: "keep-me", serverID: server.id, connectionHash: hashBefore)
        XCTAssertEqual(diskStillPresent?.document.title, "Keep Me")
    }

    func testFreshSnapshotReuseDetectsIncompleteVariableOptions() throws {
        let promDS = DatasourceRef(type: "prometheus", uid: "prom")
        let panel = GrafanaPanel(
            id: 1, title: "CPU", description: nil, type: "stat", datasource: promDS,
            targets: [PanelTarget(refId: "A", datasource: nil, expr: "up", rawSql: nil, rawQuery: nil, format: nil, legendFormat: nil, instant: true, range: nil, hide: nil)],
            fieldConfig: nil, options: nil, gridPos: nil, panels: nil
        )
        let doc = DashboardDocument(
            uid: "opts-restart",
            title: "Opts Restart",
            tags: nil,
            panels: [panel],
            templating: TemplatingSection(list: [
                TemplateVariable(name: "env", label: "Env", type: "query", query: .string("label_values(cluster)"), includeAll: true, allValue: ".+", current: nil)
            ])
        )
        let serverID = UUID()
        let okData: PanelRenderData = .stat([StatItem(id: "1", label: "CPU", formattedValue: "10%", rawValue: 10, color: .green)])

        // Cold load commits panel data before Loki variable options lookup completes (e.g. cancelled on swipe-away).
        var initialState = DashboardRefreshState()
        initialState.applyColdDocument(doc, variables: ["env": ".+"], fetchedAt: Date(), preserveMatchingOptions: false)
        let req = try XCTUnwrap(initialState.makeQueryRequest(pendingDocument: nil, pendingVariables: nil, pendingDocumentFetchedAt: nil))
        let committed = try XCTUnwrap(initialState.applyQueryResults(
            [1: okData],
            for: req,
            panels: [panel],
            serverID: serverID,
            dashboardUID: "opts-restart",
            durationMs: 12
        ))
        XCTAssertFalse(committed.variableOptionsLoaded)

        // Reopening within the 30s freshness window is still fresh for panels, but signals options restart.
        var reopened = DashboardRefreshState(initialSnapshot: committed)
        let decision = reopened.evaluateFreshness(
            savedTimeRange: .h6,
            cachedTimeRange: committed.timeRange,
            forceRefetch: false,
            isRotating: false,
            cacheFreshnessInterval: 30,
            documentRefreshInterval: 600,
            now: committed.updatedAt.addingTimeInterval(5)
        )
        XCTAssertTrue(decision.isFresh)
        XCTAssertTrue(reopened.needsVariableOptionsRestart)

        // Once restarted lookup completes, snapshot marks variableOptionsLoaded = true.
        let patched = try XCTUnwrap(reopened.applyVariableOptionsResult(
            for: doc,
            options: ["env": ["prod", "staging"]],
            serverID: serverID,
            dashboardUID: "opts-restart"
        ))
        XCTAssertTrue(patched.variableOptionsLoaded)
        XCTAssertFalse(reopened.needsVariableOptionsRestart)
    }

    @MainActor
    func testCredentialGateBlocksCatalogAndSnapshotsWhileSuspendedAndForInactiveServers() async {
        let suiteName = "app.girafana.tests.credgate.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("girafana-credgate-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let credStore = CredentialStore(service: suiteName, suiteName: suiteName, useKeychain: false)
        let diskStore = DashboardCacheStore(directory: tempDir, maxDiskDashboards: 10)
        let serverA = ServerProfile(name: "ServerA", baseURL: "https://a.example.com", authMethod: .bearerToken)
        let serverB = ServerProfile(name: "ServerB", baseURL: "https://b.example.com", authMethod: .bearerToken)
        let serverC = ServerProfile(name: "InactiveNoToken", baseURL: "https://c.example.com", authMethod: .bearerToken)
        credStore.upsertServer(serverA, token: "glsa_a", makeActive: true)
        credStore.upsertServer(serverB, token: "glsa_b", makeActive: false)
        credStore.upsertServer(serverC, token: nil, makeActive: false)

        let hashB = ServerProfile.effectiveConnectionHash(profile: serverB, token: "glsa_b", customHeaders: [])
        let hashC = ServerProfile.effectiveConnectionHash(profile: serverC, token: "glsa_old_c", customHeaders: [])

        await diskStore.saveCatalog(CachedServerCatalog(
            serverID: serverB.id,
            dashboards: [DashboardSummary(uid: "secret-b", title: "Private B")],
            datasources: [],
            updatedAt: Date(),
            connectionHash: hashB
        ), connectionHash: hashB)
        let snapB = CachedDashboardState(
            serverID: serverB.id,
            dashboardUID: "secret-b",
            document: DashboardDocument(uid: "secret-b", title: "Private B", tags: nil, panels: nil, templating: nil),
            panelData: [1: .stat([StatItem(id: "x", label: "Val", formattedValue: "42", rawValue: 42, color: .green)])],
            variableValues: [:],
            dynamicVariableOptions: [:],
            timeRange: .h6,
            loadDurationMs: 12,
            updatedAt: Date(),
            connectionHash: hashB
        )
        await diskStore.saveDashboard(snapB, connectionHash: hashB)
        let snapC = CachedDashboardState(
            serverID: serverC.id,
            dashboardUID: "secret-c",
            document: DashboardDocument(uid: "secret-c", title: "Private C", tags: nil, panels: nil, templating: nil),
            panelData: [1: .empty],
            variableValues: [:],
            dynamicVariableOptions: [:],
            timeRange: .h6,
            loadDurationMs: 10,
            updatedAt: Date(),
            connectionHash: hashC
        )
        await diskStore.saveDashboard(snapC, connectionHash: hashC)

        // Controlled verifier: pauses on the second verification of serverB.
        let gate = AlertTestGate<VerifiedServerCredentials>()
        final class AtomicBoolBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value = false
            func set(_ newValue: Bool) { lock.withLock { value = newValue } }
            func get() -> Bool { lock.withLock { value } }
        }
        let pauseOnNextB = AtomicBoolBox()
        let state = AppState(store: credStore, cacheStore: diskStore) { profile, store in
            if profile.id == serverB.id, pauseOnNextB.get() {
                return await gate.pause()
            }
            return await AppState.defaultCredentialVerifier(for: profile, store: store)
        }

        // 1. Explicit cache read for an inactive server without credentials must fail the gate.
        XCTAssertNil(state.cachedDashboard(for: "secret-c", serverID: serverC.id))
        let inactiveRead = await state.loadCachedDashboard(for: "secret-c", serverID: serverC.id)
        XCTAssertNil(inactiveRead)

        // 2. Visit serverB once while valid so serverB is previously verified and its snapshot is in RAM.
        await state.switchServer(to: serverB.id)
        let loadedOnce = await state.loadCachedDashboard(for: "secret-b", serverID: serverB.id)
        XCTAssertEqual(loadedOnce?.document.title, "Private B")
        XCTAssertNotNil(state.cachedDashboard(for: "secret-b", serverID: serverB.id))

        // Switch back to serverA, then re-switch to serverB with credential verification suspended.
        await state.switchServer(to: serverA.id)
        pauseOnNextB.set(true)

        let switchTask = Task {
            await state.switchServer(to: serverB.id)
        }
        await gate.waitUntilPaused()

        // While verification is suspended, neither the cached catalog nor cached snapshots may leak.
        XCTAssertEqual(state.activeServerID, serverB.id)
        XCTAssertTrue(state.dashboards.isEmpty)
        XCTAssertNil(state.cachedDashboard(for: "secret-b", serverID: serverB.id))
        let diskWhileSuspended = await state.loadCachedDashboard(for: "secret-b", serverID: serverB.id)
        XCTAssertNil(diskWhileSuspended)

        // Complete verification with missing/revoked credentials: cache remains locked out.
        gate.resume(returning: .missing)
        await switchTask.value
        XCTAssertFalse(state.hasToken)
        XCTAssertTrue(state.dashboards.isEmpty)
        XCTAssertNil(state.cachedDashboard(for: "secret-b", serverID: serverB.id))
        let diskAfterRevoke = await state.loadCachedDashboard(for: "secret-b", serverID: serverB.id)
        XCTAssertNil(diskAfterRevoke)
    }

    func testDashboardRefreshMergeIgnoresStaticPanelsAndRejectsMismatchedInputs() {
        let staticPanel = GrafanaPanel(
            id: 1, title: "Docs", description: nil, type: "text",
            datasource: nil, targets: nil, fieldConfig: nil, options: nil, gridPos: nil, panels: nil
        )
        let queryPanelA = GrafanaPanel(
            id: 2, title: "CPU", description: nil, type: "stat",
            datasource: DatasourceRef(type: "prometheus", uid: "prom"),
            targets: [PanelTarget(refId: "A", datasource: nil, expr: "up", rawSql: nil, rawQuery: nil, format: nil, legendFormat: nil, instant: true, range: nil, hide: false)],
            fieldConfig: nil, options: nil, gridPos: nil, panels: nil
        )
        let queryPanelB = GrafanaPanel(
            id: 3, title: "Mem", description: nil, type: "stat",
            datasource: DatasourceRef(type: "prometheus", uid: "prom"),
            targets: [PanelTarget(refId: "A", datasource: nil, expr: "mem", rawSql: nil, rawQuery: nil, format: nil, legendFormat: nil, instant: true, range: nil, hide: false)],
            fieldConfig: nil, options: nil, gridPos: nil, panels: nil
        )
        let queryable = DashboardRefreshMerge.queryablePanelIDs(in: [staticPanel, queryPanelA, queryPanelB])
        XCTAssertEqual(queryable, [2, 3])

        let cachedCPU = PanelRenderData.stat([StatItem(id: "a", label: "CPU", formattedValue: "50%", rawValue: 50, color: .green)])
        let cachedMem = PanelRenderData.stat([StatItem(id: "b", label: "Mem", formattedValue: "60%", rawValue: 60, color: .green)])
        let freshCPU = PanelRenderData.stat([StatItem(id: "a", label: "CPU", formattedValue: "75%", rawValue: 75, color: .yellow)])
        let existing: [Int: PanelRenderData] = [1: .empty, 2: cachedCPU, 3: cachedMem]

        // All real queries fail while static panel returns .empty -> must NOT commit.
        let allRealFailed = DashboardRefreshMerge.merge(
            existing: existing,
            incoming: [1: .empty, 2: .error("502"), 3: .error("502")],
            queryableIDs: queryable,
            inputsChanged: false
        )
        XCTAssertTrue(allRealFailed.failed)
        XCTAssertFalse(allRealFailed.shouldCommit)
        XCTAssertEqual(allRealFailed.merged, existing)

        // Partial success with changed document/variables -> must NOT mix into existing snapshot.
        let mismatched = DashboardRefreshMerge.merge(
            existing: existing,
            incoming: [1: .empty, 2: freshCPU, 3: .error("timeout")],
            queryableIDs: queryable,
            inputsChanged: true
        )
        XCTAssertTrue(mismatched.failed)
        XCTAssertFalse(mismatched.shouldCommit)
        XCTAssertEqual(mismatched.merged, existing)

        // Partial success with matching inputs -> merges fresh CPU, keeps cached Mem, flags failed.
        let partial = DashboardRefreshMerge.merge(
            existing: existing,
            incoming: [1: .empty, 2: freshCPU, 3: .error("timeout")],
            queryableIDs: queryable,
            inputsChanged: false
        )
        XCTAssertTrue(partial.failed)
        XCTAssertTrue(partial.shouldCommit)
        XCTAssertEqual(partial.merged[2], freshCPU)
        XCTAssertEqual(partial.merged[3], cachedMem)
    }

    func testDashboardRefreshStatePickerChangePartialFailureDoesNotMixSnapshots() throws {
        let promDS = DatasourceRef(type: "prometheus", uid: "prom")
        let panel1 = GrafanaPanel(
            id: 1, title: "CPU", description: nil, type: "stat", datasource: promDS,
            targets: [PanelTarget(refId: "A", datasource: nil, expr: "cpu{cluster=\"$cluster\"}", rawSql: nil, rawQuery: nil, format: nil, legendFormat: nil, instant: true, range: nil, hide: nil)],
            fieldConfig: nil, options: nil, gridPos: nil, panels: nil
        )
        let panel2 = GrafanaPanel(
            id: 2, title: "Mem", description: nil, type: "stat", datasource: promDS,
            targets: [PanelTarget(refId: "A", datasource: nil, expr: "mem{cluster=\"$cluster\"}", rawSql: nil, rawQuery: nil, format: nil, legendFormat: nil, instant: true, range: nil, hide: nil)],
            fieldConfig: nil, options: nil, gridPos: nil, panels: nil
        )
        let doc = DashboardDocument(
            uid: "cluster-dash",
            title: "Cluster",
            tags: nil,
            panels: [panel1, panel2],
            templating: TemplatingSection(list: [
                TemplateVariable(name: "cluster", label: "Cluster", type: "custom", query: .string("prod,staging"), includeAll: false, allValue: nil, current: nil)
            ])
        )
        let serverID = UUID()
        let prodCPU: PanelRenderData = .stat([StatItem(id: "1", label: "CPU", formattedValue: "40%", rawValue: 40, color: .green)])
        let prodMem: PanelRenderData = .stat([StatItem(id: "2", label: "Mem", formattedValue: "60%", rawValue: 60, color: .green)])
        let stagingCPU: PanelRenderData = .stat([StatItem(id: "1", label: "CPU", formattedValue: "15%", rawValue: 15, color: .green)])
        let stagingMem: PanelRenderData = .stat([StatItem(id: "2", label: "Mem", formattedValue: "25%", rawValue: 25, color: .green)])

        var state = DashboardRefreshState()
        state.applyColdDocument(doc, variables: ["cluster": "prod"], fetchedAt: Date(), preserveMatchingOptions: false)
        let initialReq = try XCTUnwrap(state.makeQueryRequest(pendingDocument: nil, pendingVariables: nil, pendingDocumentFetchedAt: nil))
        let initialSnap = state.applyQueryResults(
            [1: prodCPU, 2: prodMem],
            for: initialReq,
            panels: [panel1, panel2],
            serverID: serverID,
            dashboardUID: "cluster-dash",
            durationMs: 20
        )
        XCTAssertNotNil(initialSnap)
        XCTAssertEqual(state.displayedInputs?.variables["cluster"], "prod")

        // Picker mutates variableValues BEFORE triggerQueryAll (pendingVariables: nil) -> partial failure must not mix.
        state.selectVariable(name: "cluster", value: "staging")
        let pickerReq = try XCTUnwrap(state.makeQueryRequest(pendingDocument: nil, pendingVariables: nil, pendingDocumentFetchedAt: nil))
        let mixedSnap = state.applyQueryResults(
            [1: stagingCPU, 2: .error("502")],
            for: pickerReq,
            panels: [panel1, panel2],
            serverID: serverID,
            dashboardUID: "cluster-dash",
            durationMs: 25
        )
        XCTAssertNil(mixedSnap)
        XCTAssertTrue(state.backgroundRefreshFailed)
        XCTAssertEqual(state.panelData[1], prodCPU)
        XCTAssertEqual(state.panelData[2], prodMem)
        XCTAssertEqual(state.displayedInputs?.variables["cluster"], "prod")
        XCTAssertEqual(state.committedSnapshot?.variableValues["cluster"], "prod")

        // Time-range picker change + partial failure must not mix either.
        state.selectVariable(name: "cluster", value: "prod")
        state.selectTimeRange(.h24)
        let rangeReq = try XCTUnwrap(state.makeQueryRequest(pendingDocument: nil, pendingVariables: nil, pendingDocumentFetchedAt: nil))
        let rangeMixed = state.applyQueryResults(
            [1: stagingCPU, 2: .error("timeout")],
            for: rangeReq,
            panels: [panel1, panel2],
            serverID: serverID,
            dashboardUID: "cluster-dash",
            durationMs: 30
        )
        XCTAssertNil(rangeMixed)
        XCTAssertEqual(state.displayedInputs?.timeRange, .h6)
        XCTAssertEqual(state.panelData[1], prodCPU)

        // Full success updates cleanly.
        state.selectVariable(name: "cluster", value: "staging")
        state.selectTimeRange(.h6)
        let stagingReq = try XCTUnwrap(state.makeQueryRequest(pendingDocument: nil, pendingVariables: nil, pendingDocumentFetchedAt: nil))
        let stagingSnap = state.applyQueryResults(
            [1: stagingCPU, 2: stagingMem],
            for: stagingReq,
            panels: [panel1, panel2],
            serverID: serverID,
            dashboardUID: "cluster-dash",
            durationMs: 18
        )
        XCTAssertEqual(stagingSnap?.variableValues["cluster"], "staging")
        XCTAssertEqual(state.displayedInputs?.variables["cluster"], "staging")
    }

    func testDashboardRefreshStateVariableOptionsOnChangedLabelEmptyLookupAndEmptyPanels() throws {
        let promDS = DatasourceRef(type: "prometheus", uid: "prom")
        let panel = GrafanaPanel(
            id: 1, title: "CPU", description: nil, type: "stat", datasource: promDS,
            targets: [PanelTarget(refId: "A", datasource: nil, expr: "up", rawSql: nil, rawQuery: nil, format: nil, legendFormat: nil, instant: true, range: nil, hide: nil)],
            fieldConfig: nil, options: nil, gridPos: nil, panels: nil
        )
        let docV1 = DashboardDocument(
            uid: "var-dash",
            title: "V1",
            tags: nil,
            panels: [panel],
            templating: TemplatingSection(list: [
                TemplateVariable(name: "scope", label: "Scope", type: "query", query: .string("label_values(cluster)"), includeAll: true, allValue: ".+", current: nil)
            ])
        )
        let docV2 = DashboardDocument(
            uid: "var-dash",
            title: "V2",
            tags: nil,
            panels: [panel],
            templating: TemplatingSection(list: [
                TemplateVariable(name: "scope", label: "Scope", type: "query", query: .string("label_values(namespace)"), includeAll: true, allValue: ".+", current: nil)
            ])
        )
        let docV3Empty = DashboardDocument(
            uid: "var-dash",
            title: "V3 Empty",
            tags: nil,
            panels: [],
            templating: nil
        )
        let serverID = UUID()
        let okData: PanelRenderData = .stat([StatItem(id: "1", label: "CPU", formattedValue: "10%", rawValue: 10, color: .green)])

        var state = DashboardRefreshState()
        state.applyColdDocument(docV1, variables: ["scope": ".+"], fetchedAt: Date(), preserveMatchingOptions: false)
        _ = state.applyVariableOptionsResult(for: docV1, options: ["scope": ["prod", "staging"]], serverID: serverID, dashboardUID: "var-dash")
        let reqV1 = try XCTUnwrap(state.makeQueryRequest(pendingDocument: nil, pendingVariables: nil, pendingDocumentFetchedAt: nil))
        _ = state.applyQueryResults([1: okData], for: reqV1, panels: [panel], serverID: serverID, dashboardUID: "var-dash", durationMs: 10)
        XCTAssertEqual(state.dynamicVariableOptions, ["scope": ["prod", "staging"]])

        // Panels finish before label lookup on changed label -> stale cluster options dropped.
        let reqV2 = try XCTUnwrap(state.makeQueryRequest(pendingDocument: docV2, pendingVariables: ["scope": ".+"], pendingDocumentFetchedAt: Date()))
        let snapV2BeforeLookup = state.applyQueryResults([1: okData], for: reqV2, panels: [panel], serverID: serverID, dashboardUID: "var-dash", durationMs: 12)
        XCTAssertEqual(state.dynamicVariableOptions, [:])
        XCTAssertEqual(snapV2BeforeLookup?.dynamicVariableOptions, [:])

        let patchedV2 = state.applyVariableOptionsResult(for: docV2, options: ["scope": ["kube-system", "default"]], serverID: serverID, dashboardUID: "var-dash")
        XCTAssertEqual(state.dynamicVariableOptions, ["scope": ["kube-system", "default"]])
        XCTAssertEqual(patchedV2?.dynamicVariableOptions, ["scope": ["kube-system", "default"]])

        // Failed/empty lookup clears options instead of keeping old ones.
        _ = state.applyVariableOptionsResult(for: docV1, options: [:], serverID: serverID, dashboardUID: "var-dash")
        let reqV1Again = try XCTUnwrap(state.makeQueryRequest(pendingDocument: docV1, pendingVariables: ["scope": ".+"], pendingDocumentFetchedAt: Date()))
        _ = state.applyQueryResults([1: okData], for: reqV1Again, panels: [panel], serverID: serverID, dashboardUID: "var-dash", durationMs: 12)
        XCTAssertEqual(state.dynamicVariableOptions, [:])

        // Zero-panel document clears old panelData.
        let reqV3 = try XCTUnwrap(state.makeQueryRequest(pendingDocument: docV3Empty, pendingVariables: [:], pendingDocumentFetchedAt: Date()))
        let snapV3 = state.applyEmptyPanelsRefresh(request: reqV3, serverID: serverID, dashboardUID: "var-dash")
        XCTAssertTrue(state.panelData.isEmpty)
        XCTAssertTrue(snapV3.panelData.isEmpty)
    }

    func testTargetedDefaultLokiUIDUpdateDoesNotOverwriteEditsOrResurrectDeletedServer() {
        let suiteName = "app.girafana.tests.lokidiscovery.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

        let credStore = CredentialStore(service: suiteName, suiteName: suiteName, useKeychain: false)
        let serverID = UUID()
        let initial = ServerProfile(id: serverID, name: "Prod", baseURL: "https://old.example.com", defaultLokiUID: nil)
        credStore.upsertServer(initial, token: "glsa_1", makeActive: true)

        var edited = initial
        edited.baseURL = "https://new.example.com"
        credStore.upsertServer(edited, token: nil, makeActive: false)
        XCTAssertTrue(credStore.updateDefaultLokiUIDIfUnset("loki-uid", for: serverID))
        XCTAssertEqual(credStore.server(id: serverID)?.baseURL, "https://new.example.com")
        XCTAssertEqual(credStore.server(id: serverID)?.defaultLokiUID, "loki-uid")

        credStore.removeServer(id: serverID)
        XCTAssertFalse(credStore.updateDefaultLokiUIDIfUnset("loki-uid", for: serverID))
        XCTAssertTrue(credStore.loadServers().isEmpty)
        XCTAssertNil(credStore.loadActiveServerID())
    }

    func testCredentialStoreSerializesConcurrentRegistryReadModifyWrites() async {
        let suiteName = "app.girafana.tests.reglock.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

        let credStore = CredentialStore(service: suiteName, suiteName: suiteName, useKeychain: false)
        let serverCount = 24
        let profiles = (0..<serverCount).map { idx in
            ServerProfile(name: "Server \(idx)", baseURL: "https://s\(idx).example.com")
        }

        // Concurrently upsert distinct servers across worker tasks; serialized registry RMW must
        // preserve every single server with zero lost writes.
        await withTaskGroup(of: Void.self) { group in
            for profile in profiles {
                group.addTask {
                    credStore.upsertServer(profile, token: "glsa_\(profile.id.uuidString)", makeActive: false)
                    _ = credStore.updateDefaultLokiUIDIfUnset("loki-\(profile.name)", for: profile.id)
                }
            }
        }

        let stored = credStore.loadServers()
        XCTAssertEqual(stored.count, serverCount)
        for profile in profiles {
            let match = stored.first(where: { $0.id == profile.id })
            XCTAssertNotNil(match)
            XCTAssertEqual(match?.defaultLokiUID, "loki-\(profile.name)")
        }

        // Verify `withRegistryState` excludes concurrent writers until the atomic block completes.
        let gate = DispatchSemaphore(value: 0)
        let entered = expectation(description: "Registry lock acquired")
        let holderDone = expectation(description: "Holder finished")
        let waiterDone = expectation(description: "Waiter finished")
        let added = ServerProfile(name: "AfterLock", baseURL: "https://after.example.com")
        DispatchQueue.global().async {
            credStore.withRegistryState {
                entered.fulfill()
                gate.wait()
                credStore.upsertServer(ServerProfile(name: "InsideLock", baseURL: "https://inside.example.com"), makeActive: false)
            }
            holderDone.fulfill()
        }
        await fulfillment(of: [entered], timeout: 5)
        DispatchQueue.global().async {
            credStore.upsertServer(added, makeActive: false)
            waiterDone.fulfill()
        }
        gate.signal()
        await fulfillment(of: [holderDone, waiterDone], timeout: 5)

        let finalServers = credStore.loadServers()
        XCTAssertEqual(finalServers.count, serverCount + 2)
        XCTAssertTrue(finalServers.contains(where: { $0.id == added.id }))
    }

    @MainActor
    func testPanelBatchCoalescerStopsDeliveryAfterCancel() async {
        final class DeliveryRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var batches: [[Int: PanelRenderData]] = []
            func append(_ batch: [Int: PanelRenderData]) { lock.withLock { batches.append(batch) } }
            func snapshot() -> [[Int: PanelRenderData]] { lock.withLock { batches } }
        }
        let recorder = DeliveryRecorder()
        let flushGate = AlertTestGate<Void>()
        let coalescer = PanelBatchCoalescer(
            waitForFlush: { await flushGate.pause() },
            deliver: { batch in recorder.append(batch) }
        )

        // First batch delivers immediately; second batch waits deterministically on `flushGate`.
        await coalescer.enqueue([1: .empty])
        await coalescer.enqueue([2: .empty])
        await flushGate.waitUntilPaused()

        // Cancel while flush is waiting, release the gate, and attempt another enqueue.
        await coalescer.cancel()
        flushGate.resume(returning: ())
        await coalescer.enqueue([3: .empty])
        await Task.yield()

        let delivered = recorder.snapshot()
        XCTAssertEqual(delivered.count, 1)
        XCTAssertEqual(delivered.first, [1: .empty])
    }

    func testCancelInFlightClearsLoadingFlagsForRetainedPagerPage() {
        let doc = DashboardDocument(uid: "pager-dash", title: "Pager", tags: nil, panels: nil, templating: nil)
        let freshSnap = CachedDashboardState(
            serverID: UUID(),
            dashboardUID: "pager-dash",
            document: doc,
            panelData: [1: .empty],
            variableValues: [:],
            dynamicVariableOptions: [:],
            timeRange: .h6,
            loadDurationMs: 10,
            updatedAt: Date()
        )

        var state = DashboardRefreshState(initialSnapshot: freshSnap)
        let gen = state.beginQueryGeneration()
        state.beginLoading(hasVisibleCache: true)
        XCTAssertTrue(state.isLoading)
        XCTAssertTrue(state.isRefreshingInBackground)

        state.cancelAllInFlight()
        XCTAssertFalse(state.isLoading)
        XCTAssertFalse(state.isRefreshingInBackground)

        state.finishLoading(generation: gen)
        XCTAssertFalse(state.isLoading)
        XCTAssertFalse(state.isRefreshingInBackground)

        let returnGen = state.beginQueryGeneration()
        state.finishLoading(generation: returnGen)
        XCTAssertFalse(state.isLoading)
        XCTAssertFalse(state.isRefreshingInBackground)
    }

    func testTimeRangeChangePreservesPendingVariableOptionsLookup() throws {
        let promDS = DatasourceRef(type: "prometheus", uid: "prom")
        let panel = GrafanaPanel(
            id: 1, title: "CPU", description: nil, type: "stat", datasource: promDS,
            targets: [PanelTarget(refId: "A", datasource: nil, expr: "up", rawSql: nil, rawQuery: nil, format: nil, legendFormat: nil, instant: true, range: nil, hide: nil)],
            fieldConfig: nil, options: nil, gridPos: nil, panels: nil
        )
        let doc = DashboardDocument(
            uid: "loki-opts",
            title: "Loki Opts",
            tags: nil,
            panels: [panel],
            templating: TemplatingSection(list: [
                TemplateVariable(name: "env", label: "Env", type: "query", query: .string("label_values(cluster)"), includeAll: true, allValue: ".+", current: nil)
            ])
        )
        let serverID = UUID()
        let okData: PanelRenderData = .stat([StatItem(id: "1", label: "CPU", formattedValue: "10%", rawValue: 10, color: .green)])

        var state = DashboardRefreshState()
        let initialQueryGen = state.beginQueryGeneration()
        let optionsGen = state.beginVariableOptionsGeneration()
        state.applyColdDocument(doc, variables: ["env": ".+"], fetchedAt: Date(), preserveMatchingOptions: false)

        state.selectTimeRange(.h24)
        let rangeQueryGen = state.beginQueryGeneration()
        XCTAssertNotEqual(rangeQueryGen, initialQueryGen)
        XCTAssertTrue(state.shouldAcceptVariableOptions(generation: optionsGen))

        let req24 = try XCTUnwrap(state.makeQueryRequest(pendingDocument: nil, pendingVariables: nil, pendingDocumentFetchedAt: nil))
        _ = state.applyQueryResults([1: okData], for: req24, panels: [panel], serverID: serverID, dashboardUID: "loki-opts", durationMs: 15)
        XCTAssertEqual(state.committedSnapshot?.timeRange, .h24)

        XCTAssertTrue(state.shouldAcceptVariableOptions(generation: optionsGen))
        let patched = state.applyVariableOptionsResult(
            for: doc,
            options: ["env": ["prod", "staging"]],
            serverID: serverID,
            dashboardUID: "loki-opts"
        )
        XCTAssertEqual(state.dynamicVariableOptions, ["env": ["prod", "staging"]])
        XCTAssertEqual(patched?.dynamicVariableOptions, ["env": ["prod", "staging"]])
        XCTAssertEqual(patched?.timeRange, .h24)

        state.cancelAllInFlight()
        XCTAssertFalse(state.shouldAcceptVariableOptions(generation: optionsGen))
    }

    @MainActor
    func testPanelCardEqualityDetectsDashboardRenameForPinning() {
        let metrics = DisplayMetrics(isWide: true, prefs: DisplayPreferences())
        let serverID = UUID()
        let oldPin = PinnedPanelConfig(
            serverID: serverID,
            serverName: "Prod",
            dashboardUID: "dash-1",
            dashboardTitle: "Old Title",
            panelID: 4,
            panelTitle: "CPU",
            timeRange: .h6
        )
        let renamedPin = PinnedPanelConfig(
            serverID: serverID,
            serverName: "Prod",
            dashboardUID: "dash-1",
            dashboardTitle: "Renamed Title",
            panelID: 4,
            panelTitle: "CPU",
            timeRange: .h6
        )
        let cardA = StatPanelCard(pinConfig: oldPin, title: "CPU", data: .empty, metrics: metrics, isPinned: false, onTogglePin: {})
        let cardB = StatPanelCard(pinConfig: renamedPin, title: "CPU", data: .empty, metrics: metrics, isPinned: false, onTogglePin: {})
        XCTAssertNotEqual(cardA, cardB)
    }

    func testLokiRedactionResolvesUIDOnlyMixedAndTemplateDatasources() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("girafana-lokiredact-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let serverID = UUID()
        let knownDatasources = [
            DatasourceInfo(id: 1, uid: "prom-uid", name: "Prometheus", type: "prometheus", isDefault: false),
            DatasourceInfo(id: 2, uid: "loki-uid", name: "Loki", type: "loki", isDefault: false),
        ]

        func target(_ ds: DatasourceRef?, expr: String = "up") -> PanelTarget {
            PanelTarget(refId: "A", datasource: ds, expr: expr, rawSql: nil, rawQuery: nil, format: nil, legendFormat: nil, instant: true, range: nil, hide: nil)
        }

        // 1: uid-only Loki panel -> strip
        let uidOnlyLoki = GrafanaPanel(
            id: 1, title: "UID Loki", description: nil, type: "table",
            datasource: DatasourceRef(type: nil, uid: "loki-uid"),
            targets: [target(nil, expr: "{app=\"api\"}")],
            fieldConfig: nil, options: nil, gridPos: nil, panels: nil
        )
        // 2: uid-only Prometheus panel -> keep when knownDatasources resolves it
        let uidOnlyProm = GrafanaPanel(
            id: 2, title: "UID Prom", description: nil, type: "stat",
            datasource: DatasourceRef(type: nil, uid: "prom-uid"),
            targets: [target(nil)],
            fieldConfig: nil, options: nil, gridPos: nil, panels: nil
        )
        // 3: uid-only unknown UID -> strip as possibly Loki
        let uidOnlyUnknown = GrafanaPanel(
            id: 3, title: "UID Unknown", description: nil, type: "table",
            datasource: DatasourceRef(type: nil, uid: "mystery-uid"),
            targets: [target(nil)],
            fieldConfig: nil, options: nil, gridPos: nil, panels: nil
        )
        // 4: Mixed panel with Prom + uid-only Loki target -> strip
        let mixedWithLoki = GrafanaPanel(
            id: 4, title: "Mixed Loki", description: nil, type: "table",
            datasource: DatasourceRef(type: "datasource", uid: "-- Mixed --"),
            targets: [
                target(DatasourceRef(type: nil, uid: "prom-uid")),
                target(DatasourceRef(type: nil, uid: "loki-uid"), expr: "{job=\"app\"}"),
            ],
            fieldConfig: nil, options: nil, gridPos: nil, panels: nil
        )
        // 5: Mixed panel with uid-only Prom + explicit Postgres -> keep
        let mixedNonLoki = GrafanaPanel(
            id: 5, title: "Mixed Non-Loki", description: nil, type: "table",
            datasource: DatasourceRef(type: "datasource", uid: "-- Mixed --"),
            targets: [
                target(DatasourceRef(type: nil, uid: "prom-uid")),
                target(DatasourceRef(type: "postgres", uid: "pg-uid")),
            ],
            fieldConfig: nil, options: nil, gridPos: nil, panels: nil
        )
        // 6: Mixed panel with Prom + templated ${ds} target -> strip
        let mixedWithTemplateDS = GrafanaPanel(
            id: 6, title: "Mixed Template", description: nil, type: "table",
            datasource: DatasourceRef(type: "datasource", uid: "-- Mixed --"),
            targets: [
                target(DatasourceRef(type: "prometheus", uid: "prom-uid")),
                target(DatasourceRef(type: nil, uid: "${ds}")),
            ],
            fieldConfig: nil, options: nil, gridPos: nil, panels: nil
        )
        // 7: Panel with templated ${ds} datasource -> strip
        let templateDSPanel = GrafanaPanel(
            id: 7, title: "Template DS", description: nil, type: "table",
            datasource: DatasourceRef(type: nil, uid: "${ds}"),
            targets: [target(nil)],
            fieldConfig: nil, options: nil, gridPos: nil, panels: nil
        )
        // 8: Panel with explicit type but templated ${ds} UID -> strip
        let typedTemplateDSPanel = GrafanaPanel(
            id: 8, title: "Typed Template DS", description: nil, type: "table",
            datasource: DatasourceRef(type: "prometheus", uid: "${ds}"),
            targets: [target(nil)],
            fieldConfig: nil, options: nil, gridPos: nil, panels: nil
        )
        // 9: Prometheus panel with target-level uid-only Loki override -> strip
        let targetOverrideLoki = GrafanaPanel(
            id: 9, title: "Target Override Loki", description: nil, type: "table",
            datasource: DatasourceRef(type: "prometheus", uid: "prom-uid"),
            targets: [target(DatasourceRef(type: nil, uid: "loki-uid"), expr: "{env=\"prod\"}")],
            fieldConfig: nil, options: nil, gridPos: nil, panels: nil
        )

        let doc = DashboardDocument(
            uid: "redact-ds",
            title: "DS Redaction",
            tags: nil,
            panels: [
                uidOnlyLoki, uidOnlyProm, uidOnlyUnknown,
                mixedWithLoki, mixedNonLoki, mixedWithTemplateDS,
                templateDSPanel, typedTemplateDSPanel, targetOverrideLoki,
            ],
            templating: nil
        )
        let tableVal: PanelRenderData = .table(columns: ["Line"], rows: [["sensitive-row"]])
        let statVal: PanelRenderData = .stat([StatItem(id: "1", label: "Up", formattedValue: "1", rawValue: 1, color: .green)])
        let snapshot = CachedDashboardState(
            serverID: serverID,
            dashboardUID: "redact-ds",
            document: doc,
            panelData: [
                1: tableVal, 2: statVal, 3: tableVal,
                4: tableVal, 5: tableVal, 6: tableVal,
                7: tableVal, 8: tableVal, 9: tableVal,
            ],
            variableValues: [:],
            dynamicVariableOptions: [:],
            timeRange: .h6,
            loadDurationMs: 12,
            updatedAt: Date()
        )

        let sanitized = snapshot.sanitizedForDiskPersistence(knownDatasources: knownDatasources)
        XCTAssertTrue(sanitized.needsRevalidation)
        XCTAssertNil(sanitized.panelData[1])
        XCTAssertEqual(sanitized.panelData[2], statVal)
        XCTAssertNil(sanitized.panelData[3])
        XCTAssertNil(sanitized.panelData[4])
        XCTAssertEqual(sanitized.panelData[5], tableVal)
        XCTAssertNil(sanitized.panelData[6])
        XCTAssertNil(sanitized.panelData[7])
        XCTAssertNil(sanitized.panelData[8])
        XCTAssertNil(sanitized.panelData[9])

        // Without knownDatasources, even uid-only prom-uid is unresolved and must be stripped.
        let sanitizedUnknown = snapshot.sanitizedForDiskPersistence(knownDatasources: [])
        XCTAssertTrue(sanitizedUnknown.needsRevalidation)
        XCTAssertNil(sanitizedUnknown.panelData[2])
        XCTAssertNil(sanitizedUnknown.panelData[5])

        // Disk store resolves uid-only references from the server's saved catalog automatically.
        let diskStore = DashboardCacheStore(directory: tempDir, maxDiskDashboards: 10)
        await diskStore.saveCatalog(
            CachedServerCatalog(
                serverID: serverID,
                dashboards: [],
                datasources: knownDatasources,
                updatedAt: Date(),
                connectionHash: "h-ds"
            ),
            connectionHash: "h-ds"
        )
        let saved = await diskStore.saveDashboard(snapshot, connectionHash: "h-ds")
        XCTAssertTrue(saved)
        let loadedRaw = await diskStore.loadDashboard(uid: "redact-ds", serverID: serverID, connectionHash: "h-ds")
        let loaded = try XCTUnwrap(loadedRaw)
        XCTAssertTrue(loaded.needsRevalidation)
        XCTAssertNil(loaded.panelData[1])
        XCTAssertEqual(loaded.panelData[2], statVal)
        XCTAssertNil(loaded.panelData[3])
        XCTAssertNil(loaded.panelData[4])
        XCTAssertEqual(loaded.panelData[5], tableVal)
        XCTAssertNil(loaded.panelData[6])
        XCTAssertNil(loaded.panelData[7])
        XCTAssertNil(loaded.panelData[8])
        XCTAssertNil(loaded.panelData[9])
    }

    @MainActor
    func testInactivePinnedDashboardIdentityMismatchForcesFullReload() async throws {
        let suiteName = "app.girafana.tests.inactivepin.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("girafana-inactivepin-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let credStore = CredentialStore(service: suiteName, suiteName: suiteName, useKeychain: false)
        let diskStore = DashboardCacheStore(directory: tempDir, maxDiskDashboards: 10)
        let serverA = ServerProfile(name: "Active", baseURL: "https://a.example.com", authMethod: .bearerToken)
        let serverB = ServerProfile(name: "PinnedInactive", baseURL: "https://b.example.com", authMethod: .bearerToken)
        credStore.upsertServer(serverA, token: "glsa_a", makeActive: true)
        credStore.upsertServer(serverB, token: "glsa_b_old", makeActive: false)

        let hashOld = ServerProfile.effectiveConnectionHash(profile: serverB, token: "glsa_b_old", customHeaders: [])
        let doc = DashboardDocument(uid: "pin-dash", title: "Pinned", tags: nil, panels: nil, templating: nil)
        let oldSnap = CachedDashboardState(
            serverID: serverB.id,
            dashboardUID: "pin-dash",
            document: doc,
            panelData: [1: .empty],
            variableValues: ["env": "old-tenant"],
            dynamicVariableOptions: [:],
            timeRange: .h6,
            loadDurationMs: 10,
            updatedAt: Date(),
            connectionHash: hashOld
        )
        await diskStore.saveDashboard(oldSnap, connectionHash: hashOld)

        let state = AppState(store: credStore, cacheStore: diskStore)
        let loadedRaw = await state.loadCachedDashboard(for: "pin-dash", serverID: serverB.id)
        let loaded = try XCTUnwrap(loadedRaw)
        XCTAssertEqual(loaded.connectionHash, hashOld)
        let revBefore = state.connectionRevision(for: serverB.id)

        // State machine tracks the identity under which the document was loaded.
        let refreshState = DashboardRefreshState(initialSnapshot: loaded)
        XCTAssertFalse(refreshState.requiresFullReloadForIdentityMismatch(clientConnectionHash: hashOld, hasPendingDocument: false))

        // Keychain rotates credentials for the inactive pinned server without switching activeServerID.
        credStore.saveToken("glsa_b_new", for: serverB.id)
        let rotatedClient = try await state.makeClientWithHashAsync(for: serverB.id)
        XCTAssertNotEqual(rotatedClient.connectionHash, hashOld)

        // Panel-only query under rotated client hash MUST be rejected in favor of a full reload.
        XCTAssertTrue(refreshState.requiresFullReloadForIdentityMismatch(clientConnectionHash: rotatedClient.connectionHash, hasPendingDocument: false))
        // Once a full reload fetches a pending document, querying with it is allowed.
        XCTAssertFalse(refreshState.requiresFullReloadForIdentityMismatch(clientConnectionHash: rotatedClient.connectionHash, hasPendingDocument: true))

        // Reconciling the inactive server clears stale caches, bumps revision, and installs the new hash.
        let reconciled = state.reconcileInactiveServerConnectionHash(for: serverB.id, observedHash: rotatedClient.connectionHash)
        XCTAssertTrue(reconciled)
        XCTAssertGreaterThan(state.connectionRevision(for: serverB.id), revBefore)
        XCTAssertEqual(state.resolvedConnectionHash(for: serverB.id), rotatedClient.connectionHash)
        await diskStore.drain()
        let oldOnDisk = await diskStore.loadDashboard(uid: "pin-dash", serverID: serverB.id, connectionHash: hashOld)
        XCTAssertNil(oldOnDisk)
    }

    @MainActor
    func testICloudSyncTransientKeychainErrorPreservesCacheWhileMissingClears() async throws {
        let suiteName = "app.girafana.tests.icloudtransient.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("girafana-icloudtransient-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let credStore = CredentialStore(service: suiteName, suiteName: suiteName, useKeychain: false)
        let diskStore = DashboardCacheStore(directory: tempDir, maxDiskDashboards: 10)
        let serverA = ServerProfile(name: "Active", baseURL: "https://a.example.com", authMethod: .bearerToken)
        let serverB = ServerProfile(name: "Inactive", baseURL: "https://b.example.com", authMethod: .bearerToken)
        credStore.upsertServer(serverA, token: "glsa_a", makeActive: true)
        credStore.upsertServer(serverB, token: "glsa_b", makeActive: false)

        final class SyncVerifierMode: @unchecked Sendable {
            enum Mode { case normal, transientError, missing }
            private let lock = NSLock()
            private var mode: Mode = .normal
            func set(_ newMode: Mode) { lock.withLock { mode = newMode } }
            func get() -> Mode { lock.withLock { mode } }
        }
        let modeBox = SyncVerifierMode()
        let state = AppState(
            store: credStore,
            cacheStore: diskStore,
            syncCredentialVerifier: { profile, store in
                switch modeBox.get() {
                case .normal:
                    return AppState.defaultSyncCredentialVerifier(for: profile, store: store)
                case .transientError:
                    return .transientError
                case .missing:
                    return .missing
                }
            }
        )

        let hashA = try XCTUnwrap(state.resolvedConnectionHash(for: serverA.id))
        let hashB = ServerProfile.effectiveConnectionHash(profile: serverB, token: "glsa_b", customHeaders: [])
        let snapA = CachedDashboardState(
            serverID: serverA.id,
            dashboardUID: "dash-a",
            document: DashboardDocument(uid: "dash-a", title: "Dash A", tags: nil, panels: nil, templating: nil),
            panelData: [1: .empty],
            variableValues: [:],
            dynamicVariableOptions: [:],
            timeRange: .h6,
            loadDurationMs: 10,
            updatedAt: Date()
        )
        let snapB = CachedDashboardState(
            serverID: serverB.id,
            dashboardUID: "dash-b",
            document: DashboardDocument(uid: "dash-b", title: "Dash B", tags: nil, panels: nil, templating: nil),
            panelData: [1: .empty],
            variableValues: [:],
            dynamicVariableOptions: [:],
            timeRange: .h6,
            loadDurationMs: 10,
            updatedAt: Date(),
            connectionHash: hashB
        )
        state.cacheDashboard(snapA)
        await diskStore.saveDashboard(snapB, connectionHash: hashB)
        await diskStore.drain()
        // Also verify inactive server B once so previousHashes[serverB.id] is populated.
        _ = await state.loadCachedDashboard(for: "dash-b", serverID: serverB.id)

        // Simulate iCloud sync reconciliation while Keychain returns a transient error (e.g. locked device).
        modeBox.set(.transientError)
        state.applyICloudSyncResult(previousActiveID: serverA.id)
        await diskStore.drain()

        XCTAssertTrue(state.hasToken)
        XCTAssertEqual(state.resolvedConnectionHash(for: serverA.id), hashA)
        XCTAssertNotNil(state.cachedDashboard(for: "dash-a", serverID: serverA.id))
        let diskAStillPresent = await diskStore.loadDashboard(uid: "dash-a", serverID: serverA.id, connectionHash: hashA)
        let diskBStillPresent = await diskStore.loadDashboard(uid: "dash-b", serverID: serverB.id, connectionHash: hashB)
        XCTAssertEqual(diskAStillPresent?.document.title, "Dash A")
        XCTAssertEqual(diskBStillPresent?.document.title, "Dash B")

        // When Keychain explicitly reports missing credentials, reconciliation DOES clear caches.
        modeBox.set(.missing)
        state.applyICloudSyncResult(previousActiveID: serverA.id)
        await diskStore.drain()

        XCTAssertFalse(state.hasToken)
        XCTAssertNil(state.resolvedConnectionHash(for: serverA.id))
        XCTAssertNil(state.cachedDashboard(for: "dash-a", serverID: serverA.id))
        let diskACleared = await diskStore.loadDashboard(uid: "dash-a", serverID: serverA.id, connectionHash: hashA)
        let diskBCleared = await diskStore.loadDashboard(uid: "dash-b", serverID: serverB.id, connectionHash: hashB)
        XCTAssertNil(diskACleared)
        XCTAssertNil(diskBCleared)
    }

    func testRevalidationPreservesUserEditedVariablesWithoutKeepingRedactedDefaults() throws {
        let promDS = DatasourceRef(type: "prometheus", uid: "prom")
        let panel = GrafanaPanel(
            id: 1, title: "CPU", description: nil, type: "stat", datasource: promDS,
            targets: [PanelTarget(refId: "A", datasource: nil, expr: "up", rawSql: nil, rawQuery: nil, format: nil, legendFormat: nil, instant: true, range: nil, hide: nil)],
            fieldConfig: nil, options: nil, gridPos: nil, panels: nil
        )
        let liveDoc = DashboardDocument(
            uid: "reval-vars",
            title: "Reval Vars",
            tags: nil,
            panels: [panel],
            templating: TemplatingSection(list: [
                TemplateVariable(
                    name: "search",
                    label: "Search",
                    type: "textbox",
                    query: .string("level=error"),
                    includeAll: nil,
                    allValue: nil,
                    current: VariableCurrent(text: .string("level=error"), value: .string("level=error"))
                ),
                TemplateVariable(
                    name: "other_search",
                    label: "Other Search",
                    type: "textbox",
                    query: .string("service=api"),
                    includeAll: nil,
                    allValue: nil,
                    current: VariableCurrent(text: .string("service=api"), value: .string("service=api"))
                ),
                TemplateVariable(
                    name: "env",
                    label: "Env",
                    type: "custom",
                    query: .string("prod,staging"),
                    includeAll: false,
                    allValue: nil,
                    current: VariableCurrent(text: .string("prod"), value: .string("prod"))
                ),
                TemplateVariable(
                    name: "region",
                    label: "Region",
                    type: "custom",
                    query: .string("us-east,eu-west"),
                    includeAll: false,
                    allValue: nil,
                    current: VariableCurrent(text: .string("us-east"), value: .string("us-east"))
                ),
            ])
        )
        let serverID = UUID()
        let okData: PanelRenderData = .stat([StatItem(id: "1", label: "CPU", formattedValue: "10%", rawValue: 10, color: .green)])

        let rawSnapshot = CachedDashboardState(
            serverID: serverID,
            dashboardUID: "reval-vars",
            document: liveDoc,
            panelData: [1: okData],
            variableValues: ["search": "old-secret", "other_search": "old-other", "env": "prod", "region": "eu-west"],
            dynamicVariableOptions: [:],
            timeRange: .h6,
            loadDurationMs: 15,
            updatedAt: Date(),
            connectionHash: "h1"
        )
        let redacted = rawSnapshot.sanitizedForDiskPersistence()
        XCTAssertTrue(redacted.needsRevalidation)
        XCTAssertEqual(redacted.variableValues["search"], "")
        XCTAssertEqual(redacted.variableValues["other_search"], "")

        // Rehydrate redacted snapshot: before any user edits, nothing is preserved (no redacted "" kept).
        var state = DashboardRefreshState(initialSnapshot: redacted)
        XCTAssertFalse(state.canRunPanelOnlyQuery(isStateAligned: true))
        XCTAssertEqual(state.preservedVariablesForDocumentFetch(preserveAllWhenClean: false), [:])
        let defaultVars = DashboardRefreshState.resolvedVariables(for: liveDoc, preserving: state.preservedVariablesForDocumentFetch(preserveAllWhenClean: false))
        XCTAssertEqual(defaultVars["search"], "level=error")
        XCTAssertEqual(defaultVars["other_search"], "service=api")
        XCTAssertEqual(defaultVars["env"], "prod")
        XCTAssertEqual(defaultVars["region"], "us-east")

        // User submits a new textbox value for `search` and picks `staging` for `env` while the
        // redacted snapshot is still showing. Untouched `other_search` stays redacted and must NOT be kept.
        state.selectVariable(name: "search", value: "panic")
        state.selectVariable(name: "env", value: "staging")
        XCTAssertFalse(state.canRunPanelOnlyQuery(isStateAligned: true))

        let preserved = state.preservedVariablesForDocumentFetch(preserveAllWhenClean: false)
        XCTAssertEqual(preserved, ["search": "panic", "env": "staging"])

        let resolvedDuringReval = DashboardRefreshState.resolvedVariables(for: liveDoc, preserving: preserved)
        XCTAssertEqual(resolvedDuringReval["search"], "panic")
        XCTAssertEqual(resolvedDuringReval["env"], "staging")
        XCTAssertEqual(resolvedDuringReval["other_search"], "service=api")
        XCTAssertEqual(resolvedDuringReval["region"], "us-east")

        // Commit the live full-reload result and verify needsRevalidation clears while edits persist.
        let req = try XCTUnwrap(state.makeQueryRequest(
            pendingDocument: liveDoc,
            pendingVariables: resolvedDuringReval,
            pendingDocumentFetchedAt: Date(),
            pendingDocumentConnectionHash: "h1"
        ))
        let committed = try XCTUnwrap(state.applyQueryResults(
            [1: okData],
            for: req,
            panels: [panel],
            serverID: serverID,
            dashboardUID: "reval-vars",
            durationMs: 14
        ))
        XCTAssertFalse(committed.needsRevalidation)
        XCTAssertEqual(committed.variableValues["search"], "panic")
        XCTAssertEqual(committed.variableValues["env"], "staging")
        XCTAssertEqual(committed.variableValues["other_search"], "service=api")
        XCTAssertTrue(state.userEditedVariableNames.isEmpty)
        XCTAssertTrue(state.canRunPanelOnlyQuery(isStateAligned: true))
    }

    @MainActor
    func testTransientKeychainErrorFailsClientConstructionWithoutTriggeringRotation() async throws {
        let suiteName = "app.girafana.tests.transientclient.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("girafana-transientclient-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let server = ServerProfile(name: "ProxyServer", baseURL: "https://proxy.example.com", authMethod: .bearerToken)
        let headers = [CustomHTTPHeader(name: "X-Proxy-Auth", value: "proxy-secret")]
        let tokenAccount = "grafana-token-\(server.id.uuidString)"
        let headersAccount = "grafana-headers-\(server.id.uuidString)"
        let tokenData = Data("glsa_valid_token".utf8)
        let headersData = try JSONEncoder().encode(headers)

        final class KeychainFaultBox: @unchecked Sendable {
            enum Fault { case none, headersTransient, tokenTransient }
            private let lock = NSLock()
            private var fault: Fault = .none
            func set(_ newFault: Fault) { lock.withLock { fault = newFault } }
            func get() -> Fault { lock.withLock { fault } }
        }
        let faultBox = KeychainFaultBox()

        let credStore = CredentialStore(
            service: suiteName,
            suiteName: suiteName,
            useKeychain: false,
            keychainDataReader: { account in
                let fault = faultBox.get()
                if account == tokenAccount {
                    return fault == .tokenTransient ? .transientError(errSecInteractionNotAllowed) : .found(tokenData)
                }
                if account == headersAccount {
                    return fault == .headersTransient ? .transientError(errSecInteractionNotAllowed) : .found(headersData)
                }
                return .notFound
            }
        )
        let diskStore = DashboardCacheStore(directory: tempDir, maxDiskDashboards: 10)
        // Persist server profile metadata in registry without writing token/headers to UserDefaults fallback.
        credStore.upsertServer(server, token: nil, customHeaders: nil, makeActive: true)

        let state = AppState(store: credStore, cacheStore: diskStore)
        let expectedHash = try XCTUnwrap(state.resolvedConnectionHash(for: server.id))
        let initialClient = try await state.makeClientWithHashAsync(for: server.id)
        XCTAssertEqual(initialClient.connectionHash, expectedHash)

        let snap = CachedDashboardState(
            serverID: server.id,
            dashboardUID: "proxy-dash",
            document: DashboardDocument(uid: "proxy-dash", title: "Proxy Dash", tags: nil, panels: nil, templating: nil),
            panelData: [1: .empty],
            variableValues: [:],
            dynamicVariableOptions: [:],
            timeRange: .h6,
            loadDurationMs: 10,
            updatedAt: Date()
        )
        state.cacheDashboard(snap)
        await diskStore.drain()
        let revBefore = state.connectionRevision(for: server.id)

        // 1. Transient Keychain error on custom headers must FAIL client construction with
        // `.keychainUnavailable` instead of substituting `[]` and looking like a rotation.
        faultBox.set(.headersTransient)
        do {
            _ = try await state.makeClientWithHashAsync(for: server.id)
            XCTFail("Expected GrafanaError.keychainUnavailable on transient headers error")
        } catch GrafanaError.keychainUnavailable(let status) {
            XCTAssertEqual(status, errSecInteractionNotAllowed)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertEqual(state.connectionRevision(for: server.id), revBefore)
        XCTAssertEqual(state.resolvedConnectionHash(for: server.id), expectedHash)
        XCTAssertNotNil(state.cachedDashboard(for: "proxy-dash", serverID: server.id))

        // 2. Transient Keychain error on token must also FAIL with `.keychainUnavailable` (not `.missingCredentials`).
        faultBox.set(.tokenTransient)
        do {
            _ = try await state.makeClientWithHashAsync(for: server.id)
            XCTFail("Expected GrafanaError.keychainUnavailable on transient token error")
        } catch GrafanaError.keychainUnavailable(let status) {
            XCTAssertEqual(status, errSecInteractionNotAllowed)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertEqual(state.connectionRevision(for: server.id), revBefore)
        XCTAssertEqual(state.resolvedConnectionHash(for: server.id), expectedHash)

        // 3. Recovery: once Keychain succeeds again, client hash matches original and cache stays intact.
        faultBox.set(.none)
        let recoveredClient = try await state.makeClientWithHashAsync(for: server.id)
        XCTAssertEqual(recoveredClient.connectionHash, expectedHash)
        let diskStillPresent = await diskStore.loadDashboard(uid: "proxy-dash", serverID: server.id, connectionHash: expectedHash)
        XCTAssertEqual(diskStillPresent?.document.title, "Proxy Dash")
    }

    @MainActor
    func testICloudReconciliationVerifiesActiveCredentialOnceAndUpdatesHasToken() {
        let suiteName = "app.girafana.tests.icloudsinglelookup.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("girafana-icloudsinglelookup-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let credStore = CredentialStore(service: suiteName, suiteName: suiteName, useKeychain: false)
        let diskStore = DashboardCacheStore(directory: tempDir, maxDiskDashboards: 10)
        let server = ServerProfile(name: "Active", baseURL: "https://a.example.com", authMethod: .bearerToken)
        credStore.upsertServer(server, token: "glsa_a", makeActive: true)

        final class CounterBox: @unchecked Sendable {
            private let lock = NSLock()
            private var counts: [UUID: Int] = [:]
            private var returnTransient = true
            func setTransient(_ value: Bool) { lock.withLock { returnTransient = value } }
            func resetCounts() { lock.withLock { counts.removeAll() } }
            func count(for id: UUID) -> Int { lock.withLock { counts[id] ?? 0 } }
            func recordAndShouldBeTransient(for id: UUID) -> Bool {
                lock.withLock {
                    counts[id, default: 0] += 1
                    return returnTransient
                }
            }
        }
        let box = CounterBox()
        // Cold launch hits a transient Keychain error, so server starts unverified (`hasToken == false`).
        let state = AppState(
            store: credStore,
            cacheStore: diskStore,
            syncCredentialVerifier: { profile, store in
                if box.recordAndShouldBeTransient(for: profile.id) {
                    return .transientError
                }
                return AppState.defaultSyncCredentialVerifier(for: profile, store: store)
            }
        )
        XCTAssertFalse(state.hasToken)

        // Next iCloud sync reconciliation succeeds: must read active credentials ONCE and set `hasToken = true`.
        box.resetCounts()
        box.setTransient(false)
        state.applyICloudSyncResult(previousActiveID: server.id)

        XCTAssertEqual(box.count(for: server.id), 1)
        XCTAssertTrue(state.hasToken)
        XCTAssertNotNil(state.resolvedConnectionHash(for: server.id))
    }

    @MainActor
    func testInactiveServerWithDefaultLokiUIDStillResolvesPromUIDFromDiskCatalog() async throws {
        let suiteName = "app.girafana.tests.inactivelokimerge.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("girafana-inactivelokimerge-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let credStore = CredentialStore(service: suiteName, suiteName: suiteName, useKeychain: false)
        let diskStore = DashboardCacheStore(directory: tempDir, maxDiskDashboards: 10)
        let serverA = ServerProfile(name: "Active", baseURL: "https://a.example.com", authMethod: .bearerToken)
        let serverB = ServerProfile(
            name: "InactivePinned",
            baseURL: "https://b.example.com",
            defaultLokiUID: "loki-uid",
            authMethod: .bearerToken
        )
        credStore.upsertServer(serverA, token: "glsa_a", makeActive: true)
        credStore.upsertServer(serverB, token: "glsa_b", makeActive: false)

        let hashB = ServerProfile.effectiveConnectionHash(profile: serverB, token: "glsa_b", customHeaders: [])
        let catalogB = CachedServerCatalog(
            serverID: serverB.id,
            dashboards: [],
            datasources: [
                DatasourceInfo(id: 1, uid: "prom-uid", name: "Prometheus", type: "prometheus", isDefault: false),
                DatasourceInfo(id: 2, uid: "loki-uid", name: "Loki", type: "loki", isDefault: false),
            ],
            updatedAt: Date(),
            connectionHash: hashB
        )
        await diskStore.saveCatalog(catalogB, connectionHash: hashB)

        let state = AppState(store: credStore, cacheStore: diskStore)
        // Verify inactive server B without hydrating its catalog into RAM (`serverCatalogCache[B]` stays nil).
        state.reconcileInactiveServerConnectionHash(for: serverB.id, observedHash: hashB)

        let promPanel = GrafanaPanel(
            id: 1, title: "Prom UID-Only", description: nil, type: "stat",
            datasource: DatasourceRef(type: nil, uid: "prom-uid"),
            targets: [PanelTarget(refId: "A", datasource: nil, expr: "up", rawSql: nil, rawQuery: nil, format: nil, legendFormat: nil, instant: true, range: nil, hide: nil)],
            fieldConfig: nil, options: nil, gridPos: nil, panels: nil
        )
        let lokiPanel = GrafanaPanel(
            id: 2, title: "Loki UID-Only", description: nil, type: "table",
            datasource: DatasourceRef(type: nil, uid: "loki-uid"),
            targets: [PanelTarget(refId: "A", datasource: nil, expr: "{job=\"app\"}", rawSql: nil, rawQuery: nil, format: nil, legendFormat: nil, instant: true, range: nil, hide: nil)],
            fieldConfig: nil, options: nil, gridPos: nil, panels: nil
        )
        let statVal: PanelRenderData = .stat([StatItem(id: "1", label: "Up", formattedValue: "1", rawValue: 1, color: .green)])
        let lokiVal: PanelRenderData = .table(columns: ["Line"], rows: [["secret-log"]])
        let snapB = CachedDashboardState(
            serverID: serverB.id,
            dashboardUID: "inactive-uid-dash",
            document: DashboardDocument(uid: "inactive-uid-dash", title: "Inactive", tags: nil, panels: [promPanel, lokiPanel], templating: nil),
            panelData: [1: statVal, 2: lokiVal],
            variableValues: [:],
            dynamicVariableOptions: [:],
            timeRange: .h6,
            loadDurationMs: 12,
            updatedAt: Date()
        )
        state.cacheDashboard(snapB, expectedConnectionHash: hashB)
        await diskStore.drain()

        let loadedRaw = await diskStore.loadDashboard(uid: "inactive-uid-dash", serverID: serverB.id, connectionHash: hashB)
        let loaded = try XCTUnwrap(loadedRaw)
        // Known Prometheus uid-only panel resolved from on-disk catalog is KEPT; Loki panel is STRIPPED.
        XCTAssertEqual(loaded.panelData[1], statVal)
        XCTAssertNil(loaded.panelData[2])
        XCTAssertTrue(loaded.needsRevalidation)
    }

    func testDatasourceRefDecodesPlainStringsAndIntegratesWithRedaction() throws {
        let json = """
        {
          "uid": "legacy-ds",
          "title": "Legacy Dashboard",
          "panels": [
            {
              "id": 1,
              "title": "String UID Loki",
              "type": "table",
              "datasource": "loki-uid",
              "targets": [{ "refId": "A", "expr": "{app=\\"api\\"}" }]
            },
            {
              "id": 2,
              "title": "String Name Prom",
              "type": "stat",
              "datasource": "Prometheus",
              "targets": [{ "refId": "A", "expr": "up" }]
            },
            {
              "id": 3,
              "title": "String Mixed",
              "type": "table",
              "datasource": "-- Mixed --",
              "targets": [
                { "refId": "A", "datasource": "Prometheus", "expr": "up" },
                { "refId": "B", "datasource": "Loki Logs", "expr": "{job=\\"app\\"}" }
              ]
            },
            {
              "id": 4,
              "title": "String Template",
              "type": "table",
              "datasource": "${ds}",
              "targets": [{ "refId": "A", "expr": "up" }]
            },
            {
              "id": 5,
              "title": "Object Prom",
              "type": "stat",
              "datasource": { "type": "prometheus", "uid": "prom-uid" },
              "targets": [{ "refId": "A", "expr": "up" }]
            },
            {
              "id": 6,
              "title": "Empty String DS",
              "type": "table",
              "datasource": "   ",
              "targets": [{ "refId": "A", "expr": "up" }]
            }
          ]
        }
        """

        let doc = try JSONDecoder().decode(DashboardDocument.self, from: Data(json.utf8))
        let panels = try XCTUnwrap(doc.panels)
        XCTAssertEqual(panels.count, 6)
        XCTAssertEqual(panels[0].datasource, DatasourceRef(type: nil, uid: "loki-uid"))
        XCTAssertEqual(panels[1].datasource, DatasourceRef(type: nil, uid: "Prometheus"))
        XCTAssertEqual(panels[2].datasource, DatasourceRef(type: nil, uid: "-- Mixed --"))
        XCTAssertEqual(panels[2].targets?[1].datasource, DatasourceRef(type: nil, uid: "Loki Logs"))
        XCTAssertEqual(panels[3].datasource, DatasourceRef(type: nil, uid: "${ds}"))
        XCTAssertEqual(panels[4].datasource, DatasourceRef(type: "prometheus", uid: "prom-uid"))
        XCTAssertEqual(panels[5].datasource, DatasourceRef(type: nil, uid: nil))

        // Verify disk redaction resolves string UIDs and names cleanly and strips Loki/mixed/template/empty.
        let knownDatasources = [
            DatasourceInfo(id: 1, uid: "prom-uid", name: "Prometheus", type: "prometheus", isDefault: false),
            DatasourceInfo(id: 2, uid: "loki-uid", name: "Loki Logs", type: "loki", isDefault: false),
        ]
        let statVal: PanelRenderData = .stat([StatItem(id: "1", label: "Up", formattedValue: "1", rawValue: 1, color: .green)])
        let tableVal: PanelRenderData = .table(columns: ["Line"], rows: [["row"]])
        let snap = CachedDashboardState(
            serverID: UUID(),
            dashboardUID: "legacy-ds",
            document: doc,
            panelData: [1: tableVal, 2: statVal, 3: tableVal, 4: tableVal, 5: statVal, 6: tableVal],
            variableValues: [:],
            dynamicVariableOptions: [:],
            timeRange: .h6,
            loadDurationMs: 10,
            updatedAt: Date()
        )
        let sanitized = snap.sanitizedForDiskPersistence(knownDatasources: knownDatasources)
        XCTAssertNil(sanitized.panelData[1])
        XCTAssertEqual(sanitized.panelData[2], statVal)
        XCTAssertNil(sanitized.panelData[3])
        XCTAssertNil(sanitized.panelData[4])
        XCTAssertEqual(sanitized.panelData[5], statVal)
        XCTAssertNil(sanitized.panelData[6])
        XCTAssertTrue(sanitized.needsRevalidation)
    }

    @MainActor
    func testRapidServerSwitchesPersistLatestSelectionInOrder() async {
        let suiteName = "app.girafana.tests.switchorder.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("girafana-switchorder-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let credStore = CredentialStore(service: suiteName, suiteName: suiteName, useKeychain: false)
        let diskStore = DashboardCacheStore(directory: tempDir, maxDiskDashboards: 10)
        let serverA = ServerProfile(name: "A", baseURL: "https://a.example.com", authMethod: .bearerToken)
        let serverB = ServerProfile(name: "B", baseURL: "https://b.example.com", authMethod: .bearerToken)
        let serverC = ServerProfile(name: "C", baseURL: "https://c.example.com", authMethod: .bearerToken)
        let serverD = ServerProfile(name: "D", baseURL: "https://d.example.com", authMethod: .bearerToken)
        credStore.upsertServer(serverA, token: "glsa_a", makeActive: true)
        credStore.upsertServer(serverB, token: "glsa_b", makeActive: false)
        credStore.upsertServer(serverC, token: "glsa_c", makeActive: false)
        credStore.upsertServer(serverD, token: "glsa_d", makeActive: false)

        final class WriteRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var written: [UUID] = []
            func record(_ id: UUID) { lock.withLock { written.append(id) } }
            func snapshot() -> [UUID] { lock.withLock { written } }
        }
        let recorder = WriteRecorder()
        let firstWriteGate = AlertTestGate<Void>()
        let finalWriteDone = expectation(description: "Final server selection persisted")

        let state = AppState(
            store: credStore,
            cacheStore: diskStore,
            activeServerWriter: { store, serverID in
                if serverID == serverB.id {
                    await firstWriteGate.pause()
                }
                recorder.record(serverID)
                store.setActiveServer(id: serverID)
                if serverID == serverD.id {
                    finalWriteDone.fulfill()
                }
            }
        )

        // Start switch to B and pause its store write mid-flight.
        let switchB = Task { await state.switchServer(to: serverB.id) }
        await firstWriteGate.waitUntilPaused()

        // Rapidly switch to C then D synchronously on MainActor while B's write is still paused.
        state.selectServerAndTab(serverID: serverC.id, tab: .dashboards)
        state.selectServerAndTab(serverID: serverD.id, tab: .dashboards)

        // Release B's slow write and wait for the final selection (D) to persist.
        firstWriteGate.resume(returning: ())
        await switchB.value
        await fulfillment(of: [finalWriteDone], timeout: 5)

        XCTAssertEqual(state.activeServerID, serverD.id)
        XCTAssertEqual(credStore.loadActiveServerID(), serverD.id)
        // B completed first, superseded C was skipped, and D landed last.
        XCTAssertEqual(recorder.snapshot(), [serverB.id, serverD.id])
    }

    func testLokiVariableOptionsTimeoutAndLateUIDArrivalKeepRestartArmed() async throws {
        let promDS = DatasourceRef(type: "prometheus", uid: "prom")
        let panel = GrafanaPanel(
            id: 1, title: "CPU", description: nil, type: "stat", datasource: promDS,
            targets: [PanelTarget(refId: "A", datasource: nil, expr: "up", rawSql: nil, rawQuery: nil, format: nil, legendFormat: nil, instant: true, range: nil, hide: nil)],
            fieldConfig: nil, options: nil, gridPos: nil, panels: nil
        )
        let doc = DashboardDocument(
            uid: "loki-retry",
            title: "Loki Retry",
            tags: nil,
            panels: [panel],
            templating: TemplatingSection(list: [
                TemplateVariable(name: "env", label: "Env", type: "query", query: .string("label_values(cluster)"), includeAll: true, allValue: ".+", current: nil),
                TemplateVariable(name: "pod", label: "Pod", type: "query", query: .string("label_values(pod)"), includeAll: true, allValue: ".+", current: nil),
            ])
        )
        let serverID = UUID()
        let okData: PanelRenderData = .stat([StatItem(id: "1", label: "CPU", formattedValue: "10%", rawValue: 10, color: .green)])

        // 1. fetchVariableOptions distinguishes partial timeout/error from clean success.
        let partialFetch = await DashboardDetailView.fetchVariableOptions(
            queryVars: [("env", "cluster"), ("pod", "pod")]
        ) { label in
            if label == "pod" {
                throw URLError(.timedOut)
            }
            return ["prod", "staging"]
        }
        XCTAssertFalse(partialFetch.allSucceeded)
        XCTAssertEqual(partialFetch.options, ["env": ["prod", "staging"]])

        let cleanFetch = await DashboardDetailView.fetchVariableOptions(
            queryVars: [("env", "cluster"), ("pod", "pod")]
        ) { label in
            label == "cluster" ? ["prod", "staging"] : ["api-1", "api-2"]
        }
        XCTAssertTrue(cleanFetch.allSucceeded)
        XCTAssertEqual(cleanFetch.options, ["env": ["prod", "staging"], "pod": ["api-1", "api-2"]])

        // 2. State machine keeps `needsVariableOptionsRestart == true` after timeout or missing Loki UID.
        var state = DashboardRefreshState()
        state.applyColdDocument(doc, variables: ["env": ".+", "pod": ".+"], fetchedAt: Date(), connectionHash: "h1", preserveMatchingOptions: false)
        let req = try XCTUnwrap(state.makeQueryRequest(pendingDocument: nil, pendingVariables: nil, pendingDocumentFetchedAt: nil))
        _ = state.applyQueryResults([1: okData], for: req, panels: [panel], serverID: serverID, dashboardUID: "loki-retry", durationMs: 12)
        XCTAssertTrue(state.needsVariableOptionsRestart)

        // Partial timeout merges succeeded options while keeping restart armed.
        let partialSnap = state.applyVariableOptionsResult(
            for: doc,
            options: partialFetch.options,
            complete: partialFetch.allSucceeded,
            serverID: serverID,
            dashboardUID: "loki-retry"
        )
        XCTAssertEqual(state.dynamicVariableOptions, ["env": ["prod", "staging"]])
        XCTAssertTrue(state.needsVariableOptionsRestart)
        XCTAssertEqual(partialSnap?.variableOptionsLoaded, false)

        // Subsequent total timeout does not wipe already-fetched options and keeps restart armed.
        _ = state.applyVariableOptionsResult(
            for: doc,
            options: [:],
            complete: false,
            serverID: serverID,
            dashboardUID: "loki-retry"
        )
        XCTAssertEqual(state.dynamicVariableOptions, ["env": ["prod", "staging"]])
        XCTAssertTrue(state.needsVariableOptionsRestart)

        // Complete retry marks options loaded and clears restart flag.
        let completeSnap = state.applyVariableOptionsResult(
            for: doc,
            options: cleanFetch.options,
            complete: cleanFetch.allSucceeded,
            serverID: serverID,
            dashboardUID: "loki-retry"
        )
        XCTAssertEqual(state.dynamicVariableOptions, ["env": ["prod", "staging"], "pod": ["api-1", "api-2"]])
        XCTAssertFalse(state.needsVariableOptionsRestart)
        XCTAssertEqual(completeSnap?.variableOptionsLoaded, true)

        // Missing Loki UID explicitly re-arms restart when a refresh finds no UID yet.
        state.markVariableOptionsIncomplete(for: doc)
        XCTAssertTrue(state.needsVariableOptionsRestart)
        XCTAssertEqual(state.committedSnapshot?.variableOptionsLoaded, false)

        // Staged incomplete result on a pending document preserves `variableOptionsLoaded == false` after commit.
        let docV2 = DashboardDocument(
            uid: "loki-retry",
            title: "Loki Retry V2",
            tags: nil,
            panels: [panel],
            templating: doc.templating
        )
        _ = state.applyVariableOptionsResult(
            for: docV2,
            options: ["env": ["prod"]],
            complete: false,
            serverID: serverID,
            dashboardUID: "loki-retry"
        )
        let reqV2 = try XCTUnwrap(state.makeQueryRequest(
            pendingDocument: docV2,
            pendingVariables: ["env": ".+", "pod": ".+"],
            pendingDocumentFetchedAt: Date(),
            pendingDocumentConnectionHash: "h1"
        ))
        let committedV2 = try XCTUnwrap(state.applyQueryResults([1: okData], for: reqV2, panels: [panel], serverID: serverID, dashboardUID: "loki-retry", durationMs: 14))
        XCTAssertEqual(committedV2.dynamicVariableOptions["env"], ["prod"])
        XCTAssertFalse(committedV2.variableOptionsLoaded)
        XCTAssertTrue(state.needsVariableOptionsRestart)
    }
}

#if os(iOS)
private final class FakeBackgroundRefreshTask: BackgroundRefreshTaskHandling, @unchecked Sendable {
    private let lock = NSLock()
    private var _expirationHandler: (() -> Void)?
    private var _hadExpirationHandlerAtCompletion = false
    private var _completionResults: [Bool] = []
    private var _onComplete: (@Sendable (Bool) -> Void)?

    var expirationHandler: (() -> Void)? {
        get { lock.withLock { _expirationHandler } }
        set { lock.withLock { _expirationHandler = newValue } }
    }

    var onComplete: (@Sendable (Bool) -> Void)? {
        get { lock.withLock { _onComplete } }
        set { lock.withLock { _onComplete = newValue } }
    }

    var hadExpirationHandlerAtCompletion: Bool {
        lock.withLock { _hadExpirationHandlerAtCompletion }
    }

    var completionResults: [Bool] {
        lock.withLock { _completionResults }
    }

    func setTaskCompleted(success: Bool) {
        let callback: (@Sendable (Bool) -> Void)? = lock.withLock {
            _hadExpirationHandlerAtCompletion = _expirationHandler != nil
            _completionResults.append(success)
            _expirationHandler = nil
            return _onComplete
        }
        callback?(success)
    }
}
#endif

private func alertSnapshot(_ ids: String...) -> AlertsSnapshot {
    AlertsSnapshot(activeAlerts: ids.map { id in
        GrafanaActiveAlert(
            id: id, name: id, summary: "", description: "", severity: .critical, state: "active",
            source: "Grafana", startsAt: nil, labels: [:], annotations: [:], generatorURL: nil
        )
    }, rules: [])
}

@MainActor
private final class AlertTestGate<Value: Sendable> {
    private let ready = XCTestExpectation(description: "Operation reached the test gate")
    private var continuation: CheckedContinuation<Value, Never>?

    func pause() async -> Value {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            ready.fulfill()
        }
    }

    func waitUntilPaused() async {
        let result = await XCTWaiter.fulfillment(of: [ready], timeout: 5)
        XCTAssertEqual(result, .completed)
    }

    func resume(returning value: Value) {
        continuation?.resume(returning: value)
        continuation = nil
    }
}

private final class StubAlertsURLProtocol: URLProtocol {
    nonisolated(unsafe) static var responses: [String: (Int, String)] = [:]

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let path = request.url?.path ?? ""
        let (status, body) = Self.responses[path] ?? (404, "")
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
