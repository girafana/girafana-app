import Foundation
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

public enum TimeRangePreset: String, CaseIterable, Identifiable, Codable, Sendable {
    case m15 = "15m"
    case h1 = "1h"
    case h6 = "6h"
    case h24 = "24h"
    case d7 = "7d"
    case d30 = "30d"

    public var id: String { rawValue }

    public var label: String { rawValue }

    public var seconds: TimeInterval {
        switch self {
        case .m15: return 15 * 60
        case .h1: return 3600
        case .h6: return 6 * 3600
        case .h24: return 24 * 3600
        case .d7: return 7 * 86_400
        case .d30: return 30 * 86_400
        }
    }

    public var intervalMs: Int {
        switch self {
        case .m15: return 15_000
        case .h1: return 30_000
        case .h6: return 120_000
        case .h24: return 600_000
        case .d7: return 3_600_000
        case .d30: return 14_400_000
        }
    }

    public var intervalString: String {
        switch self {
        case .m15: return "15s"
        case .h1: return "30s"
        case .h6: return "2m"
        case .h24: return "10m"
        case .d7: return "1h"
        case .d30: return "4h"
        }
    }

    public func bounds(now: Date = Date()) -> (from: Date, to: Date) {
        (now.addingTimeInterval(-seconds), now)
    }
}

public enum ServerBadgeColor: String, CaseIterable, Identifiable, Codable, Sendable {
    case blue
    case teal
    case purple
    case green
    case orange
    case red

    public var id: String { rawValue }

    public var label: String { rawValue.capitalized }

    public var swiftUIColor: Color {
        switch self {
        case .blue: return Color(red: 0.22, green: 0.58, blue: 0.96)
        case .teal: return Color(red: 0.15, green: 0.72, blue: 0.72)
        case .purple: return Color(red: 0.62, green: 0.44, blue: 0.94)
        case .green: return Color(red: 0.18, green: 0.74, blue: 0.45)
        case .orange: return Color(red: 0.94, green: 0.54, blue: 0.16)
        case .red: return Color(red: 0.90, green: 0.30, blue: 0.30)
        }
    }
}

public enum ServerBadgeIcon: String, CaseIterable, Identifiable, Sendable {
    case serverRack = "server.rack"
    case cloud = "cloud.fill"
    case globe = "globe"
    case house = "house.fill"
    case cpu = "cpu"
    case network = "network"
    case database = "cylinder.split.1x2.fill"
    case containers = "shippingbox.fill"
    case building = "building.2.fill"
    case flame = "flame.fill"
    case bolt = "bolt.fill"
    case shield = "shield.fill"
    case wrench = "wrench.and.screwdriver.fill"
    case flask = "flask.fill"
    case metrics = "chart.xyaxis.line"
    case telemetry = "antenna.radiowaves.left.and.right"
    case sparkles = "sparkles"

    public var id: String { rawValue }
    public var symbolName: String { rawValue }

    public var label: String {
        switch self {
        case .serverRack: return "Server"
        case .cloud: return "Cloud"
        case .globe: return "Web"
        case .house: return "Homelab"
        case .cpu: return "Compute"
        case .network: return "Network"
        case .database: return "Database"
        case .containers: return "Containers"
        case .building: return "Office"
        case .flame: return "Production"
        case .bolt: return "Edge"
        case .shield: return "Security"
        case .wrench: return "Staging"
        case .flask: return "Lab"
        case .metrics: return "Metrics"
        case .telemetry: return "Telemetry"
        case .sparkles: return "Demo"
        }
    }
}

public enum ServerAuthMethod: String, CaseIterable, Identifiable, Codable, Sendable {
    case bearerToken
    case basicAuth
    case anonymous

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .bearerToken: return "Service Account Token"
        case .basicAuth: return "Username & Password"
        case .anonymous: return "None (Anonymous)"
        }
    }

    public var shortLabel: String {
        switch self {
        case .bearerToken: return "Token"
        case .basicAuth: return "Basic Auth"
        case .anonymous: return "None"
        }
    }
}

public struct CustomHTTPHeader: Identifiable, Codable, Hashable, Sendable {
    public let id: UUID
    public var name: String
    public var value: String

    public init(id: UUID = UUID(), name: String = "", value: String = "") {
        self.id = id
        self.name = name
        self.value = value
    }

    public var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var trimmedValue: String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var isValid: Bool {
        !trimmedName.isEmpty
    }
}

public struct ServerProfile: Codable, Identifiable, Hashable, Sendable {
    public static let demoServerID = UUID(uuidString: "00000000-0000-4000-8000-00000000DE00")!

    public let id: UUID
    public var name: String
    public var baseURL: String
    public var defaultLokiUID: String?
    public var alertsEnabled: Bool
    public var color: ServerBadgeColor
    public var iconName: String?
    public var customIconData: Data?
    public var authMethod: ServerAuthMethod
    public var username: String?
    public var allowInvalidTLS: Bool
    public var isDemo: Bool

    public init(
        id: UUID = UUID(),
        name: String = "",
        baseURL: String,
        defaultLokiUID: String? = nil,
        alertsEnabled: Bool = true,
        color: ServerBadgeColor = .blue,
        iconName: String? = nil,
        customIconData: Data? = nil,
        authMethod: ServerAuthMethod = .bearerToken,
        username: String? = nil,
        allowInvalidTLS: Bool = false,
        isDemo: Bool = false
    ) {
        self.id = id
        self.name = name
        self.baseURL = baseURL
        self.defaultLokiUID = defaultLokiUID
        self.alertsEnabled = alertsEnabled
        self.color = color
        self.iconName = iconName
        self.customIconData = customIconData
        self.authMethod = authMethod
        self.username = username
        self.allowInvalidTLS = allowInvalidTLS
        self.isDemo = isDemo
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, baseURL, defaultLokiUID, alertsEnabled, color, iconName, customIconData
        case authMethod, username, allowInvalidTLS, isDemo
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        baseURL = try c.decode(String.self, forKey: .baseURL)
        defaultLokiUID = try c.decodeIfPresent(String.self, forKey: .defaultLokiUID)
        alertsEnabled = try c.decodeIfPresent(Bool.self, forKey: .alertsEnabled) ?? true
        color = try c.decodeIfPresent(ServerBadgeColor.self, forKey: .color) ?? .blue
        iconName = try c.decodeIfPresent(String.self, forKey: .iconName)
        customIconData = try c.decodeIfPresent(Data.self, forKey: .customIconData)
        authMethod = try c.decodeIfPresent(ServerAuthMethod.self, forKey: .authMethod) ?? .bearerToken
        username = try c.decodeIfPresent(String.self, forKey: .username)
        allowInvalidTLS = try c.decodeIfPresent(Bool.self, forKey: .allowInvalidTLS) ?? false
        isDemo = try c.decodeIfPresent(Bool.self, forKey: .isDemo) ?? false
    }

    public static func makeDemoProfile() -> ServerProfile {
        ServerProfile(
            id: demoServerID,
            name: "Orbit Cloud Demo",
            baseURL: "https://demo.girafana.local",
            defaultLokiUID: "loki-demo",
            alertsEnabled: true,
            color: .teal,
            authMethod: .bearerToken,
            username: nil,
            allowInvalidTLS: false,
            isDemo: true
        )
    }

    public var normalizedBaseURL: URL? {
        var trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        if !trimmed.isEmpty && !trimmed.contains("://") {
            trimmed = "https://" + trimmed
        }
        return URL(string: trimmed)
    }

    public var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        return normalizedBaseURL?.host ?? baseURL
    }

    public var hostDisplay: String {
        if isDemo { return "Offline Demo" }
        return normalizedBaseURL?.host ?? baseURL
    }

    public var legacyConfig: ServerConfig {
        ServerConfig(baseURL: baseURL, defaultLokiUID: defaultLokiUID)
    }
}

public struct ServerConfig: Codable, Sendable, Equatable {
    public var baseURL: String
    public var defaultLokiUID: String?

    public init(baseURL: String, defaultLokiUID: String? = nil) {
        self.baseURL = baseURL
        self.defaultLokiUID = defaultLokiUID
    }

    public var normalizedBaseURL: URL? {
        var trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        if !trimmed.isEmpty && !trimmed.contains("://") {
            trimmed = "https://" + trimmed
        }
        return URL(string: trimmed)
    }
}

// MARK: - Grafana REST Models

