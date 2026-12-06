import CryptoKit
import Foundation

/// Changes Grafana for the user with an admin sign-in that Girafana uses for that change only and
/// never saves: it makes the Viewer token Girafana reads with, and points Grafana Alerting at
/// Instant Push.
///
/// The sign-in goes only over HTTPS to a certificate the device trusts, never follows a redirect,
/// and travels in a session of its own without cookies, caches or stored credentials, which
/// `finish()` closes. Instant Push is worked out first (`prepareInstantPush`) and changed after
/// (`apply`), so a failed check changes nothing, and a failed policy change puts back a contact
/// point setup added or took over.
struct GrafanaAdminSetup: Sendable {
    typealias Route = NotificationPolicyPlanner.Route

    /// The service account Girafana's tokens belong to.
    static let serviceAccountName = "Girafana"
    /// The name setup uses when an account named Girafana has another role or is turned off.
    static let otherServiceAccountName = "Girafana Viewer"
    /// The contact point and notification policy receiver for Instant Push.
    static let contactPointName = "Girafana"

    /// Where to reach Grafana: the server's URL and proxy headers, with the admin sign-in in place
    /// of the server's own credentials.
    struct Connection: Sendable {
        var baseURL: URL
        var customHeaders: [CustomHTTPHeader]
        /// The server's own setting, which the admin sign-in doesn't use: it goes only to a
        /// certificate the device trusts.
        var allowInvalidTLS: Bool

        init(baseURL: URL, customHeaders: [CustomHTTPHeader] = [], allowInvalidTLS: Bool = false) {
            self.baseURL = baseURL
            self.customHeaders = customHeaders
            self.allowInvalidTLS = allowInvalidTLS
        }

        init?(profile: ServerProfile, store: CredentialStore = .shared) {
            guard !profile.isDemo, let url = profile.normalizedBaseURL else { return nil }
            self.init(
                baseURL: url,
                customHeaders: store.loadCustomHeaders(for: profile.id),
                allowInvalidTLS: profile.allowInvalidTLS
            )
        }

        /// An admin sign-in goes only to a server on HTTPS.
        var usesHTTPS: Bool { baseURL.scheme?.lowercased() == "https" }
    }

    /// How the admin signed in, which decides how a rejected sign-in is explained.
    enum SignIn: Sendable, Equatable {
        case password
        case token
    }

    /// Runs right before each change setup makes in Grafana, and stops it by throwing: the app
    /// checks there that Pro is still active and the server's URL is still the one signed in to.
    typealias WriteCheck = @MainActor @Sendable () throws -> Void

    let client: GrafanaClient
    let signIn: SignIn
    private let session: URLSession?
    private let beforeWrite: WriteCheck

    init(client: GrafanaClient, signIn: SignIn = .token, beforeWrite: @escaping WriteCheck = {}) {
        self.client = client
        self.signIn = signIn
        self.beforeWrite = beforeWrite
        session = nil
    }

    /// Throws `SetupError.needsHTTPS` for a server that isn't on HTTPS.
    init(connection: Connection, auth: GrafanaAuth, beforeWrite: @escaping WriteCheck = {}) throws {
        guard connection.usesHTTPS else { throw SetupError.needsHTTPS }
        if case .basic = auth {
            signIn = .password
        } else {
            signIn = .token
        }
        self.beforeWrite = beforeWrite
        let session = Self.makeSession()
        self.session = session
        client = GrafanaClient(
            baseURL: connection.baseURL,
            auth: auth,
            customHeaders: connection.customHeaders,
            session: session
        )
    }

    /// Ends the session and its connections. Call it once the setup is done or abandoned.
    func finish() {
        session?.invalidateAndCancel()
    }

