import Foundation

/// StoreKit 2 product identifiers for Girafana Pro (Universal Purchase across iOS, iPadOS, macOS, and tvOS).
public enum ProProductID: String, CaseIterable, Identifiable, Codable, Sendable {
    case annual = "app.girafana.pro.annual"
    case lifetime = "app.girafana.pro.lifetime"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .annual: return "Annual"
        case .lifetime: return "Lifetime"
        }
    }

    public var badge: String? {
        switch self {
        case .annual: return "7-Day Free Trial"
        case .lifetime: return "Best Value"
        }
    }

    public var subtitle: String {
        switch self {
        case .annual: return "7 days free, then billed yearly"
        case .lifetime: return "Pay once, own forever · No subscription"
        }
    }

    public var fallbackPrice: String {
        switch self {
        case .annual: return "$9.99"
        case .lifetime: return "$24.99"
        }
    }

    public var periodSuffix: String {
        switch self {
        case .annual: return "/ year"
        case .lifetime: return "one-time"
        }
    }

    public var priority: Int {
        switch self {
        case .lifetime: return 3
        case .annual: return 2
        }
    }
}

/// Individual Pro capabilities used for contextual paywall messaging and gating checks.
public enum ProFeature: String, CaseIterable, Identifiable, Sendable {
    case unlimitedServers
    case customProxyHeaders
    case wallboardRotation
    case appleTV
    case liveTailLogs
    case allWidgets
    case grafanaSetup

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .unlimitedServers: return "Unlimited Grafana Servers"
        case .customProxyHeaders: return "Custom Proxy Auth Headers"
        case .wallboardRotation: return "Wallboard & Auto-Rotation"
        case .appleTV: return "Your Own Servers on Apple TV"
        case .liveTailLogs: return "Loki Live Tail"
        case .allWidgets: return "Multi-Panel & Lock Screen Widgets"
        case .grafanaSetup: return "Automatic Grafana Setup"
        }
    }

    public var summary: String {
        switch self {
        case .unlimitedServers:
            return "Switch effortlessly between Production, Staging, and Homelab with isolated Keychain tokens and unified alert monitoring."
        case .customProxyHeaders:
            return "Attach Cloudflare Access, Authelia, Authentik, or custom reverse-proxy headers stored securely in Apple Keychain."
        case .wallboardRotation:
            return "Auto-rotate favorite dashboards with keep-screen-awake on an iPad desk stand or macOS NOC monitor."
        case .appleTV:
            return "Put your own dashboards and firing alerts on an office or homelab TV, readable from across the room."
        case .liveTailLogs:
            return "Stream Loki logs live every 3 seconds alongside filters, regex search, and structured JSON inspection."
        case .allWidgets:
            return "Pin up to 6 live panels in Medium & Large widgets plus Lock Screen alert status on iPhone and iPad."
        case .grafanaSetup:
            return "Create a read-only token and set up Instant Push in Grafana with a single admin sign-in."
        }
    }

    public var systemImage: String {
        switch self {
        case .unlimitedServers: return "server.rack"
        case .customProxyHeaders: return "network.badge.shield.half.filled"
        case .wallboardRotation: return "play.rectangle.on.rectangle"
        case .appleTV: return "appletv"
        case .liveTailLogs: return "waveform.path.ecg"
        case .allWidgets: return "square.grid.2x2.fill"
        case .grafanaSetup: return "wand.and.stars"
        }
    }
}

/// Cached Pro entitlement snapshot shared across the main app and WidgetKit via Keychain Access Group.
public struct ProEntitlementStatus: Codable, Equatable, Sendable {
    public var isPro: Bool
    public var productID: String?
    public var planName: String?
    public var expirationDate: Date?
    public var updatedAt: Date
    public var isDebugOverride: Bool

    public init(
        isPro: Bool = false,
        productID: String? = nil,
        planName: String? = nil,
        expirationDate: Date? = nil,
        updatedAt: Date = Date(),
        isDebugOverride: Bool = false
    ) {
        self.isPro = isPro
        self.productID = productID
        self.planName = planName
        self.expirationDate = expirationDate
        self.updatedAt = updatedAt
        self.isDebugOverride = isDebugOverride
    }

    public static let free = ProEntitlementStatus(isPro: false)

    public var isLifetime: Bool {
        isPro && productID == ProProductID.lifetime.rawValue
    }

    public var statusSummary: String {
        if !isPro { return "Free Plan" }
        if isDebugOverride {
            if let planName { return "Girafana Pro · \(planName)" }
            return "Girafana Pro (Debug Override)"
        }
        if isLifetime { return "Girafana Pro · Lifetime" }
        if let planName { return "Girafana Pro · \(planName)" }
        return "Girafana Pro"
    }
}