public struct DashboardSummary: Codable, Identifiable, Hashable, Sendable {
    public let uid: String
    public let title: String
    public let folderTitle: String?
    public let tags: [String]?
    public let isStarred: Bool?

    public var id: String { uid }

    public init(
        uid: String,
        title: String,
        folderTitle: String? = nil,
        tags: [String]? = nil,
        isStarred: Bool? = nil
    ) {
        self.uid = uid
        self.title = title
        self.folderTitle = folderTitle
        self.tags = tags
        self.isStarred = isStarred
    }

    public var iconName: String {
        Self.iconName(title: title, tags: tags)
    }

    public static func iconName(title: String, tags: [String]?) -> String {
        let combined = (title + " " + (tags ?? []).joined(separator: " ")).lowercased()
        if combined.contains("log") { return "text.alignleft" }
        if combined.contains("server") || combined.contains("node") || combined.contains("host") {
            return "server.rack"
        }
        return "chart.bar.xaxis"
    }
}

public struct DatasourceInfo: Codable, Identifiable, Hashable, Sendable {
    public let id: Int
    public let uid: String
    public let name: String
    public let type: String
    public let isDefault: Bool?
}

public struct DashboardEnvelope: Codable, Sendable {
    public let dashboard: DashboardDocument
}

public struct DashboardDocument: Codable, Equatable, Sendable {
    public let uid: String?
    public let title: String
    public let tags: [String]?
    public let panels: [GrafanaPanel]?
    public let templating: TemplatingSection?
}

public struct TemplatingSection: Codable, Equatable, Sendable {
    public let list: [TemplateVariable]?
}

public struct TemplateVariable: Codable, Equatable, Identifiable, Sendable {
    public let name: String
    public let label: String?
    public let type: String?
    public let query: JSONValue?
    public let includeAll: Bool?
    public let allValue: String?
    public let current: VariableCurrent?

    public var id: String { name }

    public var displayLabel: String {
        if let label, !label.isEmpty { return label }
        return name.capitalized
    }

    public var customOptions: [String] {
        guard type == "custom", let raw = query?.stringValue else { return [] }
        return raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// Extracts a Loki label name from query-type template variables (e.g. `{"label":"instance","type":1}`
    /// or `label_values(instance)`).
    public var lokiLabelName: String? {
        guard type == "query" else { return nil }
        if let obj = query?.objectValue, let lbl = obj["label"]?.stringValue, !lbl.isEmpty {
            return lbl
        }
        if let raw = query?.stringValue,
           let open = raw.range(of: "label_values("),
           let close = raw.range(of: ")", range: open.upperBound..<raw.endIndex)
        {
            let inside = raw[open.upperBound..<close.lowerBound]
            let label = inside.split(separator: ",").last.map { $0.trimmingCharacters(in: .whitespaces) }
            if let label, !label.isEmpty { return label }
        }
        return nil
    }
}

public struct VariableCurrent: Codable, Equatable, Sendable {
    public let text: JSONValue?
    public let value: JSONValue?
}

public struct DatasourceRef: Codable, Hashable, Sendable {
    public let type: String?
    public let uid: String?

    public init(type: String?, uid: String?) {
        self.type = type
        self.uid = uid
    }

    private enum CodingKeys: String, CodingKey {
        case type, uid
    }

    public init(from decoder: Decoder) throws {
        // Older Grafana dashboards encode `datasource` as a plain string (a UID, name,
        // `"-- Mixed --"`, or template variable like `"${ds}"`) rather than `{type, uid}`.
        if let single = try? decoder.singleValueContainer(),
           let raw = try? single.decode(String.self)
        {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            self.type = nil
            self.uid = trimmed.isEmpty ? nil : trimmed
            return
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.type = try container.decodeIfPresent(String.self, forKey: .type)
        self.uid = try container.decodeIfPresent(String.self, forKey: .uid)
    }
}

public struct GrafanaPanel: Codable, Equatable, Identifiable, Sendable {
    public let id: Int
    public let title: String?
    public let description: String?
    public let type: String
    public let datasource: DatasourceRef?
    public let targets: [PanelTarget]?
    public let fieldConfig: FieldConfig?
    public let options: JSONValue?
    public let gridPos: GridPos?
    public let panels: [GrafanaPanel]?

    public var displayTitle: String {
        let t = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return t.isEmpty ? "Panel \(id)" : t
    }

    public var isBarStyle: Bool {
        fieldConfig?.defaults?.custom?.drawStyle == "bars"
    }
}

public struct GridPos: Codable, Equatable, Sendable {
    public let x: Int?
    public let y: Int?
    public let w: Int?
    public let h: Int?
}

public struct PanelTarget: Codable, Equatable, Sendable {
    public let refId: String?
    public let datasource: DatasourceRef?
    public let expr: String?
    public let rawSql: String?
    public let rawQuery: Bool?
    public let format: String?
    public let legendFormat: String?
    public let instant: Bool?
    public let range: Bool?
    public let hide: Bool?
}

public struct FieldConfig: Codable, Equatable, Sendable {
    public let defaults: FieldDefaults?
}

public struct FieldDefaults: Codable, Equatable, Sendable {
    public let unit: String?
    public let decimals: Int?
    public let min: Double?
    public let max: Double?
    public let thresholds: ThresholdConfig?
    public let mappings: [ValueMapping]?
    public let custom: CustomFieldConfig?

    public init(
        unit: String? = nil,
        decimals: Int? = nil,
        min: Double? = nil,
        max: Double? = nil,
        thresholds: ThresholdConfig? = nil,
        mappings: [ValueMapping]? = nil,
        custom: CustomFieldConfig? = nil
    ) {
        self.unit = unit
        self.decimals = decimals
        self.min = min
        self.max = max
        self.thresholds = thresholds
        self.mappings = mappings
        self.custom = custom
    }
}

public struct CustomFieldConfig: Codable, Equatable, Sendable {
    public let drawStyle: String?
}

public struct ThresholdConfig: Codable, Equatable, Sendable {
    public let mode: String?
    public let steps: [ThresholdStep]?
}

public struct ThresholdStep: Codable, Equatable, Sendable {
    public let color: String?
    public let value: Double?
}

public struct ValueMapping: Codable, Equatable, Sendable {
    public let type: String?
    public let options: [String: ValueMappingOption]?
}

public struct ValueMappingOption: Codable, Equatable, Sendable {
    public let text: String?
    public let color: String?
}

// MARK: - Grafana /api/ds/query Response

public struct QueryResponse: Codable, Sendable {
    public let results: [String: QueryResult]?
}

public struct QueryResult: Codable, Sendable {
    public let error: String?
    public let frames: [DataFrame]?
}

public struct DataFrame: Codable, Sendable {
    public let schema: DataFrameSchema?
    public let data: DataFrameData?
}

public struct DataFrameSchema: Codable, Sendable {
    public let name: String?
    public let refId: String?
    public let fields: [DataFrameField]?
}

public struct DataFrameField: Codable, Sendable {
    public let name: String
    public let type: String?
    public let labels: [String: String]?
    public let config: DataFrameFieldConfig?
}

public struct DataFrameFieldConfig: Codable, Sendable {
    public let displayNameFromDS: String?
    public let displayName: String?
}

public struct DataFrameData: Codable, Sendable {
    public let values: [[JSONValue]]?
}

// MARK: - Parsed Native Render Models

public enum SemanticColor: String, Codable, Sendable {
    case accent
    case green
    case yellow
    case orange
    case red
    case blue
    case neutral

    /// Bright on dark backgrounds; darker in light mode so text in these colors reaches 4.5:1
    /// on a white card and on its own 16% tinted badge.
    public var swiftUIColor: Color {
        switch self {
        case .accent: return .accentColor
        case .green: return Self.adaptive(light: (0.07, 0.45, 0.22), dark: (0.22, 0.74, 0.42))
        case .yellow: return Self.adaptive(light: (0.52, 0.36, 0.00), dark: (0.93, 0.73, 0.18))
        case .orange: return Self.adaptive(light: (0.66, 0.29, 0.02), dark: (0.94, 0.55, 0.18))
        case .red: return Self.adaptive(light: (0.74, 0.16, 0.14), dark: (0.91, 0.30, 0.28))
        case .blue: return Self.adaptive(light: (0.08, 0.40, 0.74), dark: (0.26, 0.62, 0.95))
        case .neutral: return .secondary
        }
    }

