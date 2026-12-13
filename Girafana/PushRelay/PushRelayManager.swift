import Foundation
import Observation
import UserNotifications

#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Instant push through the Girafana relay.
///
/// Alertmanager or a Grafana contact point posts to a webhook URL on the relay, and the relay sends
/// an APNs push to every device that listens to that webhook. Each server has at most one webhook.
/// Its URL and join token are stored in iCloud Keychain, so the user's other devices find it and
/// join it: whether Instant Push is on for a server is the same on every device.
///
/// Message channels use the same machinery: a channel is a webhook of its own, keyed by the
/// channel's id instead of a server's, that scripts and services post plain messages to (see
/// `MessageChannel`).
///
/// The background alert check keeps running alongside. It skips alerts a relay push already
/// showed (see `RelayedAlerts`), so an alert never arrives twice, and it still catches alerts that
/// Alertmanager doesn't route to the relay.
@MainActor
@Observable
final class PushRelayManager {
    static let shared = PushRelayManager()
    static let defaultRelayURL = URL(string: "https://relay.girafana.app")!
    /// A different relay, for development. Set with `defaults write app.girafana girafana.pushRelayURL <url>`.
    private static let relayURLOverrideKey = "girafana.pushRelayURL"

    /// Critical Alerts need an entitlement that Apple grants on request. Until the app is signed
    /// with it, this Info.plist flag stays off and Girafana never asks for them.
    static var criticalAlertsAvailable: Bool {
        Bundle.main.object(forInfoDictionaryKey: "GirafanaCriticalAlerts") as? Bool ?? false
    }

    static var environment: String {
        #if DEBUG
        "development"
        #else
        "production"
        #endif
    }

    static var platform: String {
        #if os(macOS)
        "macos"
        #else
        UIDevice.current.userInterfaceIdiom == .pad ? "ipados" : "ios"
        #endif
    }

    enum EnableError: LocalizedError {
        case notificationsOff(String)
        case noPushToken

        var errorDescription: String? {
            switch self {
            case .notificationsOff(let hint):
                return hint
            case .noPushToken:
                return "Couldn't register this device for push notifications. Check your internet connection and try again."
            }
        }
    }

    private(set) var state: PushRelayState
    /// This device's webhooks as the relay last reported them, by server.
    private(set) var subscriptions: [UUID: PushRelayClient.Subscription] = [:]
    private(set) var isWorking = false
    private(set) var lastError: String?
    /// The user's message channels, as iCloud Keychain last had them on this device.
    private(set) var channels: [MessageChannel] = []

    @ObservationIgnored private let store = CredentialStore.shared
    @ObservationIgnored private var deviceToken: String?
    /// The token goes to the relay once per launch even when unchanged, in case the relay dropped it.
    @ObservationIgnored private var sentTokenThisLaunch = false
    @ObservationIgnored private var tokenWaiters: [UUID: CheckedContinuation<String?, Never>] = [:]
    /// The last operation in line. Every operation that talks to the relay waits for the one
    /// before it, so a refresh never interleaves with turning a server on or off.
    @ObservationIgnored private var queue: Task<Void, Never>?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var refreshAgain = false

    private init() {
        state = CredentialStore.shared.loadPushRelayState()
        channels = CredentialStore.shared.loadMessageChannels()
    }

    var relayURL: URL {
        if let raw = UserDefaults.standard.string(forKey: Self.relayURLOverrideKey),
           let url = URL(string: raw),
           url.scheme == "https" || url.scheme == "http"
        {
            return url
        }
        return Self.defaultRelayURL
    }

    private var client: PushRelayClient { PushRelayClient(baseURL: relayURL) }

    // MARK: - Status

    func isEnabled(for serverID: UUID) -> Bool {
        activeWebhook(for: serverID) != nil
    }

    func webhookURL(for serverID: UUID) -> String? {
        activeWebhook(for: serverID)?.url
    }

