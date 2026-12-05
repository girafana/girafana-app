import Foundation

/// Deterministic, zero-network offline demo provider matching `dashboards/girafana-demo.json`
/// ("Orbit Cloud · Production") plus a second infrastructure dashboard ("Cluster Nodes & Storage"),
/// live-feeling Loki logs, and Grafana/Prometheus alert rules so new users and App Review can
/// explore every Girafana feature in seconds without configuring a server.
public enum DemoDataProvider {
    public static let productionDashboardUID = "girafana-demo"
    public static let nodesDashboardUID = "girafana-demo-nodes"

    public static let datasources: [DatasourceInfo] = [
        DatasourceInfo(id: 1, uid: "prom-demo", name: "Orbit Prometheus", type: "prometheus", isDefault: true),
        DatasourceInfo(id: 2, uid: "loki-demo", name: "Orbit Loki", type: "loki", isDefault: false),
        DatasourceInfo(id: 3, uid: "dashboard-db", name: "Orbit Analytics DB", type: "grafana-postgresql-datasource", isDefault: false),
    ]

    public static let dashboards: [DashboardSummary] = [
        DashboardSummary(
            uid: productionDashboardUID,
            title: "Orbit Cloud · Production",
            folderTitle: "Demo",
            tags: ["demo", "orbit", "production"],
            isStarred: true
        ),
        DashboardSummary(
            uid: nodesDashboardUID,
            title: "Cluster Nodes & Storage",
            folderTitle: "Demo",
            tags: ["demo", "servers", "prometheus"],
            isStarred: false
        ),
    ]

    // MARK: - Dashboards

    public static func dashboardDocument(uid: String) -> DashboardDocument {
        switch uid {
        case nodesDashboardUID:
            return nodesDashboardDocument()
        default:
            return productionDashboardDocument()
        }
    }

    private static func productionDashboardDocument() -> DashboardDocument {
        let ds = DatasourceRef(type: "grafana-postgresql-datasource", uid: "dashboard-db")
        func row(_ id: Int, _ title: String) -> GrafanaPanel {
            GrafanaPanel(id: id, title: title, description: nil, type: "row", datasource: nil, targets: nil, fieldConfig: nil, options: nil, gridPos: nil, panels: nil)
        }
        func panel(
            _ id: Int,
            _ title: String,
            type: String,
            w: Int = 12,
            defaults: FieldDefaults? = nil
        ) -> GrafanaPanel {
            GrafanaPanel(
                id: id,
                title: title,
                description: nil,
                type: type,
                datasource: ds,
                targets: [
                    PanelTarget(refId: "A", datasource: ds, expr: nil, rawSql: "SELECT 1", rawQuery: true, format: "time_series", legendFormat: nil, instant: nil, range: nil, hide: nil),
                ],
                fieldConfig: defaults.map { FieldConfig(defaults: $0) },
                options: nil,
                gridPos: GridPos(x: 0, y: 0, w: w, h: 6),
                panels: nil
            )
        }

        let panels: [GrafanaPanel] = [
            row(1, "Overview"),
            panel(2, "Active Users", type: "stat", w: 4, defaults: FieldDefaults(unit: "short", decimals: 0)),
            panel(3, "Requests / sec", type: "stat", w: 4, defaults: FieldDefaults(unit: "reqps", decimals: 0)),
            panel(4, "P95 Latency", type: "stat", w: 4, defaults: FieldDefaults(unit: "ms", decimals: 0)),
            panel(5, "Error Rate", type: "stat", w: 4, defaults: FieldDefaults(unit: "percent", decimals: 2)),
            panel(6, "Availability (30d)", type: "stat", w: 4, defaults: FieldDefaults(unit: "percent", decimals: 2)),
            panel(7, "Queue Depth", type: "stat", w: 4, defaults: FieldDefaults(unit: "short", decimals: 0)),

            row(10, "Fleet & Utilization"),
            panel(11, "Edge Regions", type: "stat", w: 12),
            panel(12, "Cluster Utilization", type: "gauge", w: 12, defaults: FieldDefaults(unit: "percent", decimals: 0, min: 0, max: 100)),
            panel(13, "Service Quotas", type: "bargauge", w: 12, defaults: FieldDefaults(unit: "percent", decimals: 0, min: 0, max: 100)),
            panel(14, "Traffic by Platform", type: "piechart", w: 12, defaults: FieldDefaults(unit: "reqps", decimals: 0)),

            row(20, "Traffic & Latency"),
            panel(21, "HTTP Throughput by Region", type: "timeseries", w: 12, defaults: FieldDefaults(unit: "reqps", decimals: 0)),
            panel(22, "API Latency Percentiles", type: "timeseries", w: 12, defaults: FieldDefaults(unit: "ms", decimals: 0)),
            panel(23, "Jobs Processed / 5m", type: "timeseries", w: 12, defaults: FieldDefaults(unit: "short", decimals: 0, custom: CustomFieldConfig(drawStyle: "bars"))),

            row(30, "Services & Recent Events"),
            panel(31, "Core Services", type: "table", w: 24),
            panel(32, "Recent Production Events", type: "logs", w: 24),
        ]

        return DashboardDocument(
            uid: productionDashboardUID,
            title: "Orbit Cloud · Production",
            tags: ["demo", "orbit", "production"],
            panels: panels,
            templating: nil
        )
    }