    private static func adaptive(
        light: (CGFloat, CGFloat, CGFloat),
        dark: (CGFloat, CGFloat, CGFloat)
    ) -> Color {
        #if os(macOS)
        return Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            let c = isDark ? dark : light
            return NSColor(srgbRed: c.0, green: c.1, blue: c.2, alpha: 1)
        })
        #else
        return Color(uiColor: UIColor { traits in
            let c = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: c.0, green: c.1, blue: c.2, alpha: 1)
        })
        #endif
    }

    public static func fromGrafana(_ raw: String?) -> SemanticColor {
        guard let raw = raw?.lowercased() else { return .accent }
        if raw.contains("green") { return .green }
        if raw.contains("red") { return .red }
        if raw.contains("orange") { return .orange }
        if raw.contains("yellow") { return .yellow }
        if raw.contains("blue") { return .blue }
        return .accent
    }
}

public struct StatItem: Codable, Identifiable, Sendable, Hashable {
    public let id: String
    public let label: String
    public let formattedValue: String
    public let rawValue: Double?
    public let color: SemanticColor
    public let sparkline: [Double]

    public init(
        id: String,
        label: String,
        formattedValue: String,
        rawValue: Double?,
        color: SemanticColor,
        sparkline: [Double] = []
    ) {
        self.id = id
        self.label = label
        self.formattedValue = formattedValue
        self.rawValue = rawValue
        self.color = color
        self.sparkline = sparkline
    }
}

public struct GaugeItem: Codable, Identifiable, Sendable, Hashable {
    public let id: String
    public let label: String
    public let formattedValue: String
    public let rawValue: Double
    public let minValue: Double
    public let maxValue: Double
    public let color: SemanticColor

    public var fraction: Double {
        let span = maxValue - minValue
        guard span > 0 else { return 0 }
        return min(1, max(0, (rawValue - minValue) / span))
    }

    public init(
        id: String,
        label: String,
        formattedValue: String,
        rawValue: Double,
        minValue: Double,
        maxValue: Double,
        color: SemanticColor
    ) {
        self.id = id
        self.label = label
        self.formattedValue = formattedValue
        self.rawValue = rawValue
        self.minValue = minValue
        self.maxValue = maxValue
        self.color = color
    }
}

public struct PieSlice: Codable, Identifiable, Sendable, Hashable {
    public let id: String
    public let label: String
    public let value: Double
    public let formattedValue: String

    public init(id: String, label: String, value: Double, formattedValue: String) {
        self.id = id
        self.label = label
        self.value = value
        self.formattedValue = formattedValue
    }
}

public struct TimeSeriesPoint: Codable, Identifiable, Sendable, Hashable {
    public let id: Int
    public let date: Date
    public let value: Double

    public init(id: Int, date: Date, value: Double) {
        self.id = id
        self.date = date
        self.value = value
    }
}

public struct TimeSeriesLine: Codable, Identifiable, Sendable, Hashable {
    public let id: String
    public let name: String
    public let points: [TimeSeriesPoint]

    public init(id: String, name: String, points: [TimeSeriesPoint]) {
        self.id = id
        self.name = name
        self.points = points
    }
}

public struct LogEntry: Codable, Identifiable, Sendable, Hashable {
    public let id: String
    public let timestamp: Date
    public let line: String
    public let labels: [String: String]

    public init(id: String, timestamp: Date, line: String, labels: [String: String]) {
        self.id = id
        self.timestamp = timestamp
        self.line = line
        self.labels = labels
    }

    public var level: String {
        let raw = (labels["level"] ?? "").lowercased()
        if raw.isEmpty {
            let lower = line.lowercased()
            if lower.contains("\"level\":\"error\"") || lower.contains("error:") || lower.contains("fatal:") { return "error" }
            if lower.contains("\"level\":\"warn\"") || lower.contains("warn:") { return "warn" }
            return "info"
        }
        if ["error", "err", "fatal", "crit", "critical", "emerg", "alert", "panic"].contains(raw) { return "error" }
        if ["warn", "warning"].contains(raw) { return "warn" }
        if raw == "debug" { return "debug" }
        return "info"
    }

    /// A JSON number as written: integers exactly, and only float noise removed from decimals
    /// (96.40000000000001 shows as 96.4; 0.0000004 and 1e-9 stay as they are).
    static func displayNumber(_ n: NSNumber) -> String {
        guard CFNumberIsFloatType(n) else { return n.stringValue }
        let d = n.doubleValue
        guard d.isFinite else { return n.stringValue }
        let r = (d * 1_000_000).rounded() / 1_000_000
        guard r != 0, abs(r - d) <= abs(d) * 1e-12 else { return String(d) }
        return r == r.rounded() && abs(r) < 1e15 ? String(Int64(r)) : String(r)
    }

    /// The level as a word, for VoiceOver and the detail view ("WAR" would be read as "war").
    public var levelName: String {
        switch level {
        case "error": return "Error"
        case "warn": return "Warning"
        case "debug": return "Debug"
        default: return "Info"
        }
    }

    public var levelColor: SemanticColor {
        switch level {
        case "error": return .red
        case "warn": return .orange
        case "debug": return .neutral
        default: return .blue
        }
    }

    public var instance: String { labels["instance"] ?? labels["host"] ?? "" }
    public var unit: String { labels["unit"] ?? labels["job"] ?? "" }
    public var role: String { labels["role"] ?? "" }

    public var prettyJSON: String? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{"), let data = trimmed.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data),
              let pretty = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else {
            return nil
        }
        return String(data: pretty, encoding: .utf8)
    }

    public struct StructuredLogPair: Identifiable, Hashable, Sendable {
        public let key: String
        public let value: String
        public var id: String { "\(key)=\(value)" }
    }

    /// Extracts a clean human-readable headline + compact key/value badges for JSON structured logs.
    public var structuredSummary: (headline: String, pairs: [StructuredLogPair])? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{"),
              let data = trimmed.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let headlineKeys = ["event", "msg", "message", "error", "err"]
        var headline: String?
        var usedKey: String?
        for key in headlineKeys {
            if let s = dict[key] as? String, !s.isEmpty {
                headline = s
                usedKey = key
                break
            }
        }
        let priority = ["route", "status", "code", "kind", "fn", "line", "ms", "duration", "count", "attempt", "id"]
        let skip: Set<String> = ["level", "ts", "time", "timestamp"]
        var pairs: [StructuredLogPair] = []
        let orderedKeys = priority.filter { dict[$0] != nil }
            + dict.keys.sorted().filter { !priority.contains($0) }

        for key in orderedKeys {
            if key == usedKey || skip.contains(key) { continue }
            guard let raw = dict[key] else { continue }
            let val: String
            if let s = raw as? String {
                val = s
            } else if let n = raw as? NSNumber {
                if CFGetTypeID(n) == CFBooleanGetTypeID() {
                    val = n.boolValue ? "true" : "false"
                } else {
                    val = Self.displayNumber(n)
                }
            } else {
                continue
            }
            if val.isEmpty { continue }
            pairs.append(StructuredLogPair(key: key, value: val))
            if pairs.count >= 6 { break }
        }
        guard let headline else { return nil }
        return (headline, pairs)
    }
}

// MARK: - Alerting Models

public enum AlertSeverity: String, Codable, Sendable, Hashable {
    case critical
    case warning
    case info

    public static func from(_ raw: String?) -> AlertSeverity {
        let v = (raw ?? "").lowercased()
        if ["critical", "crit", "error", "page", "high", "p1"].contains(v) { return .critical }
        if ["warning", "warn", "medium", "p2"].contains(v) { return .warning }
        return .info
    }

    public var label: String {
        switch self {
        case .critical: return "CRITICAL"
        case .warning: return "WARNING"
        case .info: return "INFO"
        }
    }

    public var color: SemanticColor {
        switch self {
        case .critical: return .red
        case .warning: return .orange
        case .info: return .blue
        }
    }
}

public enum AlertRuleState: String, Codable, Sendable, Hashable {
    case firing
    case pending
    case nodata
    case error
    case inactive

    public static func from(_ raw: String?) -> AlertRuleState {
        switch (raw ?? "").lowercased() {
        case "firing", "alerting": return .firing
        case "pending": return .pending
        case "nodata": return .nodata
        case "error": return .error
        default: return .inactive
        }
    }

    public var label: String {
        switch self {
        case .firing: return "Firing"
        case .pending: return "Pending"
        case .nodata: return "No Data"
        case .error: return "Error"
        case .inactive: return "OK"
        }
    }