    /// The server's webhook, unless the relay lost it (see `lostWebhook(for:)`).
    private func activeWebhook(for serverID: UUID) -> PushRelayWebhook? {
        guard let webhook = store.loadRelayWebhook(for: serverID), webhook.lost != true else { return nil }
        return webhook
    }

    /// The server's webhook when the relay lost it and couldn't restore it. Instant Push is off
    /// for the server until the user turns it on again, which makes a new webhook.
    func lostWebhook(for serverID: UUID) -> PushRelayWebhook? {
        guard let webhook = store.loadRelayWebhook(for: serverID), webhook.lost == true else { return nil }
        return webhook
    }

    struct OwnRelayCredentials: Equatable {
        /// The webhook token (gfr_…) the user's relay posts to relay.girafana.app with.
        let token: String
        /// The seal key (gfk_…).
        let key: String
        /// What Alertmanager or Grafana sends to the user's relay (gfi_…).
        let ingress: String
    }

    /// What a relay the user runs needs for this server, and what Alertmanager or Grafana needs to
    /// post to it. Nil for a webhook made before seal keys existed: a key made now on one device
    /// could differ from one another device makes before iCloud Keychain syncs, so such a webhook
    /// has to be replaced (Instant Push off and on) to get one.
    func ownRelayCredentials(for serverID: UUID) -> OwnRelayCredentials? {
        guard let webhook = activeWebhook(for: serverID),
              let token = webhook.token,
              let key = webhook.sealKey,
              let ingress = try? RelayPushContent.ingressToken(forKey: key)
        else {
            return nil
        }
        return OwnRelayCredentials(token: token, key: key, ingress: ingress)
    }

    /// True once the server's own relay has sent an alert. relay.girafana.app then takes only
    /// sealed alerts for it. What the relay last reported counts over the synced copy: a relay
    /// that lost its data may have the webhook open until a refresh locks it again.
    func usesOwnRelay(_ serverID: UUID) -> Bool {
        if let subscription = subscriptions[serverID] { return subscription.sealed == true }
        return activeWebhook(for: serverID)?.sealed == true
    }

    /// True when the user chose their own relay for the server, on any of their devices.
    func choseOwnRelay(_ serverID: UUID) -> Bool {
        activeWebhook(for: serverID)?.ownRelay == true || usesOwnRelay(serverID)
    }

    /// Saves the user's choice with the webhook in iCloud Keychain. relay.girafana.app learns it
    /// only from the first sealed alert, or when it restores the webhook.
    func setOwnRelay(_ ownRelay: Bool, for serverID: UUID) {
        guard var webhook = activeWebhook(for: serverID), (webhook.ownRelay == true) != ownRelay else { return }
        webhook.ownRelay = ownRelay ? true : nil
        store.saveRelayWebhook(webhook, for: serverID)
    }

    /// True once the server's webhook has received an alert, which shows that Alertmanager or
    /// Grafana is set up.
    func hasReceivedAlert(for serverID: UUID) -> Bool {
        state.deliveringServerIDs.contains(serverID) && isEnabled(for: serverID)
    }

    // MARK: - Push token

    /// Asks Apple for this device's push token when any server uses Instant Push. The app delegate
    /// hands the token to `didRegister(deviceToken:)`, which brings the relay up to date.
    func start() {
        let usesRelay = !wantedIDs().isEmpty
        if usesRelay || store.loadRelayDevice() != nil {
            registerForRemoteNotifications()
        }
    }

    func didRegister(deviceToken data: Data) {
        let token = data.map { String(format: "%02x", $0) }.joined()
        deviceToken = token
        resumeTokenWaiters(with: token)
        scheduleRefresh()
    }

    func didFailToRegister(_ error: Error) {
        lastError = "Couldn't register this device for push notifications: \(error.localizedDescription)"
        resumeTokenWaiters(with: nil)
    }

    private func registerForRemoteNotifications() {
        #if os(iOS)
        UIApplication.shared.registerForRemoteNotifications()
        #elseif os(macOS)
        NSApplication.shared.registerForRemoteNotifications()
        #endif
    }