    /// No cookies, so one a proxy in front of Grafana sets for the admin can't reach anything
    /// else; no cache or credential storage, so nothing of the sign-in goes to disk; no redirects,
    /// so the sign-in and what setup writes reach only this server.
    private static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 60
        return URLSession(configuration: config, delegate: RefusesRedirects(), delegateQueue: nil)
    }

    // MARK: Viewer token

    /// Makes a token with the Viewer role for Girafana, in a service account named Girafana that
    /// is created the first time. The token's name says which device made it and when, so the user
    /// can tell tokens apart in Grafana and revoke one.
    func createViewerToken(device: String, now: Date = Date()) async throws -> String {
        do {
            let account = try await serviceAccount()
            let name = "\(device) \(Self.tokenTimestamp(now))"
            do {
                return try await createToken(accountID: account.id, name: name)
            } catch let error as GrafanaError where Self.messageID(of: error) == "serviceaccounts.ErrTokenAlreadyExists" {
                // Token names are unique per organization; two taps in the same second collide.
                return try await createToken(accountID: account.id, name: "\(name) \(UUID().uuidString.prefix(4))")
            }
        } catch {
            throw SetupError(error, signIn: signIn)
        }
    }

    private struct ServiceAccount: Decodable {
        let id: Int
        let name: String
        let role: String?
        let isDisabled: Bool?

        /// Another role would give the app more than reading, and turning an account back on would
        /// bring its old tokens back, so setup uses only a Viewer that Grafana says is enabled.
        var isUsable: Bool { role == "Viewer" && isDisabled == false }
    }

    private struct ServiceAccountSearch: Decodable {
        let serviceAccounts: [ServiceAccount]
    }

    private struct CreatedToken: Decodable {
        let key: String
    }

    private func serviceAccount() async throws -> ServiceAccount {
        let search: ServiceAccountSearch = try decode(await client.send(
            "GET",
            path: "/api/serviceaccounts/search",
            queryItems: [
                URLQueryItem(name: "query", value: Self.serviceAccountName),
                URLQueryItem(name: "perpage", value: "100"),
            ]
        ))
        for name in [Self.serviceAccountName, Self.otherServiceAccountName] {
            // Names are unique regardless of case: Grafana derives the account's login from it.
            guard let existing = search.serviceAccounts.first(where: {
                $0.name.caseInsensitiveCompare(name) == .orderedSame
            }) else {
                let created: ServiceAccount = try decode(await write(
                    "POST",
                    path: "/api/serviceaccounts",
                    json: .object([
                        "name": .string(name),
                        "role": .string("Viewer"),
                        "isDisabled": .bool(false),
                    ])
                ))
                guard created.isUsable else { throw SetupError.unexpectedReply }
                return created
            }
            if existing.isUsable { return existing }
        }
        throw SetupError.serviceAccountsTaken
    }

    private func createToken(accountID: Int, name: String) async throws -> String {
        let token: CreatedToken = try decode(await write(
            "POST",
            path: "/api/serviceaccounts/\(accountID)/tokens",
            json: .object(["name": .string(name)])
        ))
        return token.key
    }

    static func tokenTimestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter.string(from: date)
    }

    // MARK: Instant Push

    /// The contact point setup made or set up for a server on this device, and a SHA-256 of the
    /// webhook URL it pointed it at: the URL ends in the webhook's token, which anyone could send
    /// alerts with, so it stays out of the app's preferences. While the contact point still has
    /// that URL, it counts as Girafana's own.
    struct KnownContactPoint: Sendable, Equatable {
        let uid: String
        let urlDigest: String

        init(uid: String, url: String) {
            self.init(uid: uid, urlDigest: Self.digest(url))
        }

        init(uid: String, urlDigest: String) {
            self.uid = uid
            self.urlDigest = urlDigest
        }

        func matches(uid: String, url: String) -> Bool {
            self.uid == uid && urlDigest == Self.digest(url)
        }

        static func digest(_ url: String) -> String {
            SHA256.hash(data: Data(url.utf8)).map { String(format: "%02x", $0) }.joined()
        }
    }

    /// What setup changes for Instant Push, worked out before anything changes.
    struct InstantPushPlan: Sendable {
        enum ContactPoint: Sendable {
            case create
            /// `current` is the contact point as Grafana showed it, which `apply` checks again
            /// before it writes. `upToDate` skips the write. `isOwn`: Girafana's own, which setup
            /// doesn't put back when the policies can't be saved, since it then already points
            /// where the user asked.
            case update(uid: String, current: [String: JSONValue], upToDate: Bool, isOwn: Bool)
        }

        enum Policies: Sendable, Equatable {
            /// Instant Push's policy is already there.
            case unchanged
            /// A policy of the user's own, or the default policy, already sends alerts to the
            /// contact point, so setup leaves the policies alone.
            case routedByUser
            /// Saved through the versioned API, which refuses the write when the tree changed
            /// since `object` was read.
            case saveVersioned(path: String, object: [String: JSONValue], routes: [JSONValue])
            /// Saved through the provisioning API, after checking the tree is still `current`.
            case saveLegacy(current: Route, planned: Route)
        }

        let webhookURL: String
        let credentials: String?
        let contactPoint: ContactPoint
        let policies: Policies
        /// Grafana has a webhook named Girafana that isn't Girafana's own and that points
        /// somewhere else. Setup changes it only once the user says so.
        let takesOverContactPoint: Bool
    }

    struct InstantPushResult: Sendable, Equatable {
        /// Keep it, and pass it to the next `prepareInstantPush`, to have the contact point count
        /// as Girafana's own while it points where setup pointed it.
        let contactPoint: KnownContactPoint
        /// The user's own notification policies send alerts to the contact point; setup left them.
        let routedByUserPolicies: Bool
    }

    /// Reads what's in Grafana and works out what to change, without changing anything. Throws
    /// when setup must leave something alone. `credentials` (gfi_…) are for the user's own relay,
    /// which takes only requests that carry them as a Bearer token; without them, any the contact
    /// point had are removed.
    func prepareInstantPush(
        webhookURL: String,
        credentials: String? = nil,
        knownContactPoint: KnownContactPoint? = nil
    ) async throws -> InstantPushPlan {
        do {
            let (contactPoint, takesOver) = try await planContactPoint(
                url: webhookURL,
                credentials: credentials,
                known: knownContactPoint
            )
            return InstantPushPlan(
                webhookURL: webhookURL,
                credentials: credentials,
                contactPoint: contactPoint,
                policies: try await planPolicies(),
                takesOverContactPoint: takesOver
            )
        } catch {
            throw SetupError(error, signIn: signIn)
        }
    }

    /// Makes the changes in `plan`, once the contact point is still as it was planned: the contact
    /// point first, since a policy can only use a contact point that exists, then the policies.
    /// When the policies can't be saved, a contact point setup added or took over goes back as it
    /// was, unless someone changed it since; Girafana's own stays pointed at Instant Push.
    func apply(_ plan: InstantPushPlan) async throws -> InstantPushResult {
        do {
            try await checkContactPointUnchanged(plan.contactPoint)
            let (uid, undo) = try await writeContactPoint(plan)
            do {
                try await writePolicies(plan.policies)
            } catch {
                guard let undo else { throw SetupError.policiesNotSaved }
                try await self.undo(undo, plan: plan)
                throw error
            }
            return InstantPushResult(
                contactPoint: KnownContactPoint(uid: uid, url: plan.webhookURL),
                routedByUserPolicies: plan.policies == .routedByUser
            )
        } catch {
            throw SetupError(error, signIn: signIn)
        }
    }

    /// Each integration of a contact point is listed on its own, under the contact point's name.
    private func girafanaContactPoints() async throws -> [[String: JSONValue]] {
        let points: [JSONValue] = try decode(await client.send(
            "GET",
            path: "/api/v1/provisioning/contact-points",
            queryItems: [URLQueryItem(name: "name", value: Self.contactPointName)]
        ))
        return points.compactMap(\.objectValue).filter { $0["name"]?.stringValue == Self.contactPointName }
    }

    private func planContactPoint(
        url: String,
        credentials: String?,
        known: KnownContactPoint?
    ) async throws -> (InstantPushPlan.ContactPoint, takesOver: Bool) {
        let named = try await girafanaContactPoints()
        guard let existing = named.first else { return (.create, false) }
        // Instant Push's policy sends every alert to this contact point, so any other integration
        // in it would get every alert too.
        guard named.count == 1,
              existing["type"]?.stringValue == "webhook",
              let uid = existing["uid"]?.stringValue
        else { throw SetupError.contactPointInUse }
        try Self.requireUnprovisioned(existing["provenance"]?.stringValue, .contactPoint)

        let settings = existing["settings"]?.objectValue ?? [:]
        let currentURL = settings["url"]?.stringValue ?? ""
        let isOwn = currentURL == url || known?.matches(uid: uid, url: currentURL) == true
        // Setup replaces the settings, and couldn't put back a secret Grafana hides, so it doesn't
        // take over a webhook with someone else's.
        if !isOwn && Self.hidesSecret(.object(settings)) { throw SetupError.contactPointHasSecrets }
        var withDefaults = settings
        if withDefaults["httpMethod"] == nil { withDefaults["httpMethod"] = .string("POST") }
        let upToDate = existing["disableResolveMessage"] != .bool(true)
            && withDefaults == Self.webhookSettings(url: url, credentials: nil)
            && credentials == nil
        return (.update(uid: uid, current: existing, upToDate: upToDate, isOwn: isOwn), !isOwn)
    }

    /// Whether Grafana shows a value in here as "[REDACTED]", which it does for every secret.
    private static func hidesSecret(_ value: JSONValue) -> Bool {
        switch value {
        case .string(let text): return text == "[REDACTED]"
        case .object(let fields): return fields.values.contains(where: hidesSecret)
        case .array(let items): return items.contains(where: hidesSecret)
        case .bool, .number, .null: return false
        }
    }

    /// The webhook's whole settings. Nothing else of a contact point setup takes over goes along,
    /// so none of its sign-ins or headers reach Instant Push.
    private static func webhookSettings(url: String, credentials: String?) -> [String: JSONValue] {
        var settings: [String: JSONValue] = ["url": .string(url), "httpMethod": .string("POST")]
        if let credentials {
            settings["authorization_scheme"] = .string("Bearer")
            settings["authorization_credentials"] = .string(credentials)
        }
        return settings
    }

    /// The contact point can change in Grafana while the user decides; what they agreed to, and
    /// what was checked, is the contact point as it was.
    private func checkContactPointUnchanged(_ planned: InstantPushPlan.ContactPoint) async throws {
        let named = try await girafanaContactPoints()
        switch planned {
        case .create:
            guard named.isEmpty else { throw SetupError.contactPointChanged }
        case .update(let uid, let current, _, _):
            guard named.count == 1, named[0]["uid"]?.stringValue == uid, named[0] == current else {
                throw SetupError.contactPointChanged
            }
        }
    }

    private func planPolicies() async throws -> InstantPushPlan.Policies {
        let receiver = Self.contactPointName
        if let versioned = try await versionedPolicyTree() {
            let (path, object) = versioned
            let metadata = object["metadata"]?.objectValue ?? [:]
            let annotations = metadata["annotations"]?.objectValue ?? [:]
            let provenance = annotations["grafana.com/provenance"]?.stringValue
                ?? annotations["grafana.app/provenance"]?.stringValue
            try Self.requireUnprovisioned(provenance, .policies)
            // Grafana only sends access annotations when requested (and omits them on normal
            // v1beta1 reads), so reject up front only when Grafana explicitly says false; the
            // PUT enforces write permissions otherwise.
            if annotations["grafana.com/access/canWrite"]?.stringValue == "false" {
                throw SetupError.notAdmin(signIn)
            }
            // Without a version, the save wouldn't be refused when the tree changed meanwhile.
            guard let version = metadata["resourceVersion"]?.stringValue, !version.isEmpty else {
                throw SetupError.unexpectedReply
            }
            let spec = object["spec"]?.objectValue ?? [:]
            let tree: Route = [
                "receiver": spec["defaults"]?.objectValue?["receiver"] ?? .string(""),
                "routes": spec["routes"] ?? .array([]),
            ]
            switch NotificationPolicyPlanner.plan(receiver: receiver, tree: tree) {
            case .unchanged: return .unchanged
            case .routedByUser: return .routedByUser
            case .add(let planned):
                return .saveVersioned(path: path, object: object, routes: planned["routes"]?.arrayValue ?? [])
            }
        }

        let tree: Route = try decode(await client.send("GET", path: "/api/v1/provisioning/policies"))
        try Self.requireUnprovisioned(tree["provenance"]?.stringValue, .policies)
        let current = NotificationPolicyPlanner.strippingProvenance(tree)
        switch NotificationPolicyPlanner.plan(receiver: receiver, tree: current) {
        case .unchanged: return .unchanged
        case .routedByUser: return .routedByUser
        case .add(let planned): return .saveLegacy(current: current, planned: planned)
        }
    }

    /// The notification policy tree from Grafana's versioned API (Grafana 12 and later) with the
    /// path to save it to, or nil when this Grafana doesn't have that API (or rejects the guessed
    /// namespace, such as Grafana Cloud's `stacks-<id>`), in which case setup falls back to the
    /// provisioning policies API which enforces its own permissions.
    private func versionedPolicyTree() async throws -> (String, [String: JSONValue])? {
        struct Org: Decodable { let id: Int }
        let org: Org
        do {
            org = try decode(await client.send("GET", path: "/api/org"))
        } catch GrafanaError.httpStatus(403, _), GrafanaError.httpStatus(404, _) {
            return nil
        }
        let namespace = org.id == 1 ? "default" : "org-\(org.id)"
        for version in ["v1beta1", "v0alpha1"] {
            let path = "/apis/notifications.alerting.grafana.app/\(version)/namespaces/\(namespace)/routingtrees/user-defined"
            let object: [String: JSONValue]
            do {
                object = try decode(await client.send("GET", path: path))
            } catch GrafanaError.httpStatus(403, _), GrafanaError.httpStatus(404, _) {
                continue
            }
            guard object["spec"]?.objectValue?["defaults"]?.objectValue?["receiver"]?.stringValue != nil else {
                return nil
            }
            return (path, object)
        }
        return nil
    }

    private enum Undo {
        case delete(uid: String)
        case restore(uid: String, contactPoint: [String: JSONValue])
    }

    private func writeContactPoint(_ plan: InstantPushPlan) async throws -> (uid: String, undo: Undo?) {
        let settings = Self.webhookSettings(url: plan.webhookURL, credentials: plan.credentials)
        switch plan.contactPoint {
        case .create:
            let created: [String: JSONValue] = try decode(await write(
                "POST",
                path: "/api/v1/provisioning/contact-points",
                json: .object([
                    "name": .string(Self.contactPointName),
                    "type": .string("webhook"),
                    "settings": .object(settings),
                    "disableResolveMessage": .bool(false),
                ]),
                headers: Self.keepEditable
            ))
            guard let uid = created["uid"]?.stringValue else {
                throw GrafanaError.decodingFailed("The new contact point has no uid.")
            }
            return (uid, .delete(uid: uid))

        case .update(let uid, let current, let upToDate, let isOwn):
            if upToDate { return (uid, nil) }
            var original = current
            original.removeValue(forKey: "provenance")
            var updated = original
            updated["settings"] = .object(settings)
            updated["disableResolveMessage"] = .bool(false)
            _ = try await write(
                "PUT",
                path: "/api/v1/provisioning/contact-points/\(uid)",
                json: .object(updated),
                headers: Self.keepEditable
            )
            return (uid, isOwn ? nil : .restore(uid: uid, contactPoint: original))
        }
    }

    private func writePolicies(_ policies: InstantPushPlan.Policies) async throws {
        switch policies {
        case .unchanged, .routedByUser:
            return

        case .saveVersioned(let path, let object, let routes):
            var spec = object["spec"]?.objectValue ?? [:]
            spec["routes"] = .array(routes)
            let metadata = object["metadata"]?.objectValue ?? [:]
            var updated = object
            updated["spec"] = .object(spec)
            // What says which version this change builds on; the rest of the metadata is Grafana's.
            var updatedMetadata: [String: JSONValue] = [
                "name": metadata["name"] ?? .string("user-defined"),
                "resourceVersion": metadata["resourceVersion"] ?? .null,
            ]
            if let namespace = metadata["namespace"] {
                updatedMetadata["namespace"] = namespace
            }
            updated["metadata"] = .object(updatedMetadata)
            do {
                _ = try await write("PUT", path: path, json: .object(updated))
            } catch GrafanaError.httpStatus(409, _) {
                throw SetupError.policiesChanged
            }

        case .saveLegacy(let current, let planned):
            // The provisioning API saves the whole tree without a version, so setup checks just
            // before that nobody changed it since it was read.
            let now: Route = try decode(await client.send("GET", path: "/api/v1/provisioning/policies"))
            try Self.requireUnprovisioned(now["provenance"]?.stringValue, .policies)
            guard NotificationPolicyPlanner.strippingProvenance(now) == current else {
                throw SetupError.policiesChanged
            }
            _ = try await write(
                "PUT",
                path: "/api/v1/provisioning/policies",
                json: .object(planned),
                headers: Self.keepEditable
            )
        }
    }

    /// Puts the contact point back after the policies couldn't be saved, when it's still as setup
    /// wrote it: putting it back over someone else's change would undo theirs. It skips
    /// `beforeWrite`: it repairs what setup already changed on this server, whatever changed in
    /// the app since.
    private func undo(_ undo: Undo, plan: InstantPushPlan) async throws {
        let uid: String
        let left: SetupError.LeftChanged
        switch undo {
        case .delete(let id): (uid, left) = (id, .contactPointAdded)
        case .restore(let id, _): (uid, left) = (id, .contactPointChanged)
        }
        do {
            let points: [JSONValue] = try decode(await client.send("GET", path: "/api/v1/provisioning/contact-points"))
            let matching = points.compactMap(\.objectValue).filter { $0["uid"]?.stringValue == uid }
            if matching.isEmpty, case .delete = undo { return }
            guard matching.count == 1, Self.isAsWritten(matching[0], plan: plan) else {
                throw SetupError.notUndone(left)
            }
            switch undo {
            case .delete:
                _ = try await client.send("DELETE", path: "/api/v1/provisioning/contact-points/\(uid)")
            case .restore(_, let contactPoint):
                _ = try await client.send(
                    "PUT",
                    path: "/api/v1/provisioning/contact-points/\(uid)",
                    json: .object(contactPoint),
                    headers: Self.keepEditable
                )
            }
        } catch let error as SetupError {
            throw error
        } catch {
            throw SetupError.notUndone(left)
        }
    }

    /// Whether a contact point is still as `plan` had setup write it. Grafana hides the credentials,
    /// so those count by name only.
    private static func isAsWritten(_ point: [String: JSONValue], plan: InstantPushPlan) -> Bool {
        let settings = point["settings"]?.objectValue ?? [:]
        let written = webhookSettings(url: plan.webhookURL, credentials: plan.credentials)
        return point["name"]?.stringValue == contactPointName
            && point["type"]?.stringValue == "webhook"
            && point["disableResolveMessage"] != .bool(true)
            && Set(settings.keys) == Set(written.keys)
            && settings["url"] == written["url"]
            && settings["httpMethod"] == written["httpMethod"]
            && settings["authorization_scheme"] == written["authorization_scheme"]
    }

    /// Every change setup makes goes through here, right after `beforeWrite`.
    private func write(
        _ method: String,
        path: String,
        json: JSONValue? = nil,
        headers: [String: String] = [:]
    ) async throws -> Data {
        try await beforeWrite()
        return try await client.send(method, path: path, json: json, headers: headers)
    }

    enum Resource: Sendable {
        case contactPoint
        case policies
    }

    /// The contact point setup made or set up for a server on this device. Kept on the device
    /// only: another device asks once before taking it over.
    static func knownContactPoint(for serverID: UUID, defaults: UserDefaults = .standard) -> KnownContactPoint? {
        guard let stored = defaults.dictionary(forKey: contactPointKey(serverID)),
              let uid = stored["uid"] as? String,
              let digest = stored["urlSHA256"] as? String
        else { return nil }
        return KnownContactPoint(uid: uid, urlDigest: digest)
    }

    static func rememberContactPoint(_ contactPoint: KnownContactPoint, for serverID: UUID, defaults: UserDefaults = .standard) {
        defaults.set(["uid": contactPoint.uid, "urlSHA256": contactPoint.urlDigest], forKey: contactPointKey(serverID))
    }

    private static func contactPointKey(_ serverID: UUID) -> String {
        "GrafanaSetup.contactPoint.\(serverID.uuidString)"
    }

    /// Keeps what setup writes editable in Grafana's UI.
    static let keepEditable = ["X-Disable-Provenance": "true"]

    /// Setup leaves alone what a file or another tool provisions: that file or tool would undo the
    /// change, or stop managing the resource.
    static func requireUnprovisioned(_ provenance: String?, _ resource: Resource) throws {
        switch provenance ?? "" {
        case "", "none": return
        default: throw SetupError.provisioned(resource)
        }
    }

    // MARK: Errors

    /// Every message is Girafana's own: a server's reply can echo what was sent, credentials included.
    enum SetupError: LocalizedError, Equatable {
        case needsHTTPS
        case untrustedCertificate
        case redirected
        case signInFailed(SignIn)
        case notAdmin(SignIn)
        case grafanaTooOld
        case serviceAccountsTaken
        case contactPointInUse
        case contactPointHasSecrets
        case contactPointChanged
        case provisioned(Resource)
        case policiesChanged
        /// The policies couldn't be saved, and neither could the contact point be put back.
        case notUndone(LeftChanged)
        /// Girafana's own contact point points at Instant Push, but the policies couldn't be saved.
        case policiesNotSaved
        case proEnded
        case destinationChanged
        case unexpectedStatus(Int)
        case unexpectedReply
        case connection

        enum LeftChanged: Sendable {
            case contactPointAdded
            case contactPointChanged
        }

        init(_ error: Error, signIn: SignIn) {
            if let setupError = error as? SetupError {
                self = setupError
            } else if let urlError = error as? URLError {
                switch urlError.code {
                case .serverCertificateUntrusted, .serverCertificateHasBadDate,
                     .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid:
                    self = .untrustedCertificate
                default:
                    self = .connection
                }
            } else if let grafanaError = error as? GrafanaError {
                switch grafanaError {
                case .httpStatus(300..<400, _): self = .redirected
                case .httpStatus(401, _): self = .signInFailed(signIn)
                case .httpStatus(403, _): self = .notAdmin(signIn)
                case .httpStatus(404, _): self = .grafanaTooOld
                case .httpStatus(let code, _): self = .unexpectedStatus(code)
                case .decodingFailed, .invalidURL, .missingCredentials, .keychainUnavailable: self = .unexpectedReply
                }
            } else {
                self = .connection
            }
        }

        var errorDescription: String? {
            switch self {
            case .needsHTTPS:
                return "Girafana sends an admin sign-in only over HTTPS. Change the server URL to start with https://, or make this change in Grafana yourself."
            case .untrustedCertificate:
                return "This device doesn't trust the server's certificate, so Girafana didn't send your admin sign-in. Use a certificate this device trusts, or make this change in Grafana yourself."
            case .redirected:
                return "The server redirected to another address, so Girafana didn't send your admin sign-in there. Check the server URL, including any path such as /grafana."
            case .signInFailed(.password):
                return "Grafana didn't accept this sign-in. Check your username and password. If you sign in to Grafana with SSO, use an admin token instead."
            case .signInFailed(.token):
                return "Grafana didn't accept this token. Check that it's complete and hasn't expired or been deleted."
            case .notAdmin(.password):
                return "This account doesn't have the Admin role in Grafana. Sign in with an account that does."
            case .notAdmin(.token):
                return "This token doesn't have the Admin role in Grafana. Use a token from a service account that does."
            case .grafanaTooOld:
                return "Setup didn't work on this server. Check the server URL, including any path such as /grafana, and make sure it runs Grafana 9.1 or later."
            case .serviceAccountsTaken:
                return "Grafana already has service accounts named Girafana and Girafana Viewer, but neither is an enabled Viewer. Rename one in Grafana, or enable one and give it the Viewer role, then try again."
            case .contactPointInUse:
                return "Grafana already has a contact point named Girafana that isn't a single webhook, so setup didn't change it. Rename it in Grafana, then try again."
            case .contactPointHasSecrets:
                return "Grafana already has a contact point named Girafana that uses its own credentials to send alerts somewhere else, so setup didn't change it. Rename it in Grafana, then try again."
            case .contactPointChanged:
                return "The Girafana contact point changed while setup was running, so Girafana left everything as it was. Try again."
            case .provisioned(.contactPoint):
                return "The Girafana contact point is provisioned by a file or a tool such as Terraform, so Girafana can't change it. Set its webhook URL there to the one in Instant Push settings."
            case .provisioned(.policies):
                return "Your notification policies are provisioned by a file or a tool such as Terraform, so Girafana can't change them. Make this change there, using the steps under Grafana Alerting in Instant Push settings."
            case .policiesChanged:
                return "Your notification policies changed while setup was running, so Girafana left everything as it was. Try again."
            case .unexpectedStatus(let code):
                return "Grafana returned an error (HTTP \(code)), so setup stopped. Try again, or check Grafana's server log for the reason."
            case .unexpectedReply:
                return "The server sent an unexpected reply, so setup stopped. Check the server URL, including any path such as /grafana, then try again."
            case .notUndone(.contactPointAdded):
                return "Setup stopped partway and couldn't remove the Girafana contact point it added. Nothing sends alerts to it. Try again, or delete it in Grafana."
            case .notUndone(.contactPointChanged):
                return "Setup stopped partway and couldn't put the Girafana contact point back as it was. Alerts your notification policies send to it now go to Instant Push instead. Try again, or change it back in Grafana."
            case .policiesNotSaved:
                return "Setup stopped partway and couldn't add the notification policy that sends every alert to the Girafana contact point. Only alerts your notification policies already send to it go to Instant Push. Try again, or add the policy in Grafana."
            case .proEnded:
                return "Girafana Pro is no longer active, so setup stopped. Make this change in Grafana yourself instead."
            case .destinationChanged:
                return "The server URL changed, so setup stopped. Close this, check the server URL, then try again."
            case .connection:
                return "Girafana couldn't reach the server, so setup stopped. Check your connection and the server URL, then try again."
            }
        }
    }

    // MARK: Helpers

    private func decode<T: Decodable>(_ data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw GrafanaError.decodingFailed(error.localizedDescription)
        }
    }

    private static func messageID(of error: GrafanaError) -> String? {
        guard case .httpStatus(_, let body) = error,
              let data = body.data(using: .utf8),
              let object = try? JSONDecoder().decode(JSONValue.self, from: data).objectValue,
              case .string(let id)? = object["messageId"]
        else { return nil }
        return id
    }
}

/// Hands a redirect back as the response instead of following it, so the sign-in, and what setup
/// writes, never reach another address.
private final class RefusesRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        nil
    }
}