    public var color: SemanticColor {
        switch self {
        case .firing, .error: return .red
        case .pending, .nodata: return .orange
        case .inactive: return .green
        }
    }
}

public struct GrafanaActiveAlert: Identifiable, Hashable, Sendable {
    public let id: String // fingerprint
    public let name: String
    public let summary: String
    public let description: String
    public let severity: AlertSeverity
    public let state: String // active, suppressed, unprocessed
    public let source: String // "Grafana" or "Prometheus"
    public let startsAt: Date?
    public let labels: [String: String]
    public let annotations: [String: String]
    public let generatorURL: String?

    public init(
        id: String,
        name: String,
        summary: String,
        description: String,
        severity: AlertSeverity,
        state: String,
        source: String,
        startsAt: Date?,
        labels: [String: String],
        annotations: [String: String],
        generatorURL: String?
    ) {
        self.id = id
        self.name = name
        self.summary = summary
        self.description = description
        self.severity = severity
        self.state = state
        self.source = source
        self.startsAt = startsAt
        self.labels = labels
        self.annotations = annotations
        self.generatorURL = generatorURL
    }

    public var isSilenced: Bool {
        state == "suppressed"
    }
}

public struct AlertRuleItem: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let group: String
    public let source: String // "Grafana" or "Prometheus"
    public let state: AlertRuleState
    public let summary: String
    public let lastEvaluation: Date?

    public init(
        id: String,
        name: String,
        group: String,
        source: String,
        state: AlertRuleState,
        summary: String,
        lastEvaluation: Date?
    ) {
        self.id = id
        self.name = name
        self.group = group
        self.source = source
        self.state = state
        self.summary = summary
        self.lastEvaluation = lastEvaluation
    }
}

public struct AlertsSnapshot: Sendable {
    public let activeAlerts: [GrafanaActiveAlert]
    public let rules: [AlertRuleItem]
    public let fetchedAt: Date
    /// Alert sources ("Grafana", "Prometheus") whose request failed this time (timeout, network,
    /// 5xx, unreadable body). Their alerts are missing from `activeAlerts` because we couldn't ask,
    /// not because they resolved, so nobody should treat that absence as "all clear".
    public let failedSources: Set<String>

    public init(
        activeAlerts: [GrafanaActiveAlert],
        rules: [AlertRuleItem],
        fetchedAt: Date = Date(),
        failedSources: Set<String> = []
    ) {
        self.activeAlerts = activeAlerts
        self.rules = rules
        self.fetchedAt = fetchedAt
        self.failedSources = failedSources
    }

    public var isComplete: Bool { failedSources.isEmpty }

    public func markingFailed(_ source: String) -> AlertsSnapshot {
        AlertsSnapshot(
            activeAlerts: activeAlerts,
            rules: rules,
            fetchedAt: fetchedAt,
            failedSources: failedSources.union([source])
        )
    }

    /// Fills in the alerts of sources that failed this time with what `previous` saw from them,
    /// so one failed request doesn't make firing alerts blink out of the list.
    public func carryingForward(from previous: AlertsSnapshot?) -> AlertsSnapshot {
        guard !isComplete, let previous else { return self }
        let present = Set(activeAlerts.map(\.id))
        let carried = previous.activeAlerts.filter {
            failedSources.contains($0.source) && !present.contains($0.id)
        }
        let presentRules = Set(rules.map(\.id))
        let carriedRules = previous.rules.filter {
            failedSources.contains($0.source) && !presentRules.contains($0.id)
        }
        guard !carried.isEmpty || !carriedRules.isEmpty else { return self }
        return AlertsSnapshot(
            activeAlerts: activeAlerts + carried,
            rules: rules + carriedRules,
            fetchedAt: fetchedAt,
            failedSources: failedSources
        )
    }

    public var firingCount: Int {
        activeAlerts.filter { !$0.isSilenced }.count
    }
}

public struct NotificationPreferences: Codable, Sendable, Equatable {
    public var enabled: Bool
    public var notifyOnResolved: Bool
    public var lastCheckedAt: Date?
    public var seenFiringIDs: [String]

    public init(
        enabled: Bool = false,
        notifyOnResolved: Bool = true,
        lastCheckedAt: Date? = nil,
        seenFiringIDs: [String] = []
    ) {
        self.enabled = enabled
        self.notifyOnResolved = notifyOnResolved
        self.lastCheckedAt = lastCheckedAt
        self.seenFiringIDs = seenFiringIDs
    }

    public static func serverIDString(fromFiringKey key: String) -> String? {
        guard let range = key.range(of: "::") else { return nil }
        return String(key[..<range.lowerBound])
    }

    @discardableResult
    public mutating func pruneSeenFiringIDs(keepingServerIDs allowedServerIDs: Set<String>) -> Bool {
        let filtered = seenFiringIDs.filter { key in
            guard let serverID = Self.serverIDString(fromFiringKey: key) else { return false }
            return allowedServerIDs.contains(serverID)
        }
        guard filtered.count != seenFiringIDs.count else { return false }
        seenFiringIDs = filtered
        return true
    }
}

// MARK: - Push Relay

/// This install's registration with the push relay.
public struct PushRelayDevice: Codable, Sendable, Equatable {
    public var relayURL: String
    public var deviceID: String
    public var secret: String

    public init(relayURL: String, deviceID: String, secret: String) {
        self.relayURL = relayURL
        self.deviceID = deviceID
        self.secret = secret
    }
}

/// A server's webhook on the push relay, shared by all the user's devices through iCloud Keychain.
public struct PushRelayWebhook: Codable, Sendable, Equatable {
    /// The URL Alertmanager or Grafana posts to. It can send alerts but not receive them.
    public var url: String
    /// Lets another device of the user listen to the webhook.
    public var joinToken: String
    public var hookID: String
    /// The key (gfk_…) a relay the user runs seals alerts with. Only the user's devices and that
    /// relay have it; relay.girafana.app passes sealed alerts on without being able to read them.
    public var sealKey: String?
    /// True once the user's own relay has sent alerts to this webhook, so it takes only sealed
    /// ones. Sent along when the webhook is restored, so it stays that way.
    public var sealed: Bool?
    /// The user chose their own relay for this server. Synced with the webhook, so every device
    /// shows that setup, and sent along when the webhook is restored, so a relay that lost its
    /// data never opens the webhook to direct alerts again.
    public var ownRelay: Bool?
    /// The relay lost this webhook and couldn't restore it. Instant Push is off for the server
    /// until the user turns it on again; the record stays so every device can say why, and so the
    /// new webhook keeps the seal key (and with it the credentials Alertmanager or Grafana has).
    public var lost: Bool?
    /// Set only for a message channel: a webhook of its own, not tied to a Grafana server, that
    /// scripts and services post plain messages to (see `MessageChannel`). Synced with the
    /// webhook, so every device lists the channel under the same name.
    public var channelName: String?

    public init(
        url: String,
        joinToken: String,
        hookID: String,
        sealKey: String? = nil,
        sealed: Bool? = nil,
        ownRelay: Bool? = nil,
        lost: Bool? = nil,
        channelName: String? = nil
    ) {
        self.url = url
        self.joinToken = joinToken
        self.hookID = hookID
        self.sealKey = sealKey
        self.sealed = sealed
        self.ownRelay = ownRelay
        self.lost = lost
        self.channelName = channelName
    }

    /// The webhook token (gfr_…), the last part of the URL. A relay the user runs posts with it.
    public var token: String? {
        URL(string: url)?.lastPathComponent
    }

    /// Whether a restored webhook should take only sealed alerts.
    public var sealedOnly: Bool {
        sealed == true || ownRelay == true
    }
}

/// A webhook on the push relay that isn't tied to a Grafana server. Scripts and services post
/// plain messages to it, the way they would to an ntfy topic. It is a `PushRelayWebhook` with a
/// `channelName`, keyed by the channel's own id, so it syncs through iCloud Keychain like a
/// server's webhook.
public struct MessageChannel: Identifiable, Sendable, Equatable {
    public let id: UUID
    public var webhook: PushRelayWebhook

    public init(id: UUID, webhook: PushRelayWebhook) {
        self.id = id
        self.webhook = webhook
    }

    public var name: String { webhook.channelName ?? "" }
}

