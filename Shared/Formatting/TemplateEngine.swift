import Foundation

public enum TemplateEngine {
    /// Replaces Grafana dashboard variables ($var, ${var}, $__interval) in PromQL, LogQL, and SQL.
    public static func interpolate(
        _ input: String,
        variables: [String: String],
        timeRange: TimeRangePreset
    ) -> String {
        var out = input
        out = out.replacingOccurrences(of: "$__interval", with: timeRange.intervalString)
        out = out.replacingOccurrences(of: "${__interval}", with: timeRange.intervalString)

        // Sort longest variable names first so `$role_id` replaces before `$role`.
        let sorted = variables.sorted { $0.key.count > $1.key.count }
        for (name, value) in sorted {
            out = out.replacingOccurrences(of: "${\(name)}", with: value)
            out = out.replacingOccurrences(of: "$\(name)", with: value)
        }
        return out
    }

    /// Formats a Grafana legendFormat like "{{instance}} / {{unit}}" from metric labels.
    public static func formatLegend(_ template: String?, labels: [String: String]?, fallback: String) -> String {
        guard let template, !template.isEmpty else {
            if let labels, !labels.isEmpty {
                if let inst = labels["instance"] { return inst }
                return labels.sorted(by: { $0.key < $1.key }).map { "\($0.key)=\($0.value)" }.joined(separator: ", ")
            }
            return fallback
        }
        guard let labels else { return template }
        var result = template
        for (k, v) in labels {
            result = result.replacingOccurrences(of: "{{\(k)}}", with: v)
            result = result.replacingOccurrences(of: "{{ \(k) }}", with: v)
        }
        return result
    }
}
