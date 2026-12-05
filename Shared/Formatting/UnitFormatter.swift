import Foundation

public enum UnitFormatter {
    public static func format(
        value: Double,
        unit: String?,
        decimals: Int? = nil,
        mappings: [ValueMapping]? = nil
    ) -> (text: String, mappedColor: SemanticColor?) {
        guard value.isFinite else { return ("—", nil) }
        if let mapped = applyMappings(value: value, mappings: mappings) {
            return mapped
        }

        let u = unit ?? "short"
        switch u {
        case "percent":
            return (formatNumber(value, decimals: decimals ?? 1) + "%", nil)
        case "percentunit":
            return (formatNumber(value * 100, decimals: decimals ?? 1) + "%", nil)
        case "ms":
            if abs(value) >= 1000 {
                return (formatNumber(value / 1000, decimals: decimals ?? 2) + " s", nil)
            }
            return (formatNumber(value, decimals: decimals ?? 0) + " ms", nil)
        case "s":
            if abs(value) < 1 && value != 0 {
                return (formatNumber(value * 1000, decimals: decimals ?? 0) + " ms", nil)
            }
            if abs(value) >= 3600 {
                return (formatNumber(value / 3600, decimals: decimals ?? 1) + " h", nil)
            }
            if abs(value) >= 60 {
                return (formatNumber(value / 60, decimals: decimals ?? 1) + " m", nil)
            }
            return (formatNumber(value, decimals: decimals ?? 2) + " s", nil)
        case "h":
            return (formatNumber(value, decimals: decimals ?? 1) + " h", nil)
        case "d":
            return (formatNumber(value, decimals: decimals ?? 0) + " d", nil)
        case "reqps":
            return (formatNumber(value, decimals: decimals ?? 2) + " req/s", nil)
        case "decbytes":
            return (formatBytes(value, base: 1000, decimals: decimals), nil)
        case "bytes":
            return (formatBytes(value, base: 1024, decimals: decimals), nil)
        case "none":
            return (formatNumber(value, decimals: decimals ?? 0), nil)
        default:
            return (formatShort(value, decimals: decimals), nil)
        }
    }

    public static func thresholdColor(for value: Double, config: ThresholdConfig?) -> SemanticColor {
        guard let steps = config?.steps, !steps.isEmpty else { return .accent }
        // A single default base step (value == nil) carries no threshold boundary; keep neutral primary
        // so real threshold breaches (yellow/orange/red) and status mappings stand out.
        if steps.count == 1 && steps[0].value == nil {
            return .accent
        }
        var matched: String?
        let sorted = steps.sorted { ($0.value ?? -.infinity) < ($1.value ?? -.infinity) }
        for step in sorted {
            if let threshold = step.value {
                if value >= threshold { matched = step.color }
            } else {
                matched = step.color
            }
        }
        return SemanticColor.fromGrafana(matched)
    }

    private static func applyMappings(value: Double, mappings: [ValueMapping]?) -> (String, SemanticColor?)? {
        guard let mappings, value.isFinite else { return nil }
        let intKey = (value.rounded() == value && abs(value) < 9e18) ? String(Int64(value)) : nil
        let dblKey = String(value)
        for mapping in mappings where mapping.type == "value" {
            guard let options = mapping.options else { continue }
            if let intKey, let opt = options[intKey], let text = opt.text {
                return (text, opt.color.map { SemanticColor.fromGrafana($0) })
            }
            if let opt = options[dblKey], let text = opt.text {
                return (text, opt.color.map { SemanticColor.fromGrafana($0) })
            }
        }
        return nil
    }

    private static func formatBytes(_ value: Double, base: Double, decimals: Int?) -> String {
        let units = base == 1000 ? ["B", "kB", "MB", "GB", "TB"] : ["B", "KiB", "MiB", "GiB", "TiB"]
        var v = value
        var idx = 0
        while abs(v) >= base && idx < units.count - 1 {
            v /= base
            idx += 1
        }
        return "\(formatNumber(v, decimals: decimals ?? (idx == 0 ? 0 : 1))) \(units[idx])"
    }

    private static func formatShort(_ value: Double, decimals: Int?) -> String {
        if let decimals {
            // Scale first, as Grafana does: a panel's decimals apply to "55.5M", not to
            // "55510662.6".
            let absVal = abs(value)
            if absVal >= 1_000_000 { return formatNumber(value / 1_000_000, decimals: decimals) + "M" }
            if absVal >= 10_000 { return formatNumber(value / 1_000, decimals: decimals) + "k" }
            return formatNumber(value, decimals: decimals)
        }
        let absVal = abs(value)
        if absVal >= 1_000_000 { return formatNumber(value / 1_000_000, decimals: 1) + "M" }
        if absVal >= 10_000 { return formatNumber(value / 1_000, decimals: 1) + "k" }
        if value.rounded() == value && abs(value) < 9e18 {
            let intVal = Int64(value)
            if abs(intVal) >= 1000 {
                return Self.groupedIntFormatter.string(from: NSNumber(value: intVal)) ?? String(intVal)
            }
            return String(intVal)
        }
        if absVal >= 100 { return formatNumber(value, decimals: 0) }
        if absVal >= 10 { return formatNumber(value, decimals: 1) }
        return formatNumber(value, decimals: 2)
    }

    private static let groupedIntFormatter: NumberFormatter = {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.maximumFractionDigits = 0
        f.groupingSeparator = ","
        return f
    }()

    private static func formatNumber(_ value: Double, decimals: Int) -> String {
        let clamped = max(0, min(6, decimals))
        return String(format: "%.\(clamped)f", value)
    }
}