    private static func nodesDashboardDocument() -> DashboardDocument {
        let ds = DatasourceRef(type: "prometheus", uid: "prom-demo")
        func row(_ id: Int, _ title: String) -> GrafanaPanel {
            GrafanaPanel(id: id, title: title, description: nil, type: "row", datasource: nil, targets: nil, fieldConfig: nil, options: nil, gridPos: nil, panels: nil)
        }
        func panel(_ id: Int, _ title: String, type: String, w: Int = 12, defaults: FieldDefaults? = nil) -> GrafanaPanel {
            GrafanaPanel(
                id: id,
                title: title,
                description: nil,
                type: type,
                datasource: ds,
                targets: [
                    PanelTarget(refId: "A", datasource: ds, expr: "up", rawSql: nil, rawQuery: nil, format: nil, legendFormat: "{{instance}}", instant: nil, range: true, hide: nil),
                ],
                fieldConfig: defaults.map { FieldConfig(defaults: $0) },
                options: nil,
                gridPos: GridPos(x: 0, y: 0, w: w, h: 6),
                panels: nil
            )
        }

        let regionVar = TemplateVariable(
            name: "region",
            label: "Region",
            type: "custom",
            query: .string("eu-central-1, eu-west-1, us-east-1, us-west-2"),
            includeAll: true,
            allValue: ".+",
            current: VariableCurrent(text: .string("All"), value: .string(".+"))
        )

        return DashboardDocument(
            uid: nodesDashboardUID,
            title: "Cluster Nodes & Storage",
            tags: ["demo", "servers", "prometheus"],
            panels: [
                row(100, "Node Health"),
                panel(101, "Nodes Online", type: "stat", w: 6, defaults: FieldDefaults(unit: "short", decimals: 0)),
                panel(102, "Avg CPU Load", type: "stat", w: 6, defaults: FieldDefaults(unit: "percent", decimals: 1)),
                panel(103, "Memory Used", type: "stat", w: 6, defaults: FieldDefaults(unit: "percent", decimals: 1)),
                panel(104, "NVMe Temp", type: "stat", w: 6, defaults: FieldDefaults(unit: "celsius", decimals: 0)),
                panel(105, "Host Exporters", type: "stat", w: 12),
                panel(106, "Disk Usage by Mount", type: "bargauge", w: 12, defaults: FieldDefaults(unit: "percent", decimals: 0, min: 0, max: 100)),
                row(110, "Compute & Network"),
                panel(111, "CPU Utilization by Node", type: "timeseries", w: 12, defaults: FieldDefaults(unit: "percent", decimals: 1)),
                panel(112, "Network Throughput", type: "timeseries", w: 12, defaults: FieldDefaults(unit: "Bps", decimals: 1)),
            ],
            templating: TemplatingSection(list: [regionVar])
        )
    }

    // MARK: - Panel Query Simulation