/// A relay push the notification extension showed on this device. The background alert check
/// reads these, so it doesn't announce an alert again after the user cleared the notification.
public struct RelayShownPush: Codable, Sendable, Equatable {
    /// The app's id for the server (`ServerProfile.id`).
    public var serverID: String
    /// "firing" or "resolved".
    public var status: String
    public var names: [String]
    public var date: Date

    public init(serverID: String, status: String, names: [String], date: Date) {
        self.serverID = serverID
        self.status = status
        self.names = names
        self.date = date
    }
}

/// Push relay settings and status for this device.
public struct PushRelayState: Codable, Sendable, Equatable {
    /// The APNs token the relay last accepted for this device.
    public var lastSentToken: String?
    /// Servers whose webhook has received at least one alert, so settings can show that
    /// Alertmanager or Grafana is set up.
    public var deliveringServerIDs: [UUID]
    /// Whether this device asks for Critical Alerts on paging severities.
    public var criticalAlerts: Bool

    public init(lastSentToken: String? = nil, deliveringServerIDs: [UUID] = [], criticalAlerts: Bool = false) {
        self.lastSentToken = lastSentToken
        self.deliveringServerIDs = deliveringServerIDs
        self.criticalAlerts = criticalAlerts
    }
}

// MARK: - Automatic Dashboard Rotation

public enum RotationInterval: Int, CaseIterable, Identifiable, Codable, Sendable {
    case s15 = 15
    case s30 = 30
    case s60 = 60
    case m2 = 120
    case m5 = 300

    public var id: Int { rawValue }

    public var label: String {
        switch self {
        case .s15: return "15s"
        case .s30: return "30s"
        case .s60: return "1m"
        case .m2: return "2m"
        case .m5: return "5m"
        }
    }

    public var longLabel: String {
        switch self {
        case .s15: return "Every 15 seconds"
        case .s30: return "Every 30 seconds"
        case .s60: return "Every 1 minute"
        case .m2: return "Every 2 minutes"
        case .m5: return "Every 5 minutes"
        }
    }
}

public enum RotationScope: String, CaseIterable, Identifiable, Codable, Sendable {
    case all = "All Dashboards"
    case favorites = "Favorites Only"

    public var id: String { rawValue }
}

/// What a rotating wallboard on Apple TV does with a dashboard taller than the screen. Nobody
/// holds the remote there, so without it the panels below the screen are never seen.
public enum WallboardScroll: String, CaseIterable, Identifiable, Codable, Sendable {
    /// Moves down slowly the whole time the dashboard is up.
    case smooth
    /// Stands still to be read, then moves down most of a screen at a time.
    case steps
    /// Shows the top only.
    case off

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .smooth: return "Scroll Continuously"
        case .steps: return "Scroll in Steps"
        case .off: return "Don’t Scroll"
        }
    }
}

/// When a rotating wallboard moves a tall dashboard: a schedule worked out from the time its
/// turn has left, so that the end is on screen, and stands still for a moment, before the
/// wallboard switches. Nothing in it runs past the end of the turn.
public enum WallboardScrollTiming {
    /// How long the top and the end stand still, when the turn has room for it.
    public static let hold: Double = 4
    /// How long a move between two stops takes.
    public static let moveSeconds: Double = 1
    /// A stop shorter than this can't be read, so a short turn makes fewer, longer moves instead.
    public static let shortestDwell: Double = 2
    /// Continuous scrolling is a chain of straight moves about this long.
    public static let segment: Double = 1
    /// A move shorter than this isn't worth animating: it jumps.
    public static let shortestMove: Double = 0.15

    /// How long the top, and later the end, stands still in a turn of `turn` seconds.
    public static func hold(turn: Double) -> Double {
        min(hold, max(0, turn) / 5)
    }

    /// One move of the schedule.
    public struct Move: Equatable, Sendable {
        /// When it starts, in seconds after the schedule was made.
        public var start: Double
        /// How long it takes. Zero is a jump.
        public var seconds: Double
        /// Where it ends, as an offset from the top.
        public var to: Double

        public init(start: Double, seconds: Double, to: Double) {
            self.start = start
            self.seconds = seconds
            self.to = to
        }

        public var end: Double { start + seconds }
    }

    /// The moves that take a dashboard from `from` down to `to` in what's left of its turn.
    /// The time for the end to stand still comes off first, then `topHold` at the start (a
    /// fresh turn, still at the top); the moves share what's between. Stepping makes stops of
    /// most of a screen, as many as fit with time to read each; otherwise it's one steady
    /// glide. With no room left for either, one short move goes straight to the end.
    public static func schedule(
        stepping: Bool,
        timeLeft: Double,
        turn: Double,
        topHold: Double = 0,
        from: Double,
        to: Double,
        viewport: Double
    ) -> [Move] {
        let distance = to - from
        guard timeLeft > 0, distance > 1 else { return [] }
        let endHold = hold(turn: turn)
        let begin = min(max(0, topHold), max(0, timeLeft - endHold))
        let window = timeLeft - endHold - begin
        guard window >= 2 * shortestMove else {
            return [Move(start: 0, seconds: clipped(moveSeconds, timeLeft: timeLeft), to: to)]
        }

        if stepping {
            let preferred = max(1, Int((distance / max(200, viewport * 0.8)).rounded(.up)))
            // A tenth of a stop's grace: a schedule made a moment into the turn keeps the
            // stops a whole turn has room for.
            let fitting = max(1, Int(window / (shortestDwell + moveSeconds) + 0.1))
            let count = min(preferred, fitting)
            let each = window / Double(count)
            let move = min(moveSeconds, each)
            return (1...count).map { index in
                Move(
                    start: begin + Double(index) * each - move,
                    seconds: move,
                    to: from + distance * Double(index) / Double(count)
                )
            }
        }

        let count = max(1, Int((window / segment).rounded(.up)))
        let each = window / Double(count)
        return (1...count).map { index in
            Move(
                start: begin + Double(index - 1) * each,
                seconds: each,
                to: from + distance * Double(index) / Double(count)
            )
        }
    }

    /// A move's length when it starts with `timeLeft` in the turn: never past the turn's end,
    /// and zero (a jump) when that leaves too little to animate.
    public static func clipped(_ seconds: Double, timeLeft: Double) -> Double {
        let fits = min(seconds, max(0, timeLeft))
        return fits < shortestMove ? 0 : fits
    }
}

public struct RotationPreferences: Codable, Sendable, Equatable {
    public var interval: RotationInterval
    public var scope: RotationScope
    public var keepScreenAwake: Bool
    public var scroll: WallboardScroll

    public init(
        interval: RotationInterval = .s30,
        scope: RotationScope = .all,
        keepScreenAwake: Bool = true,
        scroll: WallboardScroll = .smooth
    ) {
        self.interval = interval
        self.scope = scope
        self.keepScreenAwake = keepScreenAwake
        self.scroll = scroll
    }

    /// Preferences saved before a setting existed, or by a newer version with a value this one
    /// doesn't know, still load: what's missing or unknown takes its default.
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = RotationPreferences()
        interval = (try? values.decode(RotationInterval.self, forKey: .interval)) ?? defaults.interval
        scope = (try? values.decode(RotationScope.self, forKey: .scope)) ?? defaults.scope
        keepScreenAwake = (try? values.decode(Bool.self, forKey: .keepScreenAwake)) ?? defaults.keepScreenAwake
        scroll = (try? values.decode(WallboardScroll.self, forKey: .scroll)) ?? defaults.scroll
    }
}

// MARK: - Display & Layout Preferences

public enum DisplayScale: String, CaseIterable, Identifiable, Codable, Sendable {
    case compact = "Compact"
    case standard = "Standard"
    case large = "Large"
    case wallboard = "Wallboard"

    public var id: String { rawValue }

    public var multiplier: CGFloat {
        switch self {
        case .compact: return 0.90
        case .standard: return 1.0
        case .large: return 1.18
        case .wallboard: return 1.38
        }
    }
}

public enum DashboardDensity: String, CaseIterable, Identifiable, Codable, Sendable {
    case compact = "Compact"
    case comfortable = "Comfortable"
    case spacious = "Spacious"

    public var id: String { rawValue }
}

public enum ColumnOverride: String, CaseIterable, Identifiable, Codable, Sendable {
    case auto = "Auto"
    case one = "1 Column"
    case two = "2 Columns"
    case three = "3 Columns"
    case four = "4 Columns"

    public var id: String { rawValue }

    public var fixedCount: Int? {
        switch self {
        case .auto: return nil
        case .one: return 1
        case .two: return 2
        case .three: return 3
        case .four: return 4
        }
    }
}

