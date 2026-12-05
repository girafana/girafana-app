import XCTest
@testable import Girafana

final class GrafanaAdminSetupTests: XCTestCase {
    typealias Route = NotificationPolicyPlanner.Route

    override func setUp() {
        super.setUp()
        StubGrafanaURLProtocol.reset()
    }

    // MARK: Notification policy plan

    func testPolicyPlanForADefaultTreeKeepsTheDefaultContactPoint() {
        let tree = route(#"{"receiver":"empty","group_by":["grafana_folder","alertname"]}"#)
        let planned = NotificationPolicyPlanner.addingInstantPush(receiver: "Girafana", to: tree)

        XCTAssertEqual(planned["group_by"], tree["group_by"])
        XCTAssertEqual(NotificationPolicyPlanner.routes(of: planned), [
            ["receiver": .string("Girafana"), "continue": .bool(true)],
            ["receiver": .string("empty")],
        ])
        assertRoutesLikeBefore(tree, planned, alerts: [["alertname": "Disk"]])
    }

    func testPolicyPlanKeepsUserPoliciesInOrder() {
        let tree = route(#"""
        {"receiver":"email","routes":[
          {"receiver":"pager","object_matchers":[["severity","=","critical"]]},
          {"receiver":"chat","object_matchers":[["team","=","web"]],"group_wait":"10s"}
        ]}
        """#)
        let planned = NotificationPolicyPlanner.addingInstantPush(receiver: "Girafana", to: tree)

        XCTAssertEqual(NotificationPolicyPlanner.routes(of: planned).map { $0["receiver"]?.stringValue }, [
            "Girafana", "pager", "chat", "email",
        ])
        assertRoutesLikeBefore(tree, planned, alerts: [
            ["severity": "critical", "team": "web"],
            ["team": "web"],
            ["alertname": "Other"],
        ])
    }

    func testPolicyPlanAddsNoFallbackAfterAPolicyThatCatchesEverything() {
        let tree = route(#"""
        {"receiver":"email","routes":[
          {"receiver":"pager","object_matchers":[["severity","=","critical"]]},
          {"receiver":"chat"}
        ]}
        """#)
        let planned = NotificationPolicyPlanner.addingInstantPush(receiver: "Girafana", to: tree)

        XCTAssertEqual(NotificationPolicyPlanner.routes(of: planned).map { $0["receiver"]?.stringValue }, [
            "Girafana", "pager", "chat",
        ])
        assertRoutesLikeBefore(tree, planned, alerts: [["severity": "critical"], ["alertname": "Other"]])
    }

    func testPolicyPlanWrapsPoliciesThatContinue() {
        // An alert that only matches `audit` (which continues) never reached `email` before; a
        // fallback at the end would wrongly send it there, so the user's policies move under a wrapper.
        let tree = route(#"""
        {"receiver":"email","routes":[
          {"receiver":"audit","object_matchers":[["team","=","web"]],"continue":true},
          {"receiver":"pager","object_matchers":[["severity","=","critical"]]}
        ]}
        """#)
        let planned = NotificationPolicyPlanner.addingInstantPush(receiver: "Girafana", to: tree)

        let top = NotificationPolicyPlanner.routes(of: planned)
        XCTAssertEqual(top.count, 2)
        XCTAssertEqual(top[1]["receiver"], .string("email"))
        XCTAssertEqual(NotificationPolicyPlanner.routes(of: top[1]), NotificationPolicyPlanner.routes(of: tree))
        assertRoutesLikeBefore(tree, planned, alerts: [
            ["team": "web"],
            ["team": "web", "severity": "critical"],
            ["severity": "critical"],
            ["alertname": "Other"],
        ])
    }

    func testPolicyPlanIsIdempotentAndRemovable() {
        let trees = [
            route(#"{"receiver":"empty"}"#),
            route(#"{"receiver":"email","routes":[{"receiver":"pager","object_matchers":[["a","=","b"]]}]}"#),
            route(#"{"receiver":"email","routes":[{"receiver":"audit","object_matchers":[["a","=","b"]],"continue":true}]}"#),
        ]
        for tree in trees {
            let once = NotificationPolicyPlanner.addingInstantPush(receiver: "Girafana", to: tree)
            let twice = NotificationPolicyPlanner.addingInstantPush(receiver: "Girafana", to: once)
            XCTAssertEqual(once, twice)
            XCTAssertEqual(NotificationPolicyPlanner.removingInstantPush(receiver: "Girafana", from: once), tree)
        }
    }

    func testStrippingProvenanceReachesChildPolicies() {
        let tree = route(#"{"receiver":"a","provenance":"api","routes":[{"receiver":"b","provenance":"api"}]}"#)
        XCTAssertEqual(
            NotificationPolicyPlanner.strippingProvenance(tree),
            route(#"{"receiver":"a","routes":[{"receiver":"b"}]}"#)
        )
    }

    func testPolicyPlanLeavesUserPoliciesToTheContactPointAlone() {
        // The user's own policies to Girafana, with a mute timing or matchers, are theirs to keep.
        let trees = [
            route(#"{"receiver":"email","routes":[{"receiver":"Girafana","mute_time_intervals":["maintenance"]}]}"#),
            route(#"{"receiver":"email","routes":[{"receiver":"Girafana","continue":false}]}"#),
            route(#"{"receiver":"email","routes":[{"receiver":"pager","routes":[{"receiver":"Girafana","object_matchers":[["a","=","b"]]}]}]}"#),
        ]
        for tree in trees {
            XCTAssertEqual(NotificationPolicyPlanner.plan(receiver: "Girafana", tree: tree), .routedByUser, "\(tree)")
        }
    }

    func testPolicyPlanLeavesAGirafanaDefaultPolicyAlone() {
        // Critical alerts go only to pager; Instant Push's policy would send them to Girafana too.
        let tree = route(#"{"receiver":"Girafana","routes":[{"receiver":"pager","object_matchers":[["severity","=","critical"]]}]}"#)
        XCTAssertEqual(NotificationPolicyPlanner.plan(receiver: "Girafana", tree: tree), .routedByUser)
    }

    func testPolicyPlanMovesItsOwnPolicyFirst() {
        let tree = route(#"{"receiver":"email","routes":[{"receiver":"pager","object_matchers":[["severity","=","critical"]]},{"receiver":"Girafana","continue":true}]}"#)
        guard case .add(let planned) = NotificationPolicyPlanner.plan(receiver: "Girafana", tree: tree) else {
            return XCTFail("Expected a plan that moves Instant Push first")
        }
        let receivers = NotificationPolicyPlanner.routes(of: planned).map { $0["receiver"]?.stringValue }
        XCTAssertEqual(receivers, ["Girafana", "pager", "email"])
        assertRoutesLikeBefore(
            route(#"{"receiver":"email","routes":[{"receiver":"pager","object_matchers":[["severity","=","critical"]]}]}"#),
            planned,
            alerts: [["severity": "critical"], ["severity": "info"]]
        )
    }

    func testPolicyPlanKnowsItsOwnPolicy() {
        let tree = route(#"{"receiver":"email","routes":[{"receiver":"pager","object_matchers":[["a","=","b"]]}]}"#)
        guard case .add(let planned) = NotificationPolicyPlanner.plan(receiver: "Girafana", tree: tree) else {
            return XCTFail("Expected a plan that adds Instant Push")
        }
        XCTAssertEqual(NotificationPolicyPlanner.plan(receiver: "Girafana", tree: planned), .unchanged)
    }

    // MARK: Admin session

    func testAdminSignInNeedsHTTPS() throws {
        XCTAssertThrowsError(try GrafanaAdminSetup(
            connection: .init(baseURL: URL(string: "http://grafana.local:3000")!),
            auth: .basic(username: "admin", password: "pw")
        )) { error in
            XCTAssertEqual(error as? GrafanaAdminSetup.SetupError, .needsHTTPS)
        }
        let setup = try GrafanaAdminSetup(
            connection: .init(baseURL: URL(string: "https://grafana.local")!, allowInvalidTLS: true),
            auth: .bearer("glsa_admin")
        )
        setup.finish()
    }

    // MARK: Viewer token

    func testCreateViewerTokenMakesTheServiceAccountOnce() async throws {
        StubGrafanaURLProtocol.respond("GET /api/serviceaccounts/search", 200, #"{"totalCount":0,"serviceAccounts":[]}"#)
        StubGrafanaURLProtocol.respond("POST /api/serviceaccounts", 201, #"{"id":7,"name":"Girafana","isDisabled":false,"role":"Viewer"}"#)
        StubGrafanaURLProtocol.respond("POST /api/serviceaccounts/7/tokens", 200, #"{"id":1,"name":"x","key":"glsa_new"}"#)

        let token = try await setup(auth: .basic(username: "admin", password: "pw"))
            .createViewerToken(device: "iPhone", now: Date(timeIntervalSince1970: 0))

        XCTAssertEqual(token, "glsa_new")
        let requests = StubGrafanaURLProtocol.requests
        XCTAssertEqual(requests.map(\.route), [
            "GET /api/serviceaccounts/search", "POST /api/serviceaccounts", "POST /api/serviceaccounts/7/tokens",
        ])
        XCTAssertEqual(requests[0].authorization, "Basic " + Data("admin:pw".utf8).base64EncodedString())
        XCTAssertEqual(requests[1].json["role"] as? String, "Viewer")
        XCTAssertEqual(requests[1].json["name"] as? String, "Girafana")
        XCTAssertTrue((requests[2].json["name"] as? String)?.hasPrefix("iPhone ") == true)
    }

    func testCreateViewerTokenReusesAViewerAccount() async throws {
        StubGrafanaURLProtocol.respond(
            "GET /api/serviceaccounts/search", 200,
            #"{"serviceAccounts":[{"id":3,"name":"girafana","isDisabled":false,"role":"Viewer"}]}"#
        )
        StubGrafanaURLProtocol.respond("POST /api/serviceaccounts/3/tokens", 200, #"{"key":"glsa_again"}"#)

        let token = try await setup().createViewerToken(device: "Mac")

        XCTAssertEqual(token, "glsa_again")
        XCTAssertEqual(StubGrafanaURLProtocol.requests.map(\.route), [
            "GET /api/serviceaccounts/search", "POST /api/serviceaccounts/3/tokens",
        ])
    }

    func testCreateViewerTokenSkipsAccountsWithAnotherRoleOrTurnedOff() async throws {
        // An Admin account would give the app write access; turning one back on revives old tokens.
        for existing in [
            #"{"id":3,"name":"Girafana","isDisabled":false,"role":"Admin"}"#,
            #"{"id":3,"name":"Girafana","isDisabled":true,"role":"Viewer"}"#,
        ] {
            StubGrafanaURLProtocol.reset()
            StubGrafanaURLProtocol.respond("GET /api/serviceaccounts/search", 200, #"{"serviceAccounts":[\#(existing)]}"#)
            StubGrafanaURLProtocol.respond("POST /api/serviceaccounts", 201, #"{"id":8,"name":"Girafana Viewer","isDisabled":false,"role":"Viewer"}"#)
            StubGrafanaURLProtocol.respond("POST /api/serviceaccounts/8/tokens", 200, #"{"key":"glsa_viewer"}"#)

            let token = try await setup().createViewerToken(device: "iPad")

            XCTAssertEqual(token, "glsa_viewer")
            let requests = StubGrafanaURLProtocol.requests
            XCTAssertEqual(requests.map(\.route), [
                "GET /api/serviceaccounts/search", "POST /api/serviceaccounts", "POST /api/serviceaccounts/8/tokens",
            ])
            XCTAssertEqual(requests[1].json["name"] as? String, "Girafana Viewer")
            XCTAssertEqual(requests[1].json["role"] as? String, "Viewer")
        }
    }

    func testCreateViewerTokenChecksTheAccountItMade() async {
        StubGrafanaURLProtocol.respond("GET /api/serviceaccounts/search", 200, #"{"serviceAccounts":[]}"#)
        StubGrafanaURLProtocol.respond("POST /api/serviceaccounts", 201, #"{"id":7,"name":"Girafana","isDisabled":false,"role":"Admin"}"#)
        await assertSetupError(.unexpectedReply) { _ = try await self.setup().createViewerToken(device: "iPhone") }
        XCTAssertFalse(StubGrafanaURLProtocol.requests.contains { $0.path.hasSuffix("/tokens") })
    }

    func testCreateViewerTokenChecksBeforeItWrites() async {
        StubGrafanaURLProtocol.respond("GET /api/serviceaccounts/search", 200, #"{"serviceAccounts":[]}"#)
        let setup = setup(beforeWrite: { throw GrafanaAdminSetup.SetupError.proEnded })
        await assertSetupError(.proEnded) { _ = try await setup.createViewerToken(device: "iPhone") }
        XCTAssertEqual(StubGrafanaURLProtocol.requests.map(\.method), ["GET"])
    }

    func testCreateViewerTokenStopsWhenBothNamesAreTaken() async {
        StubGrafanaURLProtocol.respond(
            "GET /api/serviceaccounts/search", 200,
            #"{"serviceAccounts":[{"id":3,"name":"Girafana","role":"Editor"},{"id":4,"name":"Girafana Viewer","role":"Viewer","isDisabled":true}]}"#
        )
        await assertSetupError(.serviceAccountsTaken) { _ = try await self.setup().createViewerToken(device: "iPhone") }
        XCTAssertEqual(StubGrafanaURLProtocol.requests.map(\.method), ["GET"])
    }

    func testSetupErrorsAreGirafanasOwn() async {
        StubGrafanaURLProtocol.respond("GET /api/serviceaccounts/search", 401, #"{"message":"Invalid username or password"}"#)
        await assertSetupError(.signInFailed(.token)) { _ = try await self.setup().createViewerToken(device: "iPhone") }
        await assertSetupError(.signInFailed(.password)) {
            _ = try await self.setup(auth: .basic(username: "admin", password: "pw")).createViewerToken(device: "iPhone")
        }

        StubGrafanaURLProtocol.respond("GET /api/serviceaccounts/search", 403, #"{"message":"Access denied"}"#)
        await assertSetupError(.notAdmin(.token)) { _ = try await self.setup().createViewerToken(device: "iPhone") }

        // A server's reply can echo what was sent, so its text never reaches the screen.
        StubGrafanaURLProtocol.respond("GET /api/serviceaccounts/search", 500, #"{"message":"echo: glsa_admin"}"#)
        await assertSetupError(.unexpectedStatus(500)) { _ = try await self.setup().createViewerToken(device: "iPhone") }

        StubGrafanaURLProtocol.respond("GET /api/serviceaccounts/search", 307, "")
        await assertSetupError(.redirected) { _ = try await self.setup().createViewerToken(device: "iPhone") }

        XCTAssertEqual(GrafanaAdminSetup.SetupError(URLError(.timedOut), signIn: .token), .connection)
        XCTAssertEqual(GrafanaAdminSetup.SetupError(URLError(.serverCertificateUntrusted), signIn: .token), .untrustedCertificate)
    }

    // MARK: Instant Push

    func testInstantPushAddsContactPointAndPolicy() async throws {
        stubOrg()
        StubGrafanaURLProtocol.respond("GET /api/v1/provisioning/contact-points", 200, "[]")
        StubGrafanaURLProtocol.respond("POST /api/v1/provisioning/contact-points", 202, #"{"uid":"cp1"}"#)
        StubGrafanaURLProtocol.respond("GET /api/v1/provisioning/policies", 200, #"{"receiver":"empty"}"#)
        StubGrafanaURLProtocol.respond("PUT /api/v1/provisioning/policies", 202, #"{"message":"policies updated"}"#)

        let setup = setup()
        let plan = try await setup.prepareInstantPush(webhookURL: "https://relay.test/v1/hooks/abc")
        XCTAssertFalse(plan.takesOverContactPoint)
        XCTAssertFalse(StubGrafanaURLProtocol.requests.contains { $0.method != "GET" }, "Planning changes nothing")

        let result = try await setup.apply(plan)

        XCTAssertEqual(result, .init(contactPoint: .init(uid: "cp1", url: "https://relay.test/v1/hooks/abc"), routedByUserPolicies: false))
        let writes = StubGrafanaURLProtocol.requests.filter { $0.method != "GET" }
        XCTAssertEqual(writes.map(\.route), ["POST /api/v1/provisioning/contact-points", "PUT /api/v1/provisioning/policies"])
        XCTAssertEqual(writes[0].headers["X-Disable-Provenance"], "true")
        XCTAssertEqual(writes[0].json["type"] as? String, "webhook")
        XCTAssertEqual((writes[0].json["settings"] as? [String: Any])?["url"] as? String, "https://relay.test/v1/hooks/abc")
        XCTAssertEqual(writes[1].headers["X-Disable-Provenance"], "true")
        let routes = writes[1].json["routes"] as? [[String: Any]]
        XCTAssertEqual(routes?.map { $0["receiver"] as? String }, ["Girafana", "empty"])
    }

    func testInstantPushSavesPoliciesWithTheVersionTheyWereReadAt() async throws {
        stubOrg()
        StubGrafanaURLProtocol.respond("GET /api/v1/provisioning/contact-points", 200, "[]")
        StubGrafanaURLProtocol.respond("POST /api/v1/provisioning/contact-points", 202, #"{"uid":"cp1"}"#)
        StubGrafanaURLProtocol.respond("GET \(Self.routingTreePath)", 200, Self.routingTree(routes: "[]"))
        StubGrafanaURLProtocol.respond("PUT \(Self.routingTreePath)", 200, "{}")

        let setup = setup()
        _ = try await setup.apply(try await setup.prepareInstantPush(webhookURL: "https://relay.test/v1/hooks/abc"))

        let requests = StubGrafanaURLProtocol.requests
        XCTAssertFalse(requests.contains { $0.path == "/api/v1/provisioning/policies" })
        let put = try XCTUnwrap(requests.last)
        XCTAssertEqual(put.route, "PUT \(Self.routingTreePath)")
        XCTAssertEqual((put.json["metadata"] as? [String: Any])?["resourceVersion"] as? String, "rv1")
        let routes = (put.json["spec"] as? [String: Any])?["routes"] as? [[String: Any]]
        XCTAssertEqual(routes?.map { $0["receiver"] as? String }, ["Girafana", "empty"])
    }

    func testInstantPushUndoesTheContactPointWhenPoliciesChangedMeanwhile() async throws {
        stubOrg()
        StubGrafanaURLProtocol.respondInOrder("GET /api/v1/provisioning/contact-points", [
            (200, "[]"), (200, "[]"), (200, "[\(Self.written(uid: "cp1", url: "https://relay.test/v1/hooks/abc"))]"),
        ])
        StubGrafanaURLProtocol.respond("POST /api/v1/provisioning/contact-points", 202, #"{"uid":"cp1"}"#)
        StubGrafanaURLProtocol.respond("DELETE /api/v1/provisioning/contact-points/cp1", 202, "")
        StubGrafanaURLProtocol.respond("GET \(Self.routingTreePath)", 200, Self.routingTree(routes: "[]"))
        StubGrafanaURLProtocol.respond("PUT \(Self.routingTreePath)", 409, #"{"reason":"Conflict"}"#)

        let setup = setup()
        let plan = try await setup.prepareInstantPush(webhookURL: "https://relay.test/v1/hooks/abc")
        await assertSetupError(.policiesChanged) { _ = try await setup.apply(plan) }
        XCTAssertEqual(StubGrafanaURLProtocol.requests.last?.route, "DELETE /api/v1/provisioning/contact-points/cp1")
    }
    func testInstantPushChecksLegacyPoliciesDidNotChangeMeanwhile() async throws {
        stubOrg()
        let old = #"[{"uid":"cp1","name":"Girafana","type":"webhook","settings":{"url":"https://old"}}]"#
        StubGrafanaURLProtocol.respondInOrder("GET /api/v1/provisioning/contact-points", [
            (200, old), (200, old), (200, "[\(Self.written(uid: "cp1", url: "https://new"))]"),
        ])
        StubGrafanaURLProtocol.respond("PUT /api/v1/provisioning/contact-points/cp1", 202, "{}")
        StubGrafanaURLProtocol.respondInOrder("GET /api/v1/provisioning/policies", [
            (200, #"{"receiver":"empty"}"#),
            (200, #"{"receiver":"empty","routes":[{"receiver":"pager","object_matchers":[["severity","=","critical"]]}]}"#),
        ])

        let setup = setup()
        let plan = try await setup.prepareInstantPush(webhookURL: "https://new")
        XCTAssertTrue(plan.takesOverContactPoint)
        await assertSetupError(.policiesChanged) { _ = try await setup.apply(plan) }

        let writes = StubGrafanaURLProtocol.requests.filter { $0.method != "GET" }
        XCTAssertEqual(writes.map(\.route), [
            "PUT /api/v1/provisioning/contact-points/cp1", "PUT /api/v1/provisioning/contact-points/cp1",
        ])
        XCTAssertEqual((writes[1].json["settings"] as? [String: Any])?["url"] as? String, "https://old", "Put back")
    }
    func testInstantPushAsksBeforeTakingOverAWebhookItDidNotMake() async throws {
        stubOrg()
        StubGrafanaURLProtocol.respond(
            "GET /api/v1/provisioning/contact-points", 200,
            #"[{"uid":"cp9","name":"Girafana","type":"webhook","settings":{"url":"https://elsewhere"}}]"#
        )
        StubGrafanaURLProtocol.respond("GET \(Self.routingTreePath)", 200, Self.routingTree(routes: "[]"))

        let unknown = try await setup().prepareInstantPush(webhookURL: "https://relay.test/v1/hooks/abc")
        XCTAssertTrue(unknown.takesOverContactPoint)
        let known = try await setup().prepareInstantPush(
            webhookURL: "https://relay.test/v1/hooks/abc",
            knownContactPoint: .init(uid: "cp9", url: "https://elsewhere")
        )
        XCTAssertFalse(known.takesOverContactPoint)
        // Someone pointed the contact point elsewhere since: it isn't Girafana's own anymore.
        let repointed = try await setup().prepareInstantPush(
            webhookURL: "https://relay.test/v1/hooks/abc",
            knownContactPoint: .init(uid: "cp9", url: "https://relay.test/v1/hooks/old")
        )
        XCTAssertTrue(repointed.takesOverContactPoint)
        let pointsHere = try await setup().prepareInstantPush(webhookURL: "https://elsewhere")
        XCTAssertFalse(pointsHere.takesOverContactPoint)
    }

    func testInstantPushLeavesAContactPointWithOtherIntegrationsAlone() async {
        stubOrg()
        for points in [
            #"[{"uid":"a","name":"Girafana","type":"email","settings":{"addresses":"ops@example.com"}}]"#,
            #"[{"uid":"a","name":"Girafana","type":"webhook","settings":{"url":"https://x"}},{"uid":"b","name":"Girafana","type":"slack","settings":{}}]"#,
        ] {
            StubGrafanaURLProtocol.respond("GET /api/v1/provisioning/contact-points", 200, points)
            await assertSetupError(.contactPointInUse) {
                _ = try await self.setup().prepareInstantPush(webhookURL: "https://relay.test/v1/hooks/abc")
            }
        }
    }

    func testInstantPushLeavesProvisionedResourcesAlone() async {
        stubOrg()
        StubGrafanaURLProtocol.respond(
            "GET /api/v1/provisioning/contact-points", 200,
            #"[{"uid":"cp1","name":"Girafana","type":"webhook","settings":{"url":"https://old"},"provenance":"api"}]"#
        )
        await assertSetupError(.provisioned(.contactPoint)) {
            _ = try await self.setup().prepareInstantPush(webhookURL: "https://new")
        }

        StubGrafanaURLProtocol.respond("GET /api/v1/provisioning/contact-points", 200, "[]")
        StubGrafanaURLProtocol.respond("GET /api/v1/provisioning/policies", 200, #"{"receiver":"email","provenance":"file"}"#)
        await assertSetupError(.provisioned(.policies)) {
            _ = try await self.setup().prepareInstantPush(webhookURL: "https://new")
        }

        StubGrafanaURLProtocol.respond(
            "GET \(Self.routingTreePath)", 200,
            Self.routingTree(routes: "[]", annotations: #"{"grafana.com/provenance":"api"}"#)
        )
        await assertSetupError(.provisioned(.policies)) {
            _ = try await self.setup().prepareInstantPush(webhookURL: "https://new")
        }

        StubGrafanaURLProtocol.respond(
            "GET \(Self.routingTreePath)", 200,
            Self.routingTree(routes: "[]", annotations: #"{"grafana.com/access/canWrite":"false"}"#)
        )
        await assertSetupError(.notAdmin(.token)) {
            _ = try await self.setup().prepareInstantPush(webhookURL: "https://new")
        }
        XCTAssertFalse(StubGrafanaURLProtocol.requests.contains { $0.method != "GET" })
    }

    func testInstantPushLeavesUserPoliciesToTheContactPointAlone() async throws {
        stubOrg()
        StubGrafanaURLProtocol.respond(
            "GET /api/v1/provisioning/contact-points", 200,
            #"[{"uid":"cp1","name":"Girafana","type":"webhook","settings":{"url":"https://new"}}]"#
        )
        StubGrafanaURLProtocol.respond(
            "GET \(Self.routingTreePath)", 200,
            Self.routingTree(routes: #"[{"receiver":"Girafana","mute_time_intervals":["maintenance"],"continue":false}]"#)
        )

        let setup = setup()
        let result = try await setup.apply(try await setup.prepareInstantPush(webhookURL: "https://new"))

        XCTAssertEqual(result, .init(contactPoint: .init(uid: "cp1", url: "https://new"), routedByUserPolicies: true))
        XCTAssertFalse(StubGrafanaURLProtocol.requests.contains { $0.method != "GET" }, "Nothing to change")
    }

    func testInstantPushGivesYourOwnRelayItsCredentials() async throws {
        stubOrg()
        StubGrafanaURLProtocol.respond("GET /api/v1/provisioning/contact-points", 200, "[]")
        StubGrafanaURLProtocol.respond("POST /api/v1/provisioning/contact-points", 202, #"{"uid":"cp1"}"#)
        StubGrafanaURLProtocol.respond("GET \(Self.routingTreePath)", 200, Self.routingTree(routes: Self.instantPushRoutes))

        let setup = setup()
        _ = try await setup.apply(try await setup.prepareInstantPush(
            webhookURL: "http://girafana-relay:8080/v1/webhook",
            credentials: "gfi_abc"
        ))

        let post = try XCTUnwrap(StubGrafanaURLProtocol.requests.first { $0.method == "POST" })
        let settings = post.json["settings"] as? [String: Any]
        XCTAssertEqual(settings?["authorization_scheme"] as? String, "Bearer")
        XCTAssertEqual(settings?["authorization_credentials"] as? String, "gfi_abc")
    }

    func testInstantPushUpdatesCredentialsGrafanaHides() async throws {
        // Grafana returns credentials as [REDACTED], so setup can't tell whether they changed.
        stubOrg()
        StubGrafanaURLProtocol.respond(
            "GET /api/v1/provisioning/contact-points", 200,
            #"[{"uid":"cp1","name":"Girafana","type":"webhook","settings":{"url":"http://girafana-relay:8080/v1/webhook","authorization_scheme":"Bearer","authorization_credentials":"[REDACTED]"}}]"#
        )
        StubGrafanaURLProtocol.respond("PUT /api/v1/provisioning/contact-points/cp1", 202, "{}")
        StubGrafanaURLProtocol.respond("GET \(Self.routingTreePath)", 200, Self.routingTree(routes: Self.instantPushRoutes))

        let setup = setup()
        let plan = try await setup.prepareInstantPush(webhookURL: "http://girafana-relay:8080/v1/webhook", credentials: "gfi_new")
        XCTAssertFalse(plan.takesOverContactPoint)
        _ = try await setup.apply(plan)

        let put = try XCTUnwrap(StubGrafanaURLProtocol.requests.first { $0.method == "PUT" })
        XCTAssertEqual(put.route, "PUT /api/v1/provisioning/contact-points/cp1")
        XCTAssertEqual(put.headers["X-Disable-Provenance"], "true")
        XCTAssertEqual((put.json["settings"] as? [String: Any])?["authorization_credentials"] as? String, "gfi_new")
    }

    func testInstantPushForDirectRemovesYourOwnRelaysCredentials() async throws {
        stubOrg()
        StubGrafanaURLProtocol.respond(
            "GET /api/v1/provisioning/contact-points", 200,
            #"[{"uid":"cp1","name":"Girafana","type":"webhook","settings":{"url":"https://relay.test/v1/hooks/abc","authorization_scheme":"Bearer","authorization_credentials":"[REDACTED]"}}]"#
        )
        StubGrafanaURLProtocol.respond("PUT /api/v1/provisioning/contact-points/cp1", 202, "{}")
        StubGrafanaURLProtocol.respond("GET \(Self.routingTreePath)", 200, Self.routingTree(routes: Self.instantPushRoutes))

        let setup = setup()
        _ = try await setup.apply(try await setup.prepareInstantPush(webhookURL: "https://relay.test/v1/hooks/abc"))

        let put = try XCTUnwrap(StubGrafanaURLProtocol.requests.first { $0.method == "PUT" })
        let settings = put.json["settings"] as? [String: Any]
        XCTAssertNil(settings?["authorization_credentials"], "Grafana removes a secret the update leaves out")
        XCTAssertNil(settings?["authorization_scheme"])
    }

    func testInstantPushTakesOverAWebhookWithOnlyItsOwnSettings() async throws {
        stubOrg()
        StubGrafanaURLProtocol.respond(
            "GET /api/v1/provisioning/contact-points", 200,
            #"[{"uid":"cp9","name":"Girafana","type":"webhook","settings":{"url":"https://elsewhere","httpMethod":"PUT","username":"ops","title":"{{ .CommonLabels.alertname }}","maxAlerts":"5"}}]"#
        )
        StubGrafanaURLProtocol.respond("PUT /api/v1/provisioning/contact-points/cp9", 202, "{}")
        StubGrafanaURLProtocol.respond("GET \(Self.routingTreePath)", 200, Self.routingTree(routes: Self.instantPushRoutes))

        let setup = setup()
        let plan = try await setup.prepareInstantPush(webhookURL: "https://relay.test/v1/hooks/abc")
        XCTAssertTrue(plan.takesOverContactPoint)
        _ = try await setup.apply(plan)

        let put = try XCTUnwrap(StubGrafanaURLProtocol.requests.first { $0.method == "PUT" })
        let settings = try XCTUnwrap(put.json["settings"] as? [String: Any])
        XCTAssertEqual(Set(settings.keys), ["url", "httpMethod"])
        XCTAssertEqual(settings["url"] as? String, "https://relay.test/v1/hooks/abc")
        XCTAssertEqual(settings["httpMethod"] as? String, "POST")
    }

    func testInstantPushWontTakeOverAWebhookWithSecrets() async {
        stubOrg()
        for settings in [
            #"{"url":"https://elsewhere","username":"ops","password":"[REDACTED]"}"#,
            #"{"url":"https://elsewhere","hmacConfig":{"secret":"[REDACTED]","header":"X-Signature"}}"#,
        ] {
            StubGrafanaURLProtocol.respond(
                "GET /api/v1/provisioning/contact-points", 200,
                #"[{"uid":"cp9","name":"Girafana","type":"webhook","settings":\#(settings)}]"#
            )
            await assertSetupError(.contactPointHasSecrets) {
                _ = try await self.setup().prepareInstantPush(webhookURL: "https://relay.test/v1/hooks/abc")
            }
        }
        XCTAssertFalse(StubGrafanaURLProtocol.requests.contains { $0.method != "GET" })
    }

    func testInstantPushKeepsItsOwnContactPointPointedAtInstantPush() async throws {
        // Girafana's own contact point goes where the user asked even when the policies fail.
        stubOrg()
        StubGrafanaURLProtocol.respond(
            "GET /api/v1/provisioning/contact-points", 200,
            #"[{"uid":"cp1","name":"Girafana","type":"webhook","settings":{"url":"https://relay.test/v1/hooks/old","authorization_scheme":"Bearer","authorization_credentials":"[REDACTED]"}}]"#
        )
        StubGrafanaURLProtocol.respond("PUT /api/v1/provisioning/contact-points/cp1", 202, "{}")
        StubGrafanaURLProtocol.respond("GET \(Self.routingTreePath)", 200, Self.routingTree(routes: "[]"))
        StubGrafanaURLProtocol.respond("PUT \(Self.routingTreePath)", 200, "{}")

        let setup = setup()
        let known = GrafanaAdminSetup.KnownContactPoint(uid: "cp1", url: "https://relay.test/v1/hooks/old")
        let plan = try await setup.prepareInstantPush(webhookURL: "https://relay.test/v1/hooks/abc", knownContactPoint: known)
        XCTAssertFalse(plan.takesOverContactPoint)
        _ = try await setup.apply(plan)
        XCTAssertEqual(StubGrafanaURLProtocol.requests.filter { $0.method != "GET" }.map(\.route), [
            "PUT /api/v1/provisioning/contact-points/cp1", "PUT \(Self.routingTreePath)",
        ])

        StubGrafanaURLProtocol.requests = []
        StubGrafanaURLProtocol.respond("PUT \(Self.routingTreePath)", 409, "{}")
        let again = try await setup.prepareInstantPush(webhookURL: "https://relay.test/v1/hooks/abc", knownContactPoint: known)
        await assertSetupError(.policiesNotSaved) { _ = try await setup.apply(again) }
        XCTAssertEqual(StubGrafanaURLProtocol.requests.filter { $0.method != "GET" }.map(\.route), [
            "PUT /api/v1/provisioning/contact-points/cp1", "PUT \(Self.routingTreePath)",
        ])
    }
    func testInstantPushChecksTheContactPointAgainBeforeWriting() async throws {
        stubOrg()
        StubGrafanaURLProtocol.respond("GET \(Self.routingTreePath)", 200, Self.routingTree(routes: "[]"))
        let webhook = #"{"uid":"cp9","name":"Girafana","type":"webhook","settings":{"url":"https://elsewhere"}}"#
        let email = #"{"uid":"cp9","name":"Girafana","type":"email","settings":{"addresses":"ops@example.com"}}"#
        for (before, after) in [
            ("[\(webhook)]", "[\(webhook),\(email)]"),
            ("[]", "[\(webhook)]"),
            ("[\(webhook)]", #"[{"uid":"cp9","name":"Girafana","type":"webhook","settings":{"url":"https://other"}}]"#),
        ] {
            StubGrafanaURLProtocol.respondInOrder("GET /api/v1/provisioning/contact-points", [(200, before), (200, after)])
            let setup = setup()
            let plan = try await setup.prepareInstantPush(webhookURL: "https://relay.test/v1/hooks/abc")
            await assertSetupError(.contactPointChanged) { _ = try await setup.apply(plan) }
        }
        XCTAssertFalse(StubGrafanaURLProtocol.requests.contains { $0.method != "GET" })
    }

    func testInstantPushSaysWhatItCouldNotPutBack() async throws {
        stubOrg()
        StubGrafanaURLProtocol.respond("GET \(Self.routingTreePath)", 200, Self.routingTree(routes: "[]"))
        StubGrafanaURLProtocol.respond("PUT \(Self.routingTreePath)", 409, "{}")
        StubGrafanaURLProtocol.respond("POST /api/v1/provisioning/contact-points", 202, #"{"uid":"cp1"}"#)
        let url = "https://relay.test/v1/hooks/abc"

        // The DELETE isn't stubbed, so it fails.
        StubGrafanaURLProtocol.respondInOrder("GET /api/v1/provisioning/contact-points", [
            (200, "[]"), (200, "[]"), (200, "[\(Self.written(uid: "cp1", url: url))]"),
        ])
        let added = setup()
        let addPlan = try await added.prepareInstantPush(webhookURL: url)
        await assertSetupError(.notUndone(.contactPointAdded)) { _ = try await added.apply(addPlan) }

        let elsewhere = #"[{"uid":"cp9","name":"Girafana","type":"webhook","settings":{"url":"https://elsewhere"}}]"#
        StubGrafanaURLProtocol.respondInOrder("GET /api/v1/provisioning/contact-points", [
            (200, elsewhere), (200, elsewhere), (200, "[\(Self.written(uid: "cp9", url: url))]"),
        ])
        StubGrafanaURLProtocol.respondInOrder("PUT /api/v1/provisioning/contact-points/cp9", [(202, "{}"), (500, "")])
        let changed = setup()
        let changePlan = try await changed.prepareInstantPush(webhookURL: url)
        await assertSetupError(.notUndone(.contactPointChanged)) { _ = try await changed.apply(changePlan) }
    }

    func testInstantPushLeavesSomeoneElsesChangeInPlace() async throws {
        stubOrg()
        StubGrafanaURLProtocol.respond("GET \(Self.routingTreePath)", 200, Self.routingTree(routes: "[]"))
        StubGrafanaURLProtocol.respond("PUT \(Self.routingTreePath)", 409, "{}")
        StubGrafanaURLProtocol.respond("POST /api/v1/provisioning/contact-points", 202, #"{"uid":"cp1"}"#)
        StubGrafanaURLProtocol.respond("DELETE /api/v1/provisioning/contact-points/cp1", 202, "")
        StubGrafanaURLProtocol.respond("PUT /api/v1/provisioning/contact-points/cp9", 202, "{}")
        let url = "https://relay.test/v1/hooks/abc"

        // An admin repointed the contact point setup added, after setup wrote it.
        StubGrafanaURLProtocol.respondInOrder("GET /api/v1/provisioning/contact-points", [
            (200, "[]"), (200, "[]"), (200, "[\(Self.written(uid: "cp1", url: "https://someone-else"))]"),
        ])
        let added = setup()
        let addPlan = try await added.prepareInstantPush(webhookURL: url)
        await assertSetupError(.notUndone(.contactPointAdded)) { _ = try await added.apply(addPlan) }

        // An admin deleted it: nothing is left to undo.
        StubGrafanaURLProtocol.respondInOrder("GET /api/v1/provisioning/contact-points", [(200, "[]")])
        let deleted = setup()
        let deletePlan = try await deleted.prepareInstantPush(webhookURL: url)
        await assertSetupError(.policiesChanged) { _ = try await deleted.apply(deletePlan) }

        // An admin changed the webhook setup took over.
        let elsewhere = #"[{"uid":"cp9","name":"Girafana","type":"webhook","settings":{"url":"https://elsewhere"}}]"#
        StubGrafanaURLProtocol.respondInOrder("GET /api/v1/provisioning/contact-points", [
            (200, elsewhere), (200, elsewhere),
            (200, #"[{"uid":"cp9","name":"Girafana","type":"webhook","settings":{"url":"\#(url)","httpMethod":"POST","username":"ops"}}]"#),
        ])
        let changed = setup()
        let changePlan = try await changed.prepareInstantPush(webhookURL: url)
        await assertSetupError(.notUndone(.contactPointChanged)) { _ = try await changed.apply(changePlan) }

        XCTAssertFalse(StubGrafanaURLProtocol.requests.contains { $0.method == "DELETE" })
        XCTAssertEqual(StubGrafanaURLProtocol.requests.filter { $0.route == "PUT /api/v1/provisioning/contact-points/cp9" }.count, 1)
    }

    func testKnownContactPointKeepsNoWebhookURL() throws {
        let suite = "GrafanaAdminSetupTests.knownContactPoint"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let server = UUID()
        let url = "https://relay.girafana.app/v1/hooks/gfr_secret123"

        GrafanaAdminSetup.rememberContactPoint(.init(uid: "cp1", url: url), for: server, defaults: defaults)

        let stored = String(describing: defaults.persistentDomain(forName: suite) ?? [:])
        XCTAssertFalse(stored.contains("gfr_secret123"))
        XCTAssertFalse(stored.contains("relay.girafana.app"))
        let known = try XCTUnwrap(GrafanaAdminSetup.knownContactPoint(for: server, defaults: defaults))
        XCTAssertTrue(known.matches(uid: "cp1", url: url))
        XCTAssertFalse(known.matches(uid: "cp1", url: url + "4"))
        XCTAssertFalse(known.matches(uid: "cp2", url: url))
    }
    func testInstantPushChecksBeforeEveryWrite() async throws {
        stubOrg()
        StubGrafanaURLProtocol.respondInOrder("GET /api/v1/provisioning/contact-points", [
            (200, "[]"), (200, "[]"), (200, "[\(Self.written(uid: "cp1", url: "https://relay.test/v1/hooks/abc"))]"),
        ])
        StubGrafanaURLProtocol.respond("POST /api/v1/provisioning/contact-points", 202, #"{"uid":"cp1"}"#)
        StubGrafanaURLProtocol.respond("DELETE /api/v1/provisioning/contact-points/cp1", 202, "")
        StubGrafanaURLProtocol.respond("GET \(Self.routingTreePath)", 200, Self.routingTree(routes: "[]"))

        // The server's URL changes after the contact point is written.
        let checks = WriteChecks()
        let setup = setup(beforeWrite: {
            if checks.next() > 1 { throw GrafanaAdminSetup.SetupError.destinationChanged }
        })
        let plan = try await setup.prepareInstantPush(webhookURL: "https://relay.test/v1/hooks/abc")
        await assertSetupError(.destinationChanged) { _ = try await setup.apply(plan) }

        XCTAssertEqual(checks.count, 2)
        XCTAssertEqual(StubGrafanaURLProtocol.requests.filter { $0.method != "GET" }.map(\.route), [
            "POST /api/v1/provisioning/contact-points", "DELETE /api/v1/provisioning/contact-points/cp1",
        ])
    }

    func testInstantPushAllowsMissingCanWriteAnnotationAndNeedsAVersion() async throws {
        stubOrg()
        StubGrafanaURLProtocol.respond("GET /api/v1/provisioning/contact-points", 200, "[]")
        StubGrafanaURLProtocol.respond("POST /api/v1/provisioning/contact-points", 202, #"{"uid":"cp1"}"#)
        StubGrafanaURLProtocol.respond("GET \(Self.routingTreePath)", 200, Self.routingTree(routes: "[]", annotations: "{}"))
        StubGrafanaURLProtocol.respond("PUT \(Self.routingTreePath)", 200, "{}")

        let setup = setup()
        let plan = try await setup.prepareInstantPush(webhookURL: "https://relay.test/v1/hooks/abc")
        _ = try await setup.apply(plan)

        let put = try XCTUnwrap(StubGrafanaURLProtocol.requests.last)
        XCTAssertEqual(put.route, "PUT \(Self.routingTreePath)")
        XCTAssertEqual((put.json["metadata"] as? [String: Any])?["namespace"] as? String, "default")

        StubGrafanaURLProtocol.respond("GET \(Self.routingTreePath)", 200, Self.routingTree(routes: "[]", resourceVersion: ""))
        await assertSetupError(.unexpectedReply) {
            _ = try await self.setup().prepareInstantPush(webhookURL: "https://relay.test/v1/hooks/abc")
        }
    }

    func testInstantPushFallsBackToLegacyPoliciesWhenVersionedAPIReturns403() async throws {
        stubOrg()
        StubGrafanaURLProtocol.respond("GET /api/v1/provisioning/contact-points", 200, "[]")
        StubGrafanaURLProtocol.respond("POST /api/v1/provisioning/contact-points", 202, #"{"uid":"cp1"}"#)
        StubGrafanaURLProtocol.respond("GET \(Self.routingTreePath)", 403, #"{"message":"Forbidden"}"#)
        StubGrafanaURLProtocol.respond(
            "GET /apis/notifications.alerting.grafana.app/v0alpha1/namespaces/default/routingtrees/user-defined",
            403, #"{"message":"Forbidden"}"#
        )
        StubGrafanaURLProtocol.respond("GET /api/v1/provisioning/policies", 200, #"{"receiver":"empty"}"#)
        StubGrafanaURLProtocol.respond("PUT /api/v1/provisioning/policies", 202, "{}")

        let setup = setup()
        _ = try await setup.apply(try await setup.prepareInstantPush(webhookURL: "https://relay.test/v1/hooks/abc"))
        XCTAssertEqual(StubGrafanaURLProtocol.requests.last?.route, "PUT /api/v1/provisioning/policies")
    }

    func testInstantPushUndoesContactPointWhenVersionedPolicyPutReturns403() async throws {
        stubOrg()
        StubGrafanaURLProtocol.respondInOrder("GET /api/v1/provisioning/contact-points", [
            (200, "[]"), (200, "[]"), (200, "[\(Self.written(uid: "cp1", url: "https://relay.test/v1/hooks/abc"))]"),
        ])
        StubGrafanaURLProtocol.respond("POST /api/v1/provisioning/contact-points", 202, #"{"uid":"cp1"}"#)
        StubGrafanaURLProtocol.respond("DELETE /api/v1/provisioning/contact-points/cp1", 202, "")
        StubGrafanaURLProtocol.respond("GET \(Self.routingTreePath)", 200, Self.routingTree(routes: "[]", annotations: "{}"))
        StubGrafanaURLProtocol.respond("PUT \(Self.routingTreePath)", 403, #"{"message":"Forbidden"}"#)

        let setup = setup()
        let plan = try await setup.prepareInstantPush(webhookURL: "https://relay.test/v1/hooks/abc")
        await assertSetupError(.notAdmin(.token)) { _ = try await setup.apply(plan) }
        XCTAssertEqual(StubGrafanaURLProtocol.requests.last?.route, "DELETE /api/v1/provisioning/contact-points/cp1")
    }

    func testInstantPushSkipsAContactPointThatIsUpToDate() async throws {
        stubOrg()
        StubGrafanaURLProtocol.respond(
            "GET /api/v1/provisioning/contact-points", 200,
            #"[{"uid":"cp1","name":"Girafana","type":"webhook","settings":{"url":"https://relay.test/v1/hooks/abc"}}]"#
        )
        StubGrafanaURLProtocol.respond("GET \(Self.routingTreePath)", 200, Self.routingTree(routes: Self.instantPushRoutes))

        let setup = setup()
        let result = try await setup.apply(try await setup.prepareInstantPush(webhookURL: "https://relay.test/v1/hooks/abc"))

        XCTAssertEqual(result, .init(contactPoint: .init(uid: "cp1", url: "https://relay.test/v1/hooks/abc"), routedByUserPolicies: false))
        XCTAssertFalse(StubGrafanaURLProtocol.requests.contains { $0.method != "GET" })
    }

    // MARK: Helpers

    private func setup(
        auth: GrafanaAuth = .bearer("glsa_admin"),
        beforeWrite: @escaping GrafanaAdminSetup.WriteCheck = {}
    ) -> GrafanaAdminSetup {
        let signIn: GrafanaAdminSetup.SignIn
        if case .basic = auth { signIn = .password } else { signIn = .token }
        return GrafanaAdminSetup(
            client: GrafanaClient(
                baseURL: URL(string: "https://grafana.test")!,
                auth: auth,
                session: StubGrafanaURLProtocol.session
            ),
            signIn: signIn,
            beforeWrite: beforeWrite
        )
    }

    private static let routingTreePath =
        "/apis/notifications.alerting.grafana.app/v1beta1/namespaces/default/routingtrees/user-defined"

    /// Instant Push's policy as setup adds it, before the fallback to the default contact point.
    private static let instantPushRoutes = #"[{"receiver":"Girafana","continue":true},{"receiver":"empty"}]"#

    /// The notification policy tree as Grafana's versioned API has it.
    private static func routingTree(
        routes: String,
        annotations: String = #"{"grafana.com/access/canWrite":"true"}"#,
        resourceVersion: String = "rv1"
    ) -> String {
        #"{"apiVersion":"notifications.alerting.grafana.app/v1beta1","kind":"RoutingTree","metadata":{"name":"user-defined","namespace":"default","resourceVersion":"\#(resourceVersion)","annotations":\#(annotations)},"spec":{"defaults":{"receiver":"empty","group_by":["grafana_folder","alertname"]},"routes":\#(routes)}}"#
    }

    /// A contact point as setup writes it for `url`, as Grafana lists it.
    private static func written(uid: String, url: String) -> String {
        #"{"uid":"\#(uid)","name":"Girafana","type":"webhook","disableResolveMessage":false,"settings":{"url":"\#(url)","httpMethod":"POST"}}"#
    }

    private func stubOrg() {
        StubGrafanaURLProtocol.respond("GET /api/org", 200, #"{"id":1,"name":"Main Org."}"#)
    }

    private func route(_ json: String) -> Route {
        (try? JSONDecoder().decode(JSONValue.self, from: Data(json.utf8)).objectValue) ?? [:]
    }

    private func assertSetupError(
        _ expected: GrafanaAdminSetup.SetupError,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ body: () async throws -> Void
    ) async {
        do {
            try await body()
            XCTFail("Expected \(expected)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? GrafanaAdminSetup.SetupError, expected, file: file, line: line)
        }
    }

    /// The planned tree sends each alert where the original did, plus to Girafana.
    private func assertRoutesLikeBefore(
        _ original: Route,
        _ planned: Route,
        alerts: [[String: String]],
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        for labels in alerts {
            let before = Set(Self.receivers(for: labels, in: original, inherited: ""))
            let after = Self.receivers(for: labels, in: planned, inherited: "")
            XCTAssertEqual(Set(after), before.union(["Girafana"]), "\(labels)", file: file, line: line)
            XCTAssertEqual(after.count, before.count + 1, "\(labels) reaches a receiver twice", file: file, line: line)
        }
    }

    /// Alertmanager's routing: depth first, stop at the first matching child unless it continues,
    /// and use the policy itself only when no child matched. Only `=` matchers.
    private static func receivers(for labels: [String: String], in route: Route, inherited: String) -> [String] {
        let receiver = route["receiver"]?.stringValue ?? inherited
        let matchers = route["object_matchers"]?.arrayValue ?? []
        for matcher in matchers {
            let parts = matcher.arrayValue?.compactMap(\.stringValue) ?? []
            if parts.count == 3, labels[parts[0]] != parts[2] { return [] }
        }
        var matched: [String] = []
        for child in NotificationPolicyPlanner.routes(of: route) {
            let found = receivers(for: labels, in: child, inherited: receiver)
            matched += found
            if !found.isEmpty, child["continue"] != .bool(true) { break }
        }
        return matched.isEmpty ? [receiver] : matched
    }
}

/// Counts the checks setup runs before its writes.
private final class WriteChecks: @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0

    var count: Int { lock.withLock { calls } }

    func next() -> Int { lock.withLock { calls += 1; return calls } }
}

private final class StubGrafanaURLProtocol: URLProtocol {
    struct Captured {
        let method: String
        let path: String
        let authorization: String?
        let headers: [String: String]
        let json: [String: Any]

        var route: String { "\(method) \(path)" }
    }

    nonisolated(unsafe) static var responses: [String: (Int, String)] = [:]
    nonisolated(unsafe) static var requests: [Captured] = []
    nonisolated(unsafe) static var queued: [String: [(Int, String)]] = [:]

    static var session: URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubGrafanaURLProtocol.self]
        return URLSession(configuration: config)
    }

    static func respond(_ route: String, _ status: Int, _ body: String) {
        responses[route] = (status, body)
    }

    /// Replies in this order, then keeps giving the last one.
    static func respondInOrder(_ route: String, _ replies: [(Int, String)]) {
        responses[route] = replies.last
        queued[route] = Array(replies.dropLast())
    }

    static func reset() {
        responses = [:]
        requests = []
        queued = [:]
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let method = request.httpMethod ?? "GET"
        let path = request.url?.path ?? ""
        let body = Self.readBody(request)
        Self.requests.append(Captured(
            method: method,
            path: path,
            authorization: request.value(forHTTPHeaderField: "Authorization"),
            headers: request.allHTTPHeaderFields ?? [:],
            json: (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
        ))
        let key = "\(method) \(path)"
        let (status, responseBody): (Int, String)
        if var queue = Self.queued[key], !queue.isEmpty {
            (status, responseBody) = queue.removeFirst()
            Self.queued[key] = queue
        } else {
            (status, responseBody) = Self.responses[key] ?? (404, "")
        }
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