    public static func queryPanels(
        _ panels: [GrafanaPanel],
        timeRange: TimeRangePreset,
        variables: [String: String] = [:],
        now: Date = Date()
    ) -> [Int: PanelRenderData] {
        let regionFilter = variables["region"]
        let isFilteredRegion = regionFilter != nil && regionFilter != ".+" && regionFilter != "$__all" && !(regionFilter ?? "").isEmpty

        var output: [Int: PanelRenderData] = [:]
        for panel in panels where panel.type != "row" {
            output[panel.id] = renderData(for: panel, timeRange: timeRange, regionFilter: isFilteredRegion ? regionFilter : nil, now: now)
        }
        return output
    }

    private static func renderData(
        for panel: GrafanaPanel,
        timeRange: TimeRangePreset,
        regionFilter: String?,
        now: Date
    ) -> PanelRenderData {
        switch panel.id {
        // Orbit Cloud · Production panels (matching dashboards/girafana-demo.json)
        case 2:
            let spark = generateCurve(count: 28, timeRange: timeRange, now: now) { t in
                (17200 + 1850 * (0.5 + 0.5 * sin(t / 2600.0))).rounded()
            }
            let latest = spark.last?.value ?? 18_420
            return .stat([
                StatItem(id: "users", label: "Users", formattedValue: UnitFormatter.format(value: latest, unit: "short", decimals: 1).text, rawValue: latest, color: .accent, sparkline: spark.map(\.value)),
            ])

        case 3:
            let spark = generateCurve(count: 28, timeRange: timeRange, now: now) { t in
                (2520 + 460 * sin(t / 2200.0 + 0.6)).rounded()
            }
            let latest = spark.last?.value ?? 2_740
            return .stat([
                StatItem(id: "rps", label: "RPS", formattedValue: UnitFormatter.format(value: latest, unit: "reqps", decimals: 0).text, rawValue: latest, color: .accent, sparkline: spark.map(\.value)),
            ])

        case 4:
            let spark = generateCurve(count: 28, timeRange: timeRange, now: now) { t in
                (44 + 9 * sin(t / 1800.0)).rounded()
            }
            let latest = spark.last?.value ?? 46
            return .stat([
                StatItem(id: "p95", label: "Latency", formattedValue: UnitFormatter.format(value: latest, unit: "ms", decimals: 0).text, rawValue: latest, color: .green, sparkline: spark.map(\.value)),
            ])

        case 5:
            return .stat([
                StatItem(id: "err", label: "Errors", formattedValue: "0.04%", rawValue: 0.04, color: .green),
            ])

        case 6:
            return .stat([
                StatItem(id: "sla", label: "SLA", formattedValue: "99.98%", rawValue: 99.98, color: .green),
            ])

        case 7:
            return .stat([
                StatItem(id: "queue", label: "Queued", formattedValue: "22", rawValue: 22, color: .yellow),
            ])

        case 11:
            return .stat([
                StatItem(id: "r1", label: "eu-central-1", formattedValue: "Healthy", rawValue: 1, color: .green),
                StatItem(id: "r2", label: "eu-west-1", formattedValue: "Healthy", rawValue: 1, color: .green),
                StatItem(id: "r3", label: "us-east-1", formattedValue: "Healthy", rawValue: 1, color: .green),
                StatItem(id: "r4", label: "us-west-2", formattedValue: "Degraded", rawValue: 2, color: .orange),
                StatItem(id: "r5", label: "ap-southeast-1", formattedValue: "Healthy", rawValue: 1, color: .green),
            ])

        case 12:
            return .gauge([
                GaugeItem(id: "g-cpu", label: "CPU", formattedValue: "38%", rawValue: 38, minValue: 0, maxValue: 100, color: .green),
                GaugeItem(id: "g-mem", label: "Memory", formattedValue: "64%", rawValue: 64, minValue: 0, maxValue: 100, color: .green),
                GaugeItem(id: "g-disk", label: "Disk", formattedValue: "76%", rawValue: 76, minValue: 0, maxValue: 100, color: .yellow),
            ])

        case 13:
            return .barGauge([
                GaugeItem(id: "q1", label: "API Gateway", formattedValue: "71%", rawValue: 71, minValue: 0, maxValue: 100, color: .green),
                GaugeItem(id: "q2", label: "Edge Cache", formattedValue: "84%", rawValue: 84, minValue: 0, maxValue: 100, color: .yellow),
                GaugeItem(id: "q3", label: "Postgres Pool", formattedValue: "49%", rawValue: 49, minValue: 0, maxValue: 100, color: .green),
                GaugeItem(id: "q4", label: "Object Storage", formattedValue: "58%", rawValue: 58, minValue: 0, maxValue: 100, color: .green),
                GaugeItem(id: "q5", label: "Worker Fleet", formattedValue: "32%", rawValue: 32, minValue: 0, maxValue: 100, color: .green),
            ])

        case 14:
            return .pieChart([
                PieSlice(id: "p1", label: "iOS", value: 1480, formattedValue: "1.48K req/s"),
                PieSlice(id: "p2", label: "Web", value: 690, formattedValue: "690 req/s"),
                PieSlice(id: "p3", label: "macOS", value: 395, formattedValue: "395 req/s"),
                PieSlice(id: "p4", label: "iPadOS", value: 275, formattedValue: "275 req/s"),
            ])

        case 21:
            let lines: [TimeSeriesLine] = [
                TimeSeriesLine(id: "eu-c", name: "eu-central-1", points: generateCurve(count: 48, timeRange: timeRange, now: now) { t in
                    (1020 + 260 * sin(t / 2600.0) + 55 * cos(t / 600.0)).rounded()
                }),
                TimeSeriesLine(id: "eu-w", name: "eu-west-1", points: generateCurve(count: 48, timeRange: timeRange, now: now) { t in
                    (710 + 180 * sin(t / 2600.0 + 0.8)).rounded()
                }),
                TimeSeriesLine(id: "us-e", name: "us-east-1", points: generateCurve(count: 48, timeRange: timeRange, now: now) { t in
                    (840 + 220 * sin(t / 2600.0 + 1.9)).rounded()
                }),
                TimeSeriesLine(id: "ap-se", name: "ap-southeast-1", points: generateCurve(count: 48, timeRange: timeRange, now: now) { t in
                    (290 + 90 * sin(t / 2600.0 + 3.1)).rounded()
                }),
            ]
            return .timeSeries(lines, barStyle: false, unit: "reqps", decimals: 0)

        case 22:
            let lines: [TimeSeriesLine] = [
                TimeSeriesLine(id: "p50", name: "P50", points: generateCurve(count: 48, timeRange: timeRange, now: now) { t in
                    (18 + 4 * sin(t / 2000.0)).rounded()
                }),
                TimeSeriesLine(id: "p95", name: "P95", points: generateCurve(count: 48, timeRange: timeRange, now: now) { t in
                    (46 + 11 * sin(t / 2000.0 + 0.5)).rounded()
                }),
                TimeSeriesLine(id: "p99", name: "P99", points: generateCurve(count: 48, timeRange: timeRange, now: now) { t in
                    let minute = Int(t / 60.0) % 60
                    let spike: Double = (minute >= 28 && minute <= 33) ? 34 : 0
                    return (92 + 28 * sin(t / 1700.0 + 1.1) + spike).rounded()
                }),
            ]
            return .timeSeries(lines, barStyle: false, unit: "ms", decimals: 0)

        case 23:
            let lines: [TimeSeriesLine] = [
                TimeSeriesLine(id: "media", name: "media", points: generateCurve(count: 24, timeRange: timeRange, now: now) { t in
                    (85 + 32 * abs(sin(t / 2000.0))).rounded()
                }),
                TimeSeriesLine(id: "sync", name: "sync", points: generateCurve(count: 24, timeRange: timeRange, now: now) { t in
                    (42 + 18 * abs(cos(t / 1500.0))).rounded()
                }),
                TimeSeriesLine(id: "notify", name: "notify", points: generateCurve(count: 24, timeRange: timeRange, now: now) { t in
                    (24 + 12 * abs(sin(t / 1100.0 + 0.9))).rounded()
                }),
            ]
            return .timeSeries(lines, barStyle: true, unit: "short", decimals: 0)

        case 31:
            return .table(
                columns: ["Service", "Region", "P95", "RPS", "Status"],
                rows: [
                    ["api-gateway", "eu-central-1", "28 ms", "1,420", "Healthy"],
                    ["auth-edge", "eu-west-1", "19 ms", "860", "Healthy"],
                    ["sync-engine", "us-east-1", "44 ms", "640", "Healthy"],
                    ["media-worker", "us-west-2", "112 ms", "290", "Degraded"],
                    ["billing-hooks", "eu-central-1", "36 ms", "110", "Healthy"],
                ]
            )

        case 32:
            return .logs(Array(generateDemoLogs(now: now).prefix(6)))

        // Cluster Nodes & Storage dashboard panels
        case 101:
            let count: Double = regionFilter == nil ? 8 : 2
            return .stat([
                StatItem(id: "nodes-up", label: "Online", formattedValue: "\(Int(count))/\(Int(count))", rawValue: count, color: .green),
            ])

        case 102:
            let spark = generateCurve(count: 24, timeRange: timeRange, now: now) { t in
                let base = regionFilter == "us-west-2" ? 56.0 : 34.0
                return base + 9.0 * sin(t / 1900.0)
            }
            let latest = spark.last?.value ?? 36.2
            return .stat([
                StatItem(id: "avg-cpu", label: "CPU", formattedValue: String(format: "%.1f%%", latest), rawValue: latest, color: latest > 50 ? .yellow : .green, sparkline: spark.map(\.value)),
            ])

        case 103:
            let spark = generateCurve(count: 24, timeRange: timeRange, now: now) { t in
                62.4 + 3.8 * cos(t / 2400.0)
            }
            let latest = spark.last?.value ?? 63.8
            return .stat([
                StatItem(id: "mem-used", label: "RAM", formattedValue: String(format: "%.1f%%", latest), rawValue: latest, color: .accent, sparkline: spark.map(\.value)),
            ])

        case 104:
            return .stat([
                StatItem(id: "nvme-temp", label: "NVMe", formattedValue: "41°C", rawValue: 41, color: .green),
            ])

        case 105:
            let allHosts: [(name: String, region: String, value: String, color: SemanticColor)] = [
                ("orbit-eu-c1-api1", "eu-central-1", "Up", .green),
                ("orbit-eu-c1-db1", "eu-central-1", "Up", .green),
                ("orbit-eu-w1-edge1", "eu-west-1", "Up", .green),
                ("orbit-us-e1-sync1", "us-east-1", "Up", .green),
                ("orbit-us-w2-wrk1", "us-west-2", "High Load", .orange),
            ]
            let filtered = regionFilter == nil ? allHosts : allHosts.filter { $0.region == regionFilter }
            return .stat(filtered.enumerated().map { idx, host in
                StatItem(id: "h-\(idx)", label: host.name, formattedValue: host.value, rawValue: host.color == .green ? 1 : 2, color: host.color)
            })

        case 106:
            return .barGauge([
                GaugeItem(id: "m1", label: "/var/lib/postgresql", formattedValue: "74%", rawValue: 74, minValue: 0, maxValue: 100, color: .yellow),
                GaugeItem(id: "m2", label: "/var/lib/loki", formattedValue: "61%", rawValue: 61, minValue: 0, maxValue: 100, color: .green),
                GaugeItem(id: "m3", label: "/mnt/backups", formattedValue: "83%", rawValue: 83, minValue: 0, maxValue: 100, color: .orange),
                GaugeItem(id: "m4", label: "/ (root)", formattedValue: "31%", rawValue: 31, minValue: 0, maxValue: 100, color: .green),
            ])

        case 111:
            let allSeries: [(region: String, name: String, base: Double, phase: Double)] = [
                ("eu-central-1", "orbit-eu-c1-api1", 31, 0.0),
                ("eu-central-1", "orbit-eu-c1-db1", 44, 0.7),
                ("eu-west-1", "orbit-eu-w1-edge1", 26, 1.4),
                ("us-east-1", "orbit-us-e1-sync1", 39, 2.2),
                ("us-west-2", "orbit-us-w2-wrk1", 61, 3.0),
            ]
            let matching = regionFilter == nil ? allSeries : allSeries.filter { $0.region == regionFilter }
            let lines = matching.map { spec in
                TimeSeriesLine(id: spec.name, name: spec.name, points: generateCurve(count: 42, timeRange: timeRange, now: now) { t in
                    max(4, min(98, spec.base + 11 * sin(t / 1800.0 + spec.phase) + 4 * cos(t / 480.0)))
                })
            }
            return .timeSeries(lines, barStyle: false, unit: "percent", decimals: 1)

        case 112:
            let lines: [TimeSeriesLine] = [
                TimeSeriesLine(id: "rx", name: "Inbound", points: generateCurve(count: 42, timeRange: timeRange, now: now) { t in
                    42_000_000 + 14_000_000 * sin(t / 2100.0)
                }),
                TimeSeriesLine(id: "tx", name: "Outbound", points: generateCurve(count: 42, timeRange: timeRange, now: now) { t in
                    68_000_000 + 19_000_000 * sin(t / 2100.0 + 0.4)
                }),
            ]
            return .timeSeries(lines, barStyle: false, unit: "Bps", decimals: 1)

        default:
            return .empty
        }
    }