public enum AppearanceMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case system = "System"
    case light = "Light"
    case dark = "Dark"

    public var id: String { rawValue }

    public var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

public struct DisplayPreferences: Codable, Sendable, Equatable {
    public var scale: DisplayScale
    public var density: DashboardDensity
    public var columns: ColumnOverride
    public var appearance: AppearanceMode
    public var showStatSparklines: Bool

    public init(
        scale: DisplayScale = .standard,
        density: DashboardDensity = .comfortable,
        columns: ColumnOverride = .auto,
        appearance: AppearanceMode = .system,
        showStatSparklines: Bool = true
    ) {
        self.scale = scale
        self.density = density
        self.columns = columns
        self.appearance = appearance
        self.showStatSparklines = showStatSparklines
    }
}

/// Resolved typography and spacing metrics adapted to screen class (iPhone vs iPad/macOS) and user preferences.
public struct DisplayMetrics: Equatable, Sendable {
    public let isWide: Bool
    public let prefs: DisplayPreferences
    /// The system text size (Dynamic Type) relative to the default, on top of the app's own
    /// Text Size setting. Only text scales with it; chart heights and spacing don't.
    public let textScale: CGFloat

    public init(isWide: Bool, prefs: DisplayPreferences, dynamicTypeSize: DynamicTypeSize = .large) {
        self.isWide = isWide
        self.prefs = prefs
        self.textScale = Self.textScale(for: dynamicTypeSize)
    }

    /// Body text size at each Dynamic Type step divided by the default (17 pt), capped so a
    /// dashboard stays usable at the accessibility sizes.
    public static func textScale(for size: DynamicTypeSize) -> CGFloat {
        let body: CGFloat = switch size {
        case .xSmall: 14
        case .small: 15
        case .medium: 16
        case .large: 17
        case .xLarge: 19
        case .xxLarge: 21
        case .xxxLarge: 23
        case .accessibility1: 28
        case .accessibility2: 33
        case .accessibility3: 40
        case .accessibility4: 47
        case .accessibility5: 53
        @unknown default: 17
        }
        return min(2.2, body / 17)
    }

    /// A TV is a wider screen seen from across the room, so everything starts larger there.
    private static var platformFactor: CGFloat {
        #if os(tvOS)
        1.5
        #else
        1.0
        #endif
    }

    private var factor: CGFloat {
        (isWide ? 1.14 : 1.0) * prefs.scale.multiplier * Self.platformFactor * textScale
    }

    public var sectionHeaderSize: CGFloat { round(17 * factor) }
    public var cardTitleSize: CGFloat { round(13.5 * factor) }
    public var statTitleSize: CGFloat { round(12.5 * factor) }
    public var statValueSize: CGFloat { round((isWide ? 28 : 24) * prefs.scale.multiplier * Self.platformFactor * textScale) }
    public var multiStatRowSize: CGFloat { round(13.5 * factor) }
    public var chartLegendSize: CGFloat { round(11.5 * factor) }
    public var chartAxisSize: CGFloat { round(10.5 * factor) }
    public var tableHeaderSize: CGFloat { round(11.5 * factor) }
    public var tableCellSize: CGFloat { round(12.5 * factor) }
    public var logFontSize: CGFloat { round(12 * factor) }
    public var badgeFontSize: CGFloat { round(11 * factor) }

    public var chartHeight: CGFloat {
        let base: CGFloat = isWide ? 215 : 160
        let densityDelta: CGFloat = switch prefs.density {
        case .compact: -32
        case .comfortable: 0
        case .spacious: 44
        }
        let scaleBoost: CGFloat = prefs.scale == .wallboard ? 40 : (prefs.scale == .large ? 20 : 0)
        return max(130, base + densityDelta + scaleBoost) * Self.platformFactor
    }

    /// The Comfortable density is the design tokens' card padding; Compact and Spacious step
    /// one notch of the spacing scale either way.
    public var cardPadding: CGFloat {
        let base: CGFloat = isWide ? GirafanaSpacing.cardPadding : GirafanaSpacing.cardPaddingCompact
        let padding: CGFloat = switch prefs.density {
        case .compact: base - GirafanaSpacing.xxs
        case .comfortable: base
        case .spacious: base + GirafanaSpacing.xxs
        }
        return padding * Self.platformFactor
    }

    /// The gap between panels: the tokens' card gap at Comfortable density.
    public var gridSpacing: CGFloat {
        let base: CGFloat = GirafanaSpacing.cardGap
        let spacing: CGFloat = switch prefs.density {
        case .compact: GirafanaSpacing.s
        case .comfortable: base
        case .spacious: GirafanaSpacing.l
        }
        return spacing * Self.platformFactor
    }

    public var horizontalInset: CGFloat {
        #if os(tvOS)
        // The TV's safe area is the margin already, and what's above the panels lines up with it.
        0
        #else
        GirafanaSpacing.page(isWide: isWide)
        #endif
    }

    public var gaugeDiameter: CGFloat {
        let base: CGFloat = isWide ? 124 : 96
        return round(base * min(1.3, max(0.88, prefs.scale.multiplier)) * Self.platformFactor)
    }
}

public enum PanelRenderData: Codable, Equatable, Sendable {
    case stat([StatItem])
    case gauge([GaugeItem])
    case barGauge([GaugeItem])
    case pieChart([PieSlice])
    case timeSeries([TimeSeriesLine], barStyle: Bool, unit: String?, decimals: Int?)
    case table(columns: [String], rows: [[String]])
    case logs([LogEntry])
    case empty
    case error(String)
}

// MARK: - Widget Pinning

public struct PinnedPanelConfig: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let serverID: UUID?
    public let serverName: String?
    public let dashboardUID: String
    public let dashboardTitle: String
    public let panelID: Int
    public let panelTitle: String
    public let timeRange: TimeRangePreset

    public static func makeID(serverID: UUID?, dashboardUID: String, panelID: Int) -> String {
        if let serverID {
            return "\(serverID.uuidString):\(dashboardUID):\(panelID)"
        }
        return "\(dashboardUID):\(panelID)"
    }

    public init(
        serverID: UUID? = nil,
        serverName: String? = nil,
        dashboardUID: String,
        dashboardTitle: String,
        panelID: Int,
        panelTitle: String,
        timeRange: TimeRangePreset = .h6
    ) {
        self.id = Self.makeID(serverID: serverID, dashboardUID: dashboardUID, panelID: panelID)
        self.serverID = serverID
        self.serverName = serverName
        self.dashboardUID = dashboardUID
        self.dashboardTitle = dashboardTitle
        self.panelID = panelID
        self.panelTitle = panelTitle
        self.timeRange = timeRange
    }

    public func matches(serverID targetServerID: UUID?, dashboardUID: String, panelID: Int, fallbackServerID: UUID?) -> Bool {
        guard self.dashboardUID == dashboardUID, self.panelID == panelID else { return false }
        let effectiveSelf = self.serverID ?? fallbackServerID
        let effectiveTarget = targetServerID ?? fallbackServerID
        return effectiveSelf == effectiveTarget
    }
}

// MARK: - Sidebar Dashboard Pinning

public struct PinnedDashboardConfig: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let serverID: UUID?
    public let serverName: String?
    public let dashboardUID: String
    public let dashboardTitle: String
    public let tags: [String]?

    public static func makeID(serverID: UUID?, dashboardUID: String) -> String {
        if let serverID {
            return "\(serverID.uuidString):\(dashboardUID)"
        }
        return dashboardUID
    }

    public init(
        serverID: UUID? = nil,
        serverName: String? = nil,
        dashboardUID: String,
        dashboardTitle: String,
        tags: [String]? = nil
    ) {
        self.id = Self.makeID(serverID: serverID, dashboardUID: dashboardUID)
        self.serverID = serverID
        self.serverName = serverName
        self.dashboardUID = dashboardUID
        self.dashboardTitle = dashboardTitle
        self.tags = tags
    }

    public func matches(serverID targetServerID: UUID?, dashboardUID: String, fallbackServerID: UUID?) -> Bool {
        guard self.dashboardUID == dashboardUID else { return false }
        let effectiveSelf = self.serverID ?? fallbackServerID
        let effectiveTarget = targetServerID ?? fallbackServerID
        return effectiveSelf == effectiveTarget
    }

    public var summary: DashboardSummary {
        DashboardSummary(
            uid: dashboardUID,
            title: dashboardTitle,
            folderTitle: nil,
            tags: tags,
            isStarred: nil
        )
    }

    public var iconName: String {
        DashboardSummary.iconName(title: dashboardTitle, tags: tags)
    }
}