    /// This device's push token, waiting up to 20 seconds for Apple when it isn't known yet.
    private func pushToken() async -> String? {
        if let deviceToken { return deviceToken }
        registerForRemoteNotifications()
        let id = UUID()
        return await withCheckedContinuation { continuation in
            tokenWaiters[id] = continuation
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(20))
                self?.tokenWaiters.removeValue(forKey: id)?.resume(returning: nil)
            }
        }
    }

    private func resumeTokenWaiters(with token: String?) {
        let waiters = tokenWaiters
        tokenWaiters = [:]
        waiters.values.forEach { $0.resume(returning: token) }
    }

    // MARK: - Turning Instant Push on and off

    /// Turns Instant Push on for a server: joins its webhook when another device already made one,
    /// or makes a new one. Afterwards `webhookURL(for:)` has the URL for Alertmanager or Grafana.
    func enable(for server: ServerProfile) async throws {
        try await serialized { try await self.performEnable(for: server.id, channelName: nil) }
        scheduleRefresh()
    }

    /// Makes a message channel: a webhook of its own that scripts and services post plain
    /// messages to. Returns the channel's id; `webhookURL(for:)` has its URL.
    @discardableResult
    func createChannel(named name: String) async throws -> UUID {
        let id = UUID()
        let name = Self.channelName(name)
        try await serialized { try await self.performEnable(for: id, channelName: name) }
        scheduleRefresh()
        return id
    }

    /// Gives a channel whose webhook the relay lost a new webhook URL, under the same name.
    func renewChannel(_ id: UUID) async throws {
        try await serialized {
            let name = self.store.loadRelayWebhook(for: id)?.channelName ?? ""
            try await self.performEnable(for: id, channelName: name)
        }
        scheduleRefresh()
    }

    /// Renames a channel on every device. The relay doesn't know channel names: the notification
    /// extension adds the name on the device.
    func renameChannel(_ id: UUID, to name: String) {
        guard var webhook = store.loadRelayWebhook(for: id), webhook.channelName != nil else { return }
        let name = Self.channelName(name)
        guard webhook.channelName != name else { return }
        webhook.channelName = name
        store.saveRelayWebhook(webhook, for: id)
        reloadChannels()
    }

    /// Deletes a channel on every device. Its URL stops working.
    func deleteChannel(_ id: UUID) async {
        try? await serialized { await self.performDisable(for: id) }
    }

    /// The name a channel is saved under: trimmed, and never empty, because notifications show it.
    nonisolated static func channelName(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Messages" : String(trimmed.prefix(100))
    }

    private func reloadChannels() {
        let loaded = store.loadMessageChannels()
        if loaded != channels { channels = loaded }
    }

    /// Everything this device should listen to: servers with Instant Push on, and channels.
    private func wantedIDs() -> [UUID] {
        let servers = store.loadServers().filter { !$0.isDemo && isEnabled(for: $0.id) }.map(\.id)
        return servers + store.loadMessageChannels().filter { $0.webhook.lost != true }.map(\.id)
    }

    /// Turns Instant Push on for a server, or makes or renews a channel (`channelName` set).
    private func performEnable(for id: UUID, channelName: String?) async throws {
        isWorking = true
        defer { isWorking = false }
        lastError = nil

        let permission = await AlertNotificationManager.shared.requestPermissionAndEnable()
        guard permission.isEnabled else {
            throw EnableError.notificationsOff(
                permission.userFacingHint
                    ?? "Notifications are turned off for Girafana. Enable them in \(GirafanaSystem.notificationSettingsPath)."
            )
        }
        guard let token = await pushToken() else { throw EnableError.noPushToken }
        let (device, _) = try await withDevice(token: token) { try await self.client.subscriptions($0) }

        let existing = store.loadRelayWebhook(for: id)
        if let existing, existing.lost != true {
            do {
                subscriptions[id] = try await subscribe(device, id: id, webhook: existing)
                updateDelivering()
                return
            } catch PushRelayClient.RelayError.notFound {
                // The old webhook is gone for good. Make a new one; the settings screen shows its URL.
            }
        }
        let created = try await subscribe(device, id: id, webhook: nil)
        guard let url = created.webhookURL, let joinToken = created.joinToken else {
            throw PushRelayClient.RelayError.invalidResponse
        }
        // Another device may have turned Instant Push on at the same time, and its webhook may
        // have arrived through iCloud Keychain meanwhile. Use that one and drop this new one, so
        // the devices don't end up on different URLs.
        if let other = Self.otherDevicesWebhook(store.loadRelayWebhook(for: id), replacing: existing) {
            try? await client.unsubscribe(device, hookID: created.hookId)
            subscriptions[id] = try await subscribe(device, id: id, webhook: other)
            updateDelivering()
            return
        }
        // A webhook that replaces a lost one keeps its seal key and the user's choice of relay,
        // so the credentials in Alertmanager or Grafana stay valid.
        let webhook = PushRelayWebhook(
            url: url,
            joinToken: joinToken,
            hookID: created.hookId,
            sealKey: existing?.sealKey ?? RelayPushContent.makeKey(),
            ownRelay: existing?.ownRelay,
            // Read again: a rename while the relay answered must win over the name passed in.
            channelName: store.loadRelayWebhook(for: id)?.channelName ?? channelName ?? existing?.channelName
        )
        store.saveRelayWebhook(webhook, for: id)
        subscriptions[id] = created
        updateDelivering()
        reloadChannels()
    }

    /// The webhook another device saved while this one made a new one, if any. Only a different
    /// hook counts: the old record may have changed meanwhile (the first sealed alert sets
    /// `sealed`) without being another device's webhook, and joining it would fail.
    nonisolated static func otherDevicesWebhook(
        _ saved: PushRelayWebhook?,
        replacing existing: PushRelayWebhook?
    ) -> PushRelayWebhook? {
        guard let saved, saved.lost != true, saved.hookID != existing?.hookID else { return nil }
        return saved
    }

    /// Turns Instant Push off for a server on every device: this device leaves the webhook and it
    /// is removed from iCloud Keychain, so the other devices leave it on their next refresh.
    func disable(for server: ServerProfile) async {
        try? await serialized { await self.performDisable(for: server.id) }
    }

    private func performDisable(for id: UUID) async {
        isWorking = true
        defer { isWorking = false }
        lastError = nil

        var hookIDs = Set([subscriptions[id]?.hookId, store.loadRelayWebhook(for: id)?.hookID].compactMap { $0 })
        if let device = store.loadRelayDevice() {
            if let list = try? await client.subscriptions(device) {
                hookIDs.formUnion(list.subscriptions.filter { $0.ref == id.uuidString }.map(\.hookId))
            }
            for hookID in hookIDs {
                try? await client.unsubscribe(device, hookID: hookID)
            }
        }
        store.deleteRelayWebhook(for: id)
        subscriptions[id] = nil
        updateDelivering()
        reloadChannels()
    }

    /// Turns Critical Alerts on or off for this device. They need the user's separate permission.
    func setCriticalAlerts(_ enabled: Bool) async {
        lastError = nil
        if enabled && Self.criticalAlertsAvailable {
            let center = UNUserNotificationCenter.current()
            _ = try? await center.requestAuthorization(options: [.alert, .badge, .sound, .criticalAlert])
            let settings = await center.notificationSettings()
            guard settings.criticalAlertSetting == .enabled else {
                state.criticalAlerts = false
                save()
                lastError = "Critical Alerts are turned off for Girafana. Enable them in \(GirafanaSystem.notificationSettingsPath)."
                return
            }
        }
        state.criticalAlerts = enabled && Self.criticalAlertsAvailable
        save()
        await refresh()
    }

    func sendTest(for server: ServerProfile, critical: Bool) async throws {
        try await sendTest(for: server.id, critical: critical)
    }

    /// Sends a test push for a server's or a channel's webhook to this device.
    func sendTest(for id: UUID, critical: Bool) async throws {
        try await serialized { try await self.performSendTest(for: id, critical: critical) }
    }

    private func performSendTest(for id: UUID, critical: Bool) async throws {
        guard let device = store.loadRelayDevice() else { throw PushRelayClient.RelayError.unauthorized }
        let hookID = subscriptions[id]?.hookId ?? store.loadRelayWebhook(for: id)?.hookID
        do {
            try await client.sendTest(device, hookID: hookID, critical: critical)
        } catch let error as PushRelayClient.RelayError where error.needsNewPushToken {
            // The relay lost this device's push token. Send it again and retry once.
            sentTokenThisLaunch = false
            guard let token = await pushToken() else { throw EnableError.noPushToken }
            let current = try await ensureDevice(token: token)
            try await client.sendTest(current, hookID: hookID, critical: critical)
        }
    }

    // MARK: - Keeping the relay up to date

    /// Refreshes in the background. A request that comes in while one runs makes it run once
    /// more afterwards, so the last change is never missed.
    func scheduleRefresh() {
        guard refreshTask == nil else {
            refreshAgain = true
            return
        }
        refreshTask = Task {
            repeat {
                refreshAgain = false
                await refresh()
            } while refreshAgain
            refreshTask = nil
        }
    }

    /// Brings the relay in line with this device: joins webhooks another device made, leaves the
    /// ones that were turned off or replaced (or all of them while notifications are off), updates
    /// the settings, and reads whether each webhook has received an alert yet.
    func refresh() async {
        try? await serialized { await self.performRefresh() }
    }

    private func performRefresh() async {
        reloadChannels()
        let wanted = wantedIDs()
        guard !wanted.isEmpty || store.loadRelayDevice() != nil else {
            subscriptions = [:]
            updateDelivering()
            return
        }
        guard let token = deviceToken else {
            // didRegister(deviceToken:) refreshes again once Apple answers.
            registerForRemoteNotifications()
            return
        }
        let notificationsOn = store.loadNotificationPreferences().enabled

        do {
            let (known, list) = try await withDevice(token: token) { try await self.client.subscriptions($0) }
            var device = known
            if !list.pushReady {
                // Apple rejected the token the relay had. Send the current one.
                sentTokenThisLaunch = false
                device = try await ensureDevice(token: token)
            }
            let remote = Dictionary(list.subscriptions.map { ($0.hookId, $0) }, uniquingKeysWith: { first, _ in first })

            var byServer: [UUID: PushRelayClient.Subscription] = [:]
            if notificationsOn {
                for id in wanted {
                    guard let webhook = store.loadRelayWebhook(for: id) else { continue }
                    let options = options()
                    if let current = remote[webhook.hookID],
                       current.ref == id.uuidString,
                       current.critical == options.critical,
                       current.resolved == options.resolved,
                       (current.label ?? "") == options.label,
                       webhook.sealed != true || current.sealed == true
                    {
                        byServer[id] = current
                        rememberSealed(current, id: id)
                        continue
                    }
                    do {
                        // Also brings the webhook back under the same URL if the relay lost it.
                        let joined = try await subscribe(device, id: id, webhook: webhook)
                        byServer[id] = joined
                        rememberSealed(joined, id: id)
                    } catch PushRelayClient.RelayError.notFound {
                        // The relay deleted this webhook and couldn't restore it (it was made
                        // before webhooks could be). Turn Instant Push off rather than quietly
                        // making a URL Alertmanager doesn't know: the background check covers
                        // this server until it's back on, and every device says why.
                        markLost(webhook, id: id)
                    }
                }
            }

            // Leave every webhook this device shouldn't listen to: servers that were removed or
            // turned off, and older webhooks of a server whose synced webhook was replaced.
            let keep = Set(byServer.values.map(\.hookId))
            for subscription in list.subscriptions where !keep.contains(subscription.hookId) {
                try? await client.unsubscribe(device, hookID: subscription.hookId)
            }

            subscriptions = byServer
            updateDelivering()
            reloadChannels()
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }

    private struct SubscriptionOptions {
        let label: String
        let critical: Bool
        let resolved: Bool
    }

    private func options() -> SubscriptionOptions {
        SubscriptionOptions(
            // The relay doesn't get server names: the notification extension adds them on the
            // device. An empty label clears one an earlier version sent.
            label: "",
            critical: state.criticalAlerts && Self.criticalAlertsAvailable,
            resolved: store.loadNotificationPreferences().notifyOnResolved
        )
    }

    /// Keeps the webhook's sealed-only lock with the webhook in iCloud Keychain, so a restored
    /// webhook gets it back. Reads the record again first: the one read before the relay answered
    /// may be stale by now.
    private func rememberSealed(_ subscription: PushRelayClient.Subscription, id: UUID) {
        guard subscription.sealed == true,
              var webhook = store.loadRelayWebhook(for: id),
              webhook.hookID == subscription.hookId,
              webhook.sealed != true
        else {
            return
        }
        webhook.sealed = true
        store.saveRelayWebhook(webhook, for: id)
    }

    /// Notes that the relay lost the webhook for good, unless the record changed meanwhile (for
    /// example because the user turned Instant Push off and on).
    private func markLost(_ webhook: PushRelayWebhook, id: UUID) {
        guard var current = store.loadRelayWebhook(for: id), current.hookID == webhook.hookID else { return }
        current.lost = true
        store.saveRelayWebhook(current, for: id)
    }

    /// Runs `request` with this install's relay device. When the relay doesn't know the device,
    /// for example because it lost its data, the device registers again and `request` runs once
    /// more.
    private func withDevice<T>(
        token: String,
        _ request: (PushRelayDevice) async throws -> T
    ) async throws -> (PushRelayDevice, T) {
        let device = try await ensureDevice(token: token)
        do {
            return (device, try await request(device))
        } catch PushRelayClient.RelayError.unauthorized {
            store.deleteRelayDevice()
            sentTokenThisLaunch = false
            let registered = try await ensureDevice(token: token)
            return (registered, try await request(registered))
        }
    }

    private func subscribe(
        _ device: PushRelayDevice,
        id: UUID,
        webhook: PushRelayWebhook?
    ) async throws -> PushRelayClient.Subscription {
        let options = options()
        return try await client.subscribe(
            device,
            webhook: webhook,
            ref: id.uuidString,
            label: options.label,
            critical: options.critical,
            resolved: options.resolved
        )
    }

    /// Registers this install with the relay, or sends it a new push token.
    private func ensureDevice(token: String) async throws -> PushRelayDevice {
        let relay = relayURL.absoluteString
        if let device = store.loadRelayDevice() {
            if device.relayURL == relay {
                if state.lastSentToken == token && sentTokenThisLaunch { return device }
                do {
                    try await client.updateDevice(device, token: token, environment: Self.environment)
                    state.lastSentToken = token
                    sentTokenThisLaunch = true
                    save()
                    return device
                } catch PushRelayClient.RelayError.unauthorized {
                    // The relay removed this device, for example after its token stopped working.
                }
            }
            store.deleteRelayDevice()
        }

        let registration = try await client.register(
            token: token,
            environment: Self.environment,
            platform: Self.platform
        )
        let device = PushRelayDevice(
            relayURL: relay,
            deviceID: registration.deviceId,
            secret: registration.deviceSecret
        )
        store.saveRelayDevice(device)
        state.lastSentToken = token
        sentTokenThisLaunch = true
        save()
        return device
    }

    /// Runs `operation` after every operation queued before it.
    private func serialized<T: Sendable>(_ operation: @escaping @MainActor () async throws -> T) async throws -> T {
        let previous = queue
        let task = Task { @MainActor () async throws -> T in
            await previous?.value
            return try await operation()
        }
        queue = Task { _ = try? await task.value }
        return try await task.value
    }

    private func updateDelivering() {
        let delivering = subscriptions.compactMap { $0.value.lastAlertAt != nil ? $0.key : nil }.sorted {
            $0.uuidString < $1.uuidString
        }
        if delivering != state.deliveringServerIDs {
            state.deliveringServerIDs = delivering
            save()
        }
    }

    private func save() {
        store.savePushRelayState(state)
    }
}