    private static func generateCurve(
        count: Int,
        timeRange: TimeRangePreset,
        now: Date,
        valueAt: (TimeInterval) -> Double
    ) -> [TimeSeriesPoint] {
        let bounds = timeRange.bounds(now: now)
        let span = max(1, bounds.to.timeIntervalSince(bounds.from))
        let step = span / Double(max(1, count - 1))
        return (0..<count).map { i in
            let date = bounds.from.addingTimeInterval(Double(i) * step)
            let t = date.timeIntervalSince1970
            return TimeSeriesPoint(id: i, date: date, value: valueAt(t))
        }
    }

    // MARK: - Loki Offline Logs Simulation

    public static func lokiLabelValues(label: String) -> [String] {
        switch label {
        case "instance":
            return ["eu-central-1", "eu-west-1", "us-east-1", "us-west-2", "ap-southeast-1"]
        case "unit":
            return ["api-gateway", "auth-edge", "edge-cache", "media-worker", "pgbackrest", "ssh", "sync-engine"]
        case "level":
            return ["error", "warning", "info", "debug"]
        default:
            return []
        }
    }

    public static func lokiQueryRange(
        query: String,
        range: TimeRangePreset,
        limit: Int = 250,
        now: Date = Date()
    ) -> [LogEntry] {
        let all = generateDemoLogs(now: now, timeRange: range)
        let filtered = all.filter { matchesLogQL($0, query: query) }
        return Array(filtered.prefix(limit))
    }