// MARK: - Local Layout Persistence

public enum TableSortDirection: String, Codable, Sendable, Equatable {
    case ascending
    case descending
}

public struct TableSortState: Codable, Sendable, Equatable {
    public var columnName: String
    public var direction: TableSortDirection

    public init(columnName: String, direction: TableSortDirection) {
        self.columnName = columnName
        self.direction = direction
    }
}

public struct TablePanelLayout: Codable, Sendable, Equatable {
    public static let minColumnWidth: Double = 56
    public static let maxColumnWidth: Double = 640
    public static let defaultRowLimit: Int = 15

    /// Custom column widths keyed by column header name.
    public var columnWidths: [String: Double]
    /// Local sort state for this table panel.
    public var sort: TableSortState?
    /// Whether long cell values wrap onto multiple lines instead of truncating.
    public var wrapText: Bool
    /// Max visible rows (`nil` = default 15, `0` = show all rows, positive int = custom limit).
    public var rowLimit: Int?

    public init(
        columnWidths: [String: Double] = [:],
        sort: TableSortState? = nil,
        wrapText: Bool = false,
        rowLimit: Int? = nil
    ) {
        self.columnWidths = columnWidths
        self.sort = sort
        self.wrapText = wrapText
        self.rowLimit = rowLimit
    }

    private enum CodingKeys: String, CodingKey {
        case columnWidths, sort, wrapText, rowLimit
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        columnWidths = try c.decodeIfPresent([String: Double].self, forKey: .columnWidths) ?? [:]
        sort = try c.decodeIfPresent(TableSortState.self, forKey: .sort)
        wrapText = try c.decodeIfPresent(Bool.self, forKey: .wrapText) ?? false
        rowLimit = try c.decodeIfPresent(Int.self, forKey: .rowLimit)
    }

    public var isDefault: Bool {
        columnWidths.isEmpty && sort == nil && !wrapText && rowLimit == nil
    }

    public static func clampColumnWidth(_ width: Double) -> Double {
        min(maxColumnWidth, max(minColumnWidth, width.rounded()))
    }
}

public struct DashboardLayoutState: Codable, Sendable, Equatable {
    public static let minPanelHeight: Double = 120
    public static let maxPanelHeight: Double = 520

    /// Collapsed Grafana row section titles.
    public var collapsedSections: Set<String>
    /// Last selected time range preset for this dashboard.
    public var timeRange: TimeRangePreset?
    /// Panel IDs explicitly expanded to full width in multi-column layouts.
    public var fullWidthPanelIDs: Set<Int>
    /// Per-panel custom chart heights in points (panelID -> height).
    public var panelHeights: [Int: Double]
    /// Per-table-panel local layouts (panelID -> layout).
    public var tableLayouts: [Int: TablePanelLayout]

    public init(
        collapsedSections: Set<String> = [],
        timeRange: TimeRangePreset? = nil,
        fullWidthPanelIDs: Set<Int> = [],
        panelHeights: [Int: Double] = [:],
        tableLayouts: [Int: TablePanelLayout] = [:]
    ) {
        self.collapsedSections = collapsedSections
        self.timeRange = timeRange
        self.fullWidthPanelIDs = fullWidthPanelIDs
        self.panelHeights = panelHeights
        self.tableLayouts = tableLayouts
    }

    private enum CodingKeys: String, CodingKey {
        case collapsedSections, timeRange, fullWidthPanelIDs, panelHeights, tableLayouts
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        collapsedSections = try c.decodeIfPresent(Set<String>.self, forKey: .collapsedSections) ?? []
        timeRange = try c.decodeIfPresent(TimeRangePreset.self, forKey: .timeRange)
        fullWidthPanelIDs = try c.decodeIfPresent(Set<Int>.self, forKey: .fullWidthPanelIDs) ?? []
        panelHeights = try c.decodeIfPresent([Int: Double].self, forKey: .panelHeights) ?? [:]
        tableLayouts = try c.decodeIfPresent([Int: TablePanelLayout].self, forKey: .tableLayouts) ?? [:]
    }

    public var isDefault: Bool {
        collapsedSections.isEmpty
            && timeRange == nil
            && fullWidthPanelIDs.isEmpty
            && panelHeights.isEmpty
            && tableLayouts.values.allSatisfy(\.isDefault)
    }

    public var hasVisualCustomizations: Bool {
        !collapsedSections.isEmpty
            || !fullWidthPanelIDs.isEmpty
            || !panelHeights.isEmpty
            || tableLayouts.values.contains { !$0.isDefault }
    }

    public static func clampPanelHeight(_ height: Double) -> Double {
        min(maxPanelHeight, max(minPanelHeight, height.rounded()))
    }
}

public struct LocalLayoutPreferences: Codable, Sendable, Equatable {
    public static let defaultDashboardSidebarWidth: Double = 280
    public static let dashboardSidebarWidthRange: ClosedRange<Double> = 200...460

    public static let defaultLogsInspectorWidth: Double = 340
    public static let logsInspectorWidthRange: ClosedRange<Double> = 260...560

    /// Saved macOS dashboard sidebar width.
    public var dashboardSidebarWidth: Double?
    /// Saved wide-layout Logs inline inspector pane width.
    public var logsInspectorWidth: Double?
    /// Whether Logs Explorer live tail was last enabled by the user.
    public var logsLiveTailEnabled: Bool
    /// Last opened dashboard UID per server ID string.
    public var lastDashboardUIDByServer: [String: String]
    /// Per-dashboard layout overrides keyed by `makeDashboardKey(serverID:dashboardUID:)`.
    public var dashboards: [String: DashboardLayoutState]

    public init(
        dashboardSidebarWidth: Double? = nil,
        logsInspectorWidth: Double? = nil,
        logsLiveTailEnabled: Bool = false,
        lastDashboardUIDByServer: [String: String] = [:],
        dashboards: [String: DashboardLayoutState] = [:]
    ) {
        self.dashboardSidebarWidth = dashboardSidebarWidth
        self.logsInspectorWidth = logsInspectorWidth
        self.logsLiveTailEnabled = logsLiveTailEnabled
        self.lastDashboardUIDByServer = lastDashboardUIDByServer
        self.dashboards = dashboards
    }

    private enum CodingKeys: String, CodingKey {
        case dashboardSidebarWidth, logsInspectorWidth, logsLiveTailEnabled, lastDashboardUIDByServer, dashboards
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        dashboardSidebarWidth = try c.decodeIfPresent(Double.self, forKey: .dashboardSidebarWidth)
        logsInspectorWidth = try c.decodeIfPresent(Double.self, forKey: .logsInspectorWidth)
        logsLiveTailEnabled = try c.decodeIfPresent(Bool.self, forKey: .logsLiveTailEnabled) ?? false
        lastDashboardUIDByServer = try c.decodeIfPresent([String: String].self, forKey: .lastDashboardUIDByServer) ?? [:]
        dashboards = try c.decodeIfPresent([String: DashboardLayoutState].self, forKey: .dashboards) ?? [:]
    }

    public static func makeDashboardKey(serverID: UUID?, dashboardUID: String) -> String {
        "\(serverID?.uuidString ?? "default"):\(dashboardUID)"
    }

    public var hasVisualCustomizations: Bool {
        dashboardSidebarWidth != nil
            || logsInspectorWidth != nil
            || dashboards.values.contains(where: \.hasVisualCustomizations)
    }

    public static func clampSidebarWidth(_ width: Double) -> Double {
        min(dashboardSidebarWidthRange.upperBound, max(dashboardSidebarWidthRange.lowerBound, width.rounded()))
    }

    public static func clampLogsInspectorWidth(_ width: Double) -> Double {
        min(logsInspectorWidthRange.upperBound, max(logsInspectorWidthRange.lowerBound, width.rounded()))
    }
}

// MARK: - Table Column Sizing & Smart Sorting Helpers

public enum TableLayoutHelper {
    public static func isStatusBadge(_ text: String) -> Bool {
        switch text.lowercased() {
        case "healthy", "ok", "up", "ready", "primary",
             "degraded", "warning", "warn", "pending",
             "error", "critical", "down", "failed", "fout":
            return true
        default:
            return false
        }
    }