    private static func matchesLogQL(_ entry: LogEntry, query: String) -> Bool {
        // Split optional line filter `|~ "..."`
        var selectorPart = query
        var lineRegex: String?
        if let pipeRange = query.range(of: "|~") {
            selectorPart = String(query[..<pipeRange.lowerBound])
            let rawPattern = String(query[pipeRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if rawPattern.hasPrefix("\""), rawPattern.hasSuffix("\""), rawPattern.count >= 2 {
                lineRegex = String(rawPattern.dropFirst().dropLast())
                    .replacingOccurrences(of: "\\\"", with: "\"")
                    .replacingOccurrences(of: "\\\\", with: "\\")
            }
        }

        // Parse label matchers inside `{...}`
        if let open = selectorPart.firstIndex(of: "{"), let close = selectorPart.lastIndex(of: "}") {
            let inside = String(selectorPart[selectorPart.index(after: open)..<close])
            for rawPart in inside.split(separator: ",") {
                let part = rawPart.trimmingCharacters(in: .whitespaces)
                if let range = part.range(of: "!=") {
                    let key = String(part[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
                    let val = unquote(String(part[range.upperBound...]))
                    if entry.labels[key] == val { return false }
                } else if let range = part.range(of: "=~") {
                    let key = String(part[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
                    let pattern = unquote(String(part[range.upperBound...]))
                    let actual = entry.labels[key] ?? ""
                    if actual.range(of: pattern, options: .regularExpression) == nil { return false }
                } else if let range = part.range(of: "=") {
                    let key = String(part[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
                    let val = unquote(String(part[range.upperBound...]))
                    if entry.labels[key] != val { return false }
                }
            }
        }

        if let lineRegex, !lineRegex.isEmpty {
            if entry.line.range(of: lineRegex, options: [.regularExpression, .caseInsensitive]) == nil {
                return false
            }
        }

        return true
    }

    private static func unquote(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("\""), trimmed.hasSuffix("\""), trimmed.count >= 2 else { return trimmed }
        return String(trimmed.dropFirst().dropLast())
            .replacingOccurrences(of: "\\\"", with: "\"")
            .replacingOccurrences(of: "\\\\", with: "\\")
    }

    private static func generateDemoLogs(now: Date, timeRange: TimeRangePreset = .h1) -> [LogEntry] {
        let templates: [(offsetSec: TimeInterval, line: String, labels: [String: String])] = [
            (12, "{\"event\":\"deploy_verified\",\"service\":\"api-gateway\",\"version\":\"2.18.4\",\"ms\":184,\"region\":\"eu-central-1\"}", ["level": "info", "instance": "eu-central-1", "unit": "api-gateway"]),
            (28, "{\"event\":\"transcode_timeout\",\"route\":\"/v2/media/render\",\"status\":504,\"worker\":\"wrk-04\",\"ms\":15002}", ["level": "error", "instance": "us-west-2", "unit": "media-worker"]),
            (48, "{\"event\":\"rate_limit_warn\",\"route\":\"/v2/media/upload\",\"status\":429,\"client\":\"batch-importer\",\"ms\":12}", ["level": "warning", "instance": "us-west-2", "unit": "media-worker"]),
            (76, "{\"event\":\"jwt_refreshed\",\"route\":\"/v2/auth/token\",\"status\":200,\"ms\":9,\"region\":\"eu-west-1\"}", ["level": "info", "instance": "eu-west-1", "unit": "auth-edge"]),
            (120, "{\"event\":\"autoscaler_up\",\"service\":\"sync-engine\",\"replicas\":6,\"cpu_pct\":74}", ["level": "info", "instance": "us-east-1", "unit": "sync-engine"]),
            (165, "{\"event\":\"cache_eviction_spike\",\"keys\":12400,\"fill_pct\":84,\"ms\":38}", ["level": "warning", "instance": "eu-west-1", "unit": "edge-cache"]),
            (210, "{\"event\":\"rpc_error\",\"code\":\"UPSTREAM_503\",\"route\":\"/v2/media/thumb\",\"attempt\":3,\"ms\":412}", ["level": "error", "instance": "us-west-2", "unit": "media-worker"]),
            (240, "{\"event\":\"cache_warmed\",\"keys\":48200,\"hit_rate\":96.4,\"ms\":420}", ["level": "info", "instance": "eu-west-1", "unit": "edge-cache"]),
            (310, "Accepted publickey for deploy from 10.24.0.14 port 54218 ssh2", ["level": "info", "instance": "eu-central-1", "unit": "ssh"]),
            (380, "{\"event\":\"http_request\",\"route\":\"/v2/dashboards/query\",\"status\":200,\"ms\":24,\"region\":\"ap-southeast-1\"}", ["level": "debug", "instance": "ap-southeast-1", "unit": "api-gateway"]),
            (420, "{\"event\":\"backup_completed\",\"cluster\":\"pg-primary\",\"size_gb\":48.2,\"ms\":6420}", ["level": "info", "instance": "eu-central-1", "unit": "pgbackrest"]),
            (510, "{\"event\":\"pool_saturation_warn\",\"active\":78,\"max\":100,\"ms\":94}", ["level": "warning", "instance": "us-east-1", "unit": "sync-engine"]),
            (615, "{\"event\":\"tls_cert_renewed\",\"domain\":\"edge.orbit.local\",\"days_valid\":90}", ["level": "info", "instance": "eu-central-1", "unit": "api-gateway"]),
            (740, "{\"event\":\"webhook_retry_exhausted\",\"code\":\"TIMEOUT\",\"endpoint\":\"billing-hooks\",\"attempt\":5,\"ms\":3004}", ["level": "error", "instance": "eu-central-1", "unit": "api-gateway"]),
            (860, "Connection closed by authenticating user root 10.24.8.91 port 41102 [preauth]", ["level": "warning", "instance": "us-west-2", "unit": "ssh"]),
            (980, "{\"event\":\"replication_lag_ok\",\"replica\":\"pg-read-02\",\"lag_ms\":14}", ["level": "info", "instance": "eu-west-1", "unit": "pgbackrest"]),
            (1140, "{\"event\":\"sync_checkpoint\",\"batch\":420,\"ms\":63,\"region\":\"us-east-1\"}", ["level": "debug", "instance": "us-east-1", "unit": "sync-engine"]),
            (1320, "{\"event\":\"healthcheck_passed\",\"service\":\"auth-edge\",\"status\":200,\"ms\":4}", ["level": "info", "instance": "ap-southeast-1", "unit": "auth-edge"]),
        ]

        let maxOffset = timeRange.seconds
        return templates.enumerated().compactMap { idx, item in
            guard item.offsetSec <= maxOffset else { return nil }
            let ts = now.addingTimeInterval(-item.offsetSec)
            return LogEntry(
                id: "demo-log-\(idx)-\(Int(ts.timeIntervalSince1970))",
                timestamp: ts,
                line: item.line,
                labels: item.labels
            )
        }
    }

    // MARK: - Alerts Simulation

    public static func alertsSnapshot(now: Date = Date()) -> AlertsSnapshot {
        let active: [GrafanaActiveAlert] = [
            GrafanaActiveAlert(
                id: "demo-alert-media-latency",
                name: "MediaWorkerLatencyHigh",
                summary: "us-west-2 media-worker P95 latency is 112 ms (threshold: 100 ms)",
                description: "The media-worker pool in us-west-2 has exceeded 100 ms P95 latency for 18 minutes following a batch import burst.",
                severity: .warning,
                state: "active",
                source: "Grafana",
                startsAt: now.addingTimeInterval(-18 * 60),
                labels: [
                    "alertname": "MediaWorkerLatencyHigh",
                    "severity": "warning",
                    "service": "media-worker",
                    "region": "us-west-2",
                ],
                annotations: [
                    "summary": "us-west-2 media-worker P95 latency is 112 ms (threshold: 100 ms)",
                ],
                generatorURL: nil
            ),
            GrafanaActiveAlert(
                id: "demo-alert-edge-cache",
                name: "EdgeCacheQuotaNearLimit",
                summary: "Edge Cache utilization reached 84% in eu-west-1",
                description: "Memory utilization on the eu-west-1 edge cache cluster is above 80% warning threshold.",
                severity: .warning,
                state: "active",
                source: "Prometheus",
                startsAt: now.addingTimeInterval(-42 * 60),
                labels: [
                    "alertname": "EdgeCacheQuotaNearLimit",
                    "severity": "warning",
                    "service": "edge-cache",
                    "region": "eu-west-1",
                ],
                annotations: [
                    "summary": "Edge Cache utilization reached 84% in eu-west-1",
                ],
                generatorURL: nil
            ),
        ]

        let evalTime = now.addingTimeInterval(-25)
        let rules: [AlertRuleItem] = [
            AlertRuleItem(id: "r-1", name: "MediaWorkerLatencyHigh", group: "Orbit SLOs", source: "Grafana", state: .firing, summary: "P95 latency > 100 ms for 10m", lastEvaluation: evalTime),
            AlertRuleItem(id: "r-2", name: "EdgeCacheQuotaNearLimit", group: "Infrastructure", source: "Prometheus", state: .firing, summary: "Edge cache memory > 80%", lastEvaluation: evalTime),
            AlertRuleItem(id: "r-3", name: "QueueDepthElevated", group: "Workers", source: "Grafana", state: .pending, summary: "Queue depth > 20 jobs", lastEvaluation: evalTime),
            AlertRuleItem(id: "r-4", name: "APIErrorRateBudgetBurn", group: "Orbit SLOs", source: "Grafana", state: .inactive, summary: "5xx rate > 0.5%", lastEvaluation: evalTime),
            AlertRuleItem(id: "r-5", name: "HostExporterDown", group: "Infrastructure", source: "Prometheus", state: .inactive, summary: "up == 0 for 2m", lastEvaluation: evalTime),
            AlertRuleItem(id: "r-6", name: "PostgresReplicationLag", group: "Database", source: "Prometheus", state: .inactive, summary: "Replication lag > 5s", lastEvaluation: evalTime),
            AlertRuleItem(id: "r-7", name: "DiskSpaceLow", group: "Infrastructure", source: "Prometheus", state: .inactive, summary: "Available disk < 10%", lastEvaluation: evalTime),
            AlertRuleItem(id: "r-8", name: "TLSCertExpirySoon", group: "Security", source: "Grafana", state: .inactive, summary: "Certificate expires in < 14d", lastEvaluation: evalTime),
        ]

        return AlertsSnapshot(activeAlerts: active, rules: rules, fetchedAt: now)
    }
}