    /// Detects columns whose non-empty sample cells are numeric (including comma-formatted integers like `1,240`).
    public static func detectNumericColumns(columnCount: Int, rows: [[String]]) -> [Bool] {
        (0..<columnCount).map { col in
            let samples = rows.prefix(12)
                .compactMap { col < $0.count ? $0[col].trimmingCharacters(in: .whitespacesAndNewlines) : nil }
                .filter { !$0.isEmpty && $0 != "—" && $0 != "-" }
            guard !samples.isEmpty else { return false }
            return samples.allSatisfy { raw in
                let stripped = raw.replacingOccurrences(of: ",", with: "")
                return Double(stripped) != nil
            }
        }
    }

    /// Formats large whole numbers while leaving pre-formatted strings untouched.
    public static func formatCell(_ raw: String, isNumeric: Bool) -> String {
        guard isNumeric, let d = Double(raw), d.rounded() == d, abs(d) >= 1000 else {
            return raw
        }
        return UnitFormatter.format(value: d, unit: "short").text
    }

    /// Estimates a natural content-fit width in points for a column from its header and visible cell values.
    public static func contentFitWidth(
        header: String,
        cells: [String],
        isNumeric: Bool,
        headerFontSize: CGFloat,
        cellFontSize: CGFloat,
        badgeFontSize: CGFloat,
        maxWidth: CGFloat = 560
    ) -> CGFloat {
        // Account for cell horizontal padding (18pt) + header sort indicator / resize grip breathing room.
        let headerGlyphWidth = headerFontSize * 0.62
        let headerEstimate = CGFloat(header.count) * headerGlyphWidth + 36

        var maxCellEstimate: CGFloat = 0
        for raw in cells.prefix(60) {
            let text = formatCell(raw, isNumeric: isNumeric)
            let estimate: CGFloat
            if isStatusBadge(text) {
                estimate = CGFloat(text.count) * (badgeFontSize * 0.63) + 36
            } else {
                // Monospaced digits and paths average ~0.58-0.62 em per character.
                let charWidth = cellFontSize * 0.60
                estimate = CGFloat(text.count) * charWidth + 24
            }
            if estimate > maxCellEstimate {
                maxCellEstimate = estimate
            }
        }

        let desired = max(headerEstimate, maxCellEstimate)
        return min(maxWidth, max(CGFloat(TablePanelLayout.minColumnWidth), desired.rounded(.up)))
    }

    /// Resolves final column widths combining saved per-column widths, smart auto-fit estimates,
    /// and proportional fill so tables fit cleanly into `availableWidth` without awkward truncation.
    public static func resolveColumnWidths(
        columns: [String],
        rows: [[String]],
        numericFlags: [Bool],
        savedWidths: [String: Double],
        availableWidth: CGFloat,
        isWide: Bool,
        headerFontSize: CGFloat,
        cellFontSize: CGFloat,
        badgeFontSize: CGFloat
    ) -> [CGFloat] {
        guard !columns.isEmpty else { return [] }
        let autoCap: CGFloat = isWide ? 360 : 230

        var widths: [CGFloat] = []
        var isExplicit: [Bool] = []
        var isBadgeCol: [Bool] = []

        for (idx, col) in columns.enumerated() {
            let isNum = idx < numericFlags.count && numericFlags[idx]
            let colCells = rows.prefix(60).compactMap { idx < $0.count ? $0[idx] : nil }
            let badgeOnly = !colCells.isEmpty && colCells.allSatisfy { isStatusBadge($0) }
            isBadgeCol.append(badgeOnly)

            if let saved = savedWidths[col] {
                widths.append(CGFloat(TablePanelLayout.clampColumnWidth(saved)))
                isExplicit.append(true)
            } else {
                let fit = contentFitWidth(
                    header: col,
                    cells: colCells,
                    isNumeric: isNum,
                    headerFontSize: headerFontSize,
                    cellFontSize: cellFontSize,
                    badgeFontSize: badgeFontSize,
                    maxWidth: autoCap
                )
                widths.append(fit)
                isExplicit.append(false)
            }
        }

        // Only stretch to fill availableWidth when the user hasn't pinned every column and there is surplus room.
        let total = widths.reduce(0, +)
        if availableWidth > 0 && total < availableWidth {
            let surplus = availableWidth - total
            // Prefer distributing extra width across non-explicit, non-badge columns first.
            var expandableIndices = widths.indices.filter { !isExplicit[$0] && !isBadgeCol[$0] }
            if expandableIndices.isEmpty {
                expandableIndices = widths.indices.filter { !isExplicit[$0] }
            }
            if !expandableIndices.isEmpty {
                let weightSum = expandableIndices.reduce(CGFloat(0)) { $0 + widths[$1] }
                if weightSum > 0 {
                    var distributed: CGFloat = 0
                    for (pos, idx) in expandableIndices.enumerated() {
                        if pos == expandableIndices.count - 1 {
                            widths[idx] += max(0, (surplus - distributed).rounded(.down))
                        } else {
                            let share = (surplus * (widths[idx] / weightSum)).rounded(.down)
                            widths[idx] += share
                            distributed += share
                        }
                    }
                }
            }
        }

        return widths
    }

    /// Parses numeric or unit-suffixed cell values (e.g. `"34 ms"`, `"1.5 s"`, `"1,240"`, `"99.98%"`, `"2.5 MB"`)
    /// into a normalized comparable Double when possible.
    public static func sortableNumericValue(for raw: String) -> Double? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "-", trimmed != "—" else { return nil }

        let cleaned = trimmed.replacingOccurrences(of: ",", with: "")
        if let direct = Double(cleaned) {
            return direct
        }

        // Split leading numeric token and trailing unit/suffix
        var idx = cleaned.startIndex
        var hasDigit = false
        while idx < cleaned.endIndex {
            let ch = cleaned[idx]
            if ch.isNumber || ch == "." || ((ch == "-" || ch == "+") && idx == cleaned.startIndex) {
                if ch.isNumber { hasDigit = true }
                idx = cleaned.index(after: idx)
            } else {
                break
            }
        }
        guard hasDigit, let base = Double(cleaned[..<idx]) else { return nil }
        let suffix = cleaned[idx...].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if suffix.isEmpty { return base }

        // Time units normalized to seconds
        switch suffix {
        case "ns": return base * 1e-9
        case "µs", "us": return base * 1e-6
        case "ms": return base * 1e-3
        case "s", "sec", "secs": return base
        case "m", "min", "mins": return base * 60
        case "h", "hr", "hrs": return base * 3600
        case "d", "day", "days": return base * 86_400
        // Percentages
        case "%": return base
        // Magnitude / rate suffixes
        case "k", "k req/s", "k/s": return base * 1_000
        case "m req/s", "m/s": return base * 1_000_000
        case "b", "bytes", "b/s": return base
        case "kb", "kib", "kb/s": return base * 1_000
        case "mb", "mib", "mb/s": return base * 1_000_000
        case "gb", "gib", "gb/s": return base * 1_000_000_000
        case "tb", "tib", "tb/s": return base * 1_000_000_000_000
        case "req/s", "rps", "ops/s", "°c", "°f": return base
        default:
            // Unknown suffix (e.g. "/v2/..." won't match because it starts with "/"),
            // allow simple single-word units like "ms" or "rpm"
            if suffix.allSatisfy({ $0.isLetter || $0 == "/" || $0 == "%" }) {
                return base
            }
            return nil
        }
    }

    public static func compareCells(_ lhs: String, _ rhs: String) -> ComparisonResult {
        if let a = sortableNumericValue(for: lhs), let b = sortableNumericValue(for: rhs) {
            if a < b { return .orderedAscending }
            if a > b { return .orderedDescending }
            return .orderedSame
        }
        return lhs.localizedStandardCompare(rhs)
    }

    public static func sortRows(_ rows: [[String]], columns: [String], sort: TableSortState?) -> [[String]] {
        guard let sort, let colIdx = columns.firstIndex(of: sort.columnName) else {
            return rows
        }
        return rows.enumerated().sorted { lhs, rhs in
            let lVal = colIdx < lhs.element.count ? lhs.element[colIdx] : ""
            let rVal = colIdx < rhs.element.count ? rhs.element[colIdx] : ""
            let cmp = compareCells(lVal, rVal)
            if cmp == .orderedSame {
                return lhs.offset < rhs.offset
            }
            return sort.direction == .ascending ? (cmp == .orderedAscending) : (cmp == .orderedDescending)
        }.map(\.element)
    }
}
