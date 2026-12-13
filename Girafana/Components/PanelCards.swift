import Charts
import SwiftUI

// MARK: - Shared Palette

enum GirafanaChartPalette {
    static let colors: [Color] = [
        Color(red: 0.94, green: 0.54, blue: 0.16), // amber
        Color(red: 0.22, green: 0.58, blue: 0.96), // sky blue
        Color(red: 0.18, green: 0.74, blue: 0.45), // emerald
        Color(red: 0.90, green: 0.32, blue: 0.34), // coral red
        Color(red: 0.62, green: 0.44, blue: 0.94), // violet
        Color(red: 0.14, green: 0.72, blue: 0.78), // teal
        Color(red: 0.92, green: 0.40, blue: 0.68), // rose
        Color(red: 0.55, green: 0.68, blue: 0.20), // olive
        Color(red: 0.38, green: 0.48, blue: 0.86), // indigo
        Color(red: 0.78, green: 0.52, blue: 0.32), // bronze
    ]

    static func color(at index: Int) -> Color {
        colors[index % colors.count]
    }
}

// MARK: - Table Row Inspection Model

struct InspectedTableRow: Identifiable, Hashable {
    let id = UUID()
    let panelTitle: String
    let columns: [String]
    let cells: [String]
}

// MARK: - 1. Stat Card (Single KPI + Optional Inline Sparkline, or Multi-Series Status List)

struct StatPanelCard: View, Equatable {
    var pinConfig: PinnedPanelConfig? = nil
    let title: String
    let data: PanelRenderData?
    let metrics: DisplayMetrics
    let isPinned: Bool
    let onTogglePin: () -> Void

    nonisolated static func == (lhs: StatPanelCard, rhs: StatPanelCard) -> Bool {
        lhs.pinConfig == rhs.pinConfig
            && lhs.title == rhs.title
            && lhs.data == rhs.data
            && lhs.metrics == rhs.metrics
            && lhs.isPinned == rhs.isPinned
    }

    /// A card listing several values is titled like the other full-width cards; a single
    /// KPI tile keeps the quieter title so its number leads.
    private var listsSeveralValues: Bool {
        if case .stat(let items) = data { return items.count > 1 }
        return false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: GirafanaSpacing.s) {
            HStack(alignment: .top, spacing: GirafanaSpacing.xs) {
                Text(title)
                    .font(.system(
                        size: listsSeveralValues ? metrics.cardTitleSize : metrics.statTitleSize,
                        weight: listsSeveralValues ? .semibold : .medium
                    ))
                    .foregroundStyle(listsSeveralValues ? .primary : .secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 2)
                PanelPinButton(isPinned: isPinned, panelTitle: title, size: metrics.badgeFontSize, action: onTogglePin)
            }

            switch data {
            case .none:
                // As tall as a loaded tile, so the grid row doesn't grow (and overlap the
                // next row) when the value arrives.
                Spacer(minLength: 0)
                GirafanaSpinner(size: 16, lineWidth: 2)
                    .frame(maxWidth: .infinity, minHeight: valueRowHeight, alignment: .leading)
                sparklineSpace { Color.clear }
            case .stat(let items):
                if items.count == 1, let item = items.first {
                    Spacer(minLength: 0)
                    HStack(alignment: .firstTextBaseline, spacing: GirafanaSpacing.s) {
                        if item.color != .accent {
                            Capsule()
                                .fill(item.color.swiftUIColor)
                                .frame(width: 4.5, height: max(22, metrics.statValueSize * 0.85))
                        }
                        Text(item.formattedValue)
                            .font(.system(size: metrics.statValueSize, weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(item.color == .accent ? Color.primary : item.color.swiftUIColor)
                            .minimumScaleFactor(0.65)
                            .lineLimit(1)
                    }
                    .frame(minHeight: valueRowHeight, alignment: .bottomLeading)
                    // A tile without a sparkline keeps its space, so the values in a row of
                    // tiles line up.
                    sparklineSpace {
                        if item.sparkline.count >= 3 {
                            miniSparkline(values: item.sparkline, color: item.color == .accent ? Color.accentColor : item.color.swiftUIColor)
                        } else {
                            Color.clear
                        }
                    }
                } else {
                    VStack(spacing: metrics.isWide ? 8 : 6) {
                        ForEach(items) { item in
                            HStack(spacing: GirafanaSpacing.s) {
                                Circle()
                                    .fill(item.color.swiftUIColor)
                                    .frame(width: 8, height: 8)
                                Text(item.label)
                                    .font(.system(size: metrics.multiStatRowSize))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Spacer(minLength: 8)
                                Text(item.formattedValue)
                                    .font(.system(size: metrics.badgeFontSize, weight: .semibold))
                                    .monospacedDigit()
                                    .girafanaPillPadding()
                                    .background(
                                        (item.color == .accent ? Color.girafanaTertiaryFill : item.color.swiftUIColor.opacity(0.15)),
                                        in: Capsule()
                                    )
                                    .foregroundStyle(item.color == .accent ? Color.primary : item.color.swiftUIColor)
                            }
                        }
                    }
                }
            case .empty:
                Spacer(minLength: 0)
                Text("-")
                    .font(.system(size: metrics.statValueSize, weight: .bold, design: .rounded))
                    .foregroundStyle(.tertiary)
            case .error(let msg):
                Text(msg)
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .lineLimit(2)
            default:
                Text("-")
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(metrics.cardPadding)
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .girafanaCard()
    }

    private var valueRowHeight: CGFloat {
        ceil(metrics.statValueSize * 1.25)
    }

    @ViewBuilder
    private func sparklineSpace<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        if metrics.prefs.showStatSparklines {
            content()
                .frame(height: metrics.isWide ? 34 : 26)
                .padding(.top, GirafanaSpacing.xxxs)
                .accessibilityHidden(true)
        }
    }

    private func miniSparkline(values: [Double], color: Color) -> some View {
        let minV = values.min() ?? 0
        let maxV = values.max() ?? 1
        let span = max(0.0001, maxV - minV)
        return Chart(Array(values.enumerated()), id: \.offset) { idx, v in
            let normalized = (v - minV) / span
            AreaMark(x: .value("i", idx), y: .value("v", normalized))
                .foregroundStyle(
                    LinearGradient(
                        colors: [color.opacity(0.24), color.opacity(0.0)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
            LineMark(x: .value("i", idx), y: .value("v", normalized))
                .foregroundStyle(color)
                .lineStyle(StrokeStyle(lineWidth: 1.75, lineCap: .round, lineJoin: .round))
        }
        .chartXAxis(.hidden)
        .chartYAxis(.hidden)
        .chartYScale(domain: -0.05...1.1)
    }
}

// MARK: - 2. Radial Arc Gauge Card

struct GaugePanelCard: View, Equatable {
    var pinConfig: PinnedPanelConfig? = nil
    let title: String
    let data: PanelRenderData?
    let metrics: DisplayMetrics
    let isPinned: Bool
    let onTogglePin: () -> Void

    @State private var cardWidth: CGFloat = 340

    nonisolated static func == (lhs: GaugePanelCard, rhs: GaugePanelCard) -> Bool {
        lhs.pinConfig == rhs.pinConfig
            && lhs.title == rhs.title
            && lhs.data == rhs.data
            && lhs.metrics == rhs.metrics
            && lhs.isPinned == rhs.isPinned
    }

    var body: some View {
        VStack(alignment: .leading, spacing: GirafanaSpacing.m) {
            HStack(alignment: .center, spacing: GirafanaSpacing.s) {
                Text(title)
                    .font(.system(size: metrics.cardTitleSize, weight: .semibold))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                PanelPinButton(isPinned: isPinned, panelTitle: title, size: metrics.badgeFontSize, action: onTogglePin)
            }

            switch data {
            case .none:
                GirafanaSpinner(size: 20, lineWidth: 2.25)
                    .frame(maxWidth: .infinity, minHeight: metrics.gaugeDiameter)
            case .gauge(let items):
                let spacing: CGFloat = 14
                let innerWidth = max(120, cardWidth - metrics.cardPadding * 2)
                // Three gauges share one row on a phone too when each still gets room,
                // instead of leaving the third alone on a second row.
                let threeFit = items.count == 3 && (innerWidth - spacing * 2) / 3 >= 90 * metrics.textScale
                let baseCols = threeFit ? 3 : min(items.count, metrics.isWide ? 3 : 2)
                // With larger text the gauges keep their full size and wrap to fewer columns.
                let fitCols = max(1, Int((innerWidth + spacing) / (metrics.gaugeDiameter + 6 + spacing)))
                let colCount = metrics.textScale > 1 ? min(baseCols, fitCols) : baseCols
                let perSlot = (innerWidth - spacing * CGFloat(max(0, colCount - 1))) / CGFloat(max(1, colCount))
                let fittedDiameter = min(metrics.gaugeDiameter, max(68, perSlot - 6))
                let cols = Array(repeating: GridItem(.flexible(), spacing: spacing), count: max(1, colCount))

                LazyVGrid(columns: cols, spacing: spacing) {
                    ForEach(items) { item in
                        radialGauge(item, size: fittedDiameter)
                    }
                }
                .padding(.vertical, GirafanaSpacing.xs)
            case .empty:
                Text("No data")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 80)
            case .error(let msg):
                Text(msg)
                    .font(.caption)
                    .foregroundStyle(.red)
            default:
                EmptyView()
            }
        }
        .padding(metrics.cardPadding)
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .girafanaCard()
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { w in
            guard w > 0, abs(w - cardWidth) > 24 else { return }
            cardWidth = w
        }
    }

    private func radialGauge(_ item: GaugeItem, size: CGFloat) -> some View {
        let color = item.color == .accent ? Color.accentColor : item.color.swiftUIColor
        let stroke = max(8, size * 0.105)
        let arcFraction: CGFloat = 0.72

        return VStack(spacing: GirafanaSpacing.xs) {
            ZStack {
                Circle()
                    .trim(from: 0, to: arcFraction)
                    .stroke(Color.girafanaTertiaryFill, style: StrokeStyle(lineWidth: stroke, lineCap: .round))
                    .rotationEffect(.degrees(140))

                Circle()
                    .trim(from: 0, to: arcFraction * CGFloat(item.fraction))
                    .stroke(color, style: StrokeStyle(lineWidth: stroke, lineCap: .round))
                    .rotationEffect(.degrees(140))

                Text(item.formattedValue)
                    .font(.system(size: round(size * 0.22), weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(color)
                    .minimumScaleFactor(0.6)
                    .lineLimit(1)
                    .padding(.horizontal, stroke + GirafanaSpacing.xxs)
            }
            .frame(width: size, height: size * 0.88)

            if !item.label.isEmpty && item.label != "Value" {
                Text(item.label)
                    .font(.system(size: metrics.chartLegendSize, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - 3. Horizontal Bar Gauge Card

struct BarGaugePanelCard: View, Equatable {
    var pinConfig: PinnedPanelConfig? = nil
    let title: String
    let data: PanelRenderData?
    let metrics: DisplayMetrics
    let isPinned: Bool
    let onTogglePin: () -> Void

    nonisolated static func == (lhs: BarGaugePanelCard, rhs: BarGaugePanelCard) -> Bool {
        lhs.pinConfig == rhs.pinConfig
            && lhs.title == rhs.title
            && lhs.data == rhs.data
            && lhs.metrics == rhs.metrics
            && lhs.isPinned == rhs.isPinned
    }

    var body: some View {
        VStack(alignment: .leading, spacing: GirafanaSpacing.m) {
            HStack(alignment: .center, spacing: GirafanaSpacing.s) {
                Text(title)
                    .font(.system(size: metrics.cardTitleSize, weight: .semibold))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                PanelPinButton(isPinned: isPinned, panelTitle: title, size: metrics.badgeFontSize, action: onTogglePin)
            }

            switch data {
            case .none:
                GirafanaSpinner(size: 20, lineWidth: 2.25)
                    .frame(maxWidth: .infinity, minHeight: 90)
            case .barGauge(let items):
                VStack(spacing: metrics.isWide ? 11 : 9) {
                    ForEach(items) { item in
                        let color = item.color == .accent ? Color.accentColor : item.color.swiftUIColor
                        VStack(alignment: .leading, spacing: GirafanaSpacing.xs) {
                            HStack(spacing: GirafanaSpacing.s) {
                                Text(item.label)
                                    .font(.system(size: metrics.multiStatRowSize, weight: .medium))
                                    .lineLimit(1)
                                Spacer(minLength: 6)
                                Text(item.formattedValue)
                                    .font(.system(size: metrics.multiStatRowSize, weight: .semibold, design: .rounded))
                                    .monospacedDigit()
                                    .foregroundStyle(color)
                            }
                            GeometryReader { geo in
                                ZStack(alignment: .leading) {
                                    Capsule()
                                        .fill(Color.girafanaTertiaryFill)
                                    Capsule()
                                        .fill(
                                            LinearGradient(
                                                colors: [color.opacity(0.75), color],
                                                startPoint: .leading,
                                                endPoint: .trailing
                                            )
                                        )
                                        .frame(width: max(6, geo.size.width * CGFloat(item.fraction)))
                                }
                            }
                            .frame(height: metrics.isWide ? 9 : 7)
                        }
                    }
                }
            case .empty:
                Text("No data")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 70)
            case .error(let msg):
                Text(msg)
                    .font(.caption)
                    .foregroundStyle(.red)
            default:
                EmptyView()
            }
        }
        .padding(metrics.cardPadding)
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .girafanaCard()
    }
}

// MARK: - 4. Pie / Donut Chart Card (Swift Charts SectorMark)

struct PieChartPanelCard: View, Equatable {
    var pinConfig: PinnedPanelConfig? = nil
    let title: String
    let data: PanelRenderData?
    let metrics: DisplayMetrics
    let isPinned: Bool
    let onTogglePin: () -> Void

    @State private var useHorizontalLayout = false

    nonisolated static func == (lhs: PieChartPanelCard, rhs: PieChartPanelCard) -> Bool {
        lhs.pinConfig == rhs.pinConfig
            && lhs.title == rhs.title
            && lhs.data == rhs.data
            && lhs.metrics == rhs.metrics
            && lhs.isPinned == rhs.isPinned
    }

    var body: some View {
        VStack(alignment: .leading, spacing: GirafanaSpacing.m) {
            HStack(alignment: .center, spacing: GirafanaSpacing.s) {
                Text(title)
                    .font(.system(size: metrics.cardTitleSize, weight: .semibold))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                PanelPinButton(isPinned: isPinned, panelTitle: title, size: metrics.badgeFontSize, action: onTogglePin)
            }

            switch data {
            case .none:
                GirafanaSpinner(size: 20, lineWidth: 2.25)
                    .frame(maxWidth: .infinity, minHeight: 160)
            case .pieChart(let slices):
                let total = max(0.0001, slices.reduce(0) { $0 + $1.value })
                let donutSize: CGFloat = useHorizontalLayout ? min(metrics.chartHeight, 175) : 132

                if useHorizontalLayout {
                    HStack(alignment: .center, spacing: GirafanaSpacing.xl) {
                        donutChart(slices: slices, size: donutSize)
                        pieLegend(slices: slices, total: total)
                    }
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                } else {
                    VStack(spacing: GirafanaSpacing.l) {
                        donutChart(slices: slices, size: donutSize)
                        pieLegend(slices: slices, total: total)
                    }
                    .frame(minWidth: 0, maxWidth: .infinity)
                }
            case .empty:
                Text("No data")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 80)
            case .error(let msg):
                Text(msg)
                    .font(.caption)
                    .foregroundStyle(.red)
            default:
                EmptyView()
            }
        }
        .padding(metrics.cardPadding)
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .girafanaCard()
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { w in
            guard w > 0 else { return }
            // Hysteresis band prevents macOS scrollbar width (~15pt) from oscillating layout mode.
            if useHorizontalLayout {
                if w < 430 { useHorizontalLayout = false }
            } else {
                if w >= 480 { useHorizontalLayout = true }
            }
        }
    }

    private func donutChart(slices: [PieSlice], size: CGFloat) -> some View {
        ZStack {
            Chart(Array(slices.enumerated()), id: \.element.id) { idx, slice in
                SectorMark(
                    angle: .value("Share", slice.value),
                    innerRadius: .ratio(0.60),
                    angularInset: 2
                )
                .cornerRadius(GirafanaRadius.chartSector)
                .foregroundStyle(GirafanaChartPalette.color(at: idx))
            }
            .chartLegend(.hidden)
            .frame(width: size, height: size)

            VStack(spacing: GirafanaSpacing.xxxs) {
                Text("\(slices.count)")
                    .font(.system(size: round(size * 0.18), weight: .bold, design: .rounded))
                    .monospacedDigit()
                Text("segments")
                    .font(.system(size: max(9, metrics.chartAxisSize - 1)))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func pieLegend(slices: [PieSlice], total: Double) -> some View {
        VStack(alignment: .leading, spacing: metrics.isWide ? 7 : 6) {
            ForEach(Array(slices.prefix(7).enumerated()), id: \.element.id) { idx, slice in
                let pct = Int((slice.value / total * 100).rounded())
                HStack(spacing: GirafanaSpacing.s) {
                    Circle()
                        .fill(GirafanaChartPalette.color(at: idx))
                        .frame(width: 8, height: 8)
                    Text(slice.label)
                        .font(.system(size: metrics.chartLegendSize, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    Text("\(pct)%")
                        .font(.system(size: metrics.chartLegendSize, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .fixedSize()
                    Text(slice.formattedValue)
                        .font(.system(size: metrics.chartLegendSize, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(.primary)
                        .fixedSize()
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - 5. Time Series Card (Interactive Swift Charts)

struct TimeSeriesPanelCard: View, Equatable {
    let pinConfig: PinnedPanelConfig?
    let title: String
    let data: PanelRenderData?
    let metrics: DisplayMetrics
    let isPinned: Bool
    let customChartHeight: CGFloat?
    let onCommitChartHeight: ((CGFloat?) -> Void)?
    let onTogglePin: () -> Void

    @State private var selectedDate: Date?
    @State private var liveChartHeight: CGFloat?

    init(
        pinConfig: PinnedPanelConfig? = nil,
        title: String,
        data: PanelRenderData?,
        metrics: DisplayMetrics,
        isPinned: Bool,
        initialSelectedDate: Date? = nil,
        customChartHeight: CGFloat? = nil,
        onCommitChartHeight: ((CGFloat?) -> Void)? = nil,
        onTogglePin: @escaping () -> Void
    ) {
        self.pinConfig = pinConfig
        self.title = title
        self.data = data
        self.metrics = metrics
        self.isPinned = isPinned
        self.customChartHeight = customChartHeight
        self.onCommitChartHeight = onCommitChartHeight
        self.onTogglePin = onTogglePin
        _selectedDate = State(initialValue: initialSelectedDate)
    }

    nonisolated static func == (lhs: TimeSeriesPanelCard, rhs: TimeSeriesPanelCard) -> Bool {
        lhs.pinConfig == rhs.pinConfig
            && lhs.title == rhs.title
            && lhs.data == rhs.data
            && lhs.metrics == rhs.metrics
            && lhs.isPinned == rhs.isPinned
            && lhs.customChartHeight == rhs.customChartHeight
    }

    private var effectiveChartHeight: CGFloat {
        liveChartHeight ?? customChartHeight ?? metrics.chartHeight
    }

    private static let scrubTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    private static let scrubDayTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MMM d, HH:mm"
        return f
    }()

    private static let xAxisTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    private static let xAxisDayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MMM d"
        return f
    }()

    var body: some View {
        let resolvedSeries: (lines: [TimeSeriesLine], barStyle: Bool, unit: String?, decimals: Int?)? = {
            if case .timeSeries(let lines, let barStyle, let unit, let decimals) = data {
                return (Array(lines.prefix(10)), barStyle, unit, decimals)
            }
            return nil
        }()
        let snappedDate: Date? = resolvedSeries.flatMap { info in
            selectedDate.flatMap { nearestSampleDate(in: info.lines, to: $0) }
        }
        let headerSingleSeries: (series: TimeSeriesLine, color: Color, valueText: String)? = {
            guard let info = resolvedSeries,
                  info.lines.count == 1,
                  let only = info.lines.first,
                  isSeriesNameRedundant(compactSeriesName(only.name), title: title),
                  let val = valueFor(series: only, at: snappedDate)
            else { return nil }
            let formatted = UnitFormatter.format(value: val, unit: info.unit, decimals: info.decimals).text
            return (only, GirafanaChartPalette.color(at: 0), formatted)
        }()

        VStack(alignment: .leading, spacing: GirafanaSpacing.s) {
            HStack(alignment: .center, spacing: GirafanaSpacing.s) {
                Text(title)
                    .font(.system(size: metrics.cardTitleSize, weight: .semibold))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 6)
                if let single = headerSingleSeries {
                    let isScrubbing = snappedDate != nil
                    HStack(spacing: GirafanaSpacing.xs) {
                        Circle()
                            .fill(single.color)
                            .frame(width: 7, height: 7)
                        Text(single.valueText)
                            .font(.system(size: metrics.badgeFontSize, weight: .semibold).monospacedDigit())
                    }
                    .girafanaPillPadding()
                    .background(
                        isScrubbing ? single.color.opacity(0.14) : Color.girafanaTertiaryFill,
                        in: Capsule()
                    )
                    .overlay(
                        Capsule()
                            .strokeBorder(
                                isScrubbing ? single.color.opacity(0.40) : Color.primary.opacity(0.06),
                                lineWidth: 0.75
                            )
                    )
                    .foregroundStyle(.primary)
                    .fixedSize()
                }
                PanelPinButton(isPinned: isPinned, panelTitle: title, size: metrics.badgeFontSize, action: onTogglePin)
            }

            switch data {
            case .none:
                GirafanaSpinner(size: 20, lineWidth: 2.25)
                    .frame(maxWidth: .infinity, minHeight: effectiveChartHeight)
            case .timeSeries(let lines, let barStyle, let unit, let decimals):
                let visibleLines = Array(lines.prefix(10))
                let isSingleLine = !barStyle && visibleLines.count == 1
                let yAxisSpec = computeYAxisSpec(lines: visibleLines, barStyle: barStyle)
                let xBounds = computeXBounds(lines: visibleLines)
                let xSpan = xBounds.map { $0.upperBound.timeIntervalSince($0.lowerBound) } ?? 0
                let sampleStep = medianSampleStep(in: visibleLines)
                let axisFontSize = max(10, metrics.chartAxisSize - 1)
                let isScrubbing = snappedDate != nil

                if headerSingleSeries == nil && !visibleLines.isEmpty {
                    seriesLegend(
                        lines: visibleLines,
                        unit: unit,
                        decimals: decimals,
                        snappedDate: snappedDate
                    )
                }

                Chart {
                    ForEach(Array(visibleLines.enumerated()), id: \.element.id) { idx, series in
                        let color = GirafanaChartPalette.color(at: idx)
                        ForEach(series.points) { pt in
                            if barStyle {
                                BarMark(
                                    x: .value("Time", pt.date),
                                    y: .value("Value", pt.value)
                                )
                                .foregroundStyle(color)
                                .cornerRadius(GirafanaRadius.chartBar)
                            } else {
                                if isSingleLine {
                                    AreaMark(
                                        x: .value("Time", pt.date),
                                        y: .value("Value", pt.value)
                                    )
                                    .interpolationMethod(.monotone)
                                    .foregroundStyle(
                                        LinearGradient(
                                            stops: [
                                                .init(color: color.opacity(0.20), location: 0.0),
                                                .init(color: color.opacity(0.06), location: 0.55),
                                                .init(color: color.opacity(0.0), location: 1.0),
                                            ],
                                            startPoint: .top,
                                            endPoint: .bottom
                                        )
                                    )
                                }
                                LineMark(
                                    x: .value("Time", pt.date),
                                    y: .value("Value", pt.value),
                                    series: .value("Series", series.id)
                                )
                                .interpolationMethod(.monotone)
                                .foregroundStyle(color)
                                .lineStyle(StrokeStyle(lineWidth: metrics.isWide ? 2.0 : 1.8, lineCap: .round, lineJoin: .round))
                            }
                        }
                    }

                    if let snappedDate {
                        RuleMark(x: .value("Selected", snappedDate))
                            .foregroundStyle(Color.primary.opacity(0.22))
                            .lineStyle(StrokeStyle(lineWidth: 1))

                        if !barStyle {
                            ForEach(Array(visibleLines.enumerated()), id: \.element.id) { idx, series in
                                if let pt = nearestPoint(in: series, to: snappedDate) {
                                    let color = GirafanaChartPalette.color(at: idx)
                                    PointMark(
                                        x: .value("Time", pt.date),
                                        y: .value("Value", pt.value)
                                    )
                                    .symbol {
                                        ZStack {
                                            Circle()
                                                .fill(color.opacity(0.25))
                                                .frame(width: 16, height: 16)
                                            Circle()
                                                .fill(Color.girafanaCardBackground)
                                                .frame(width: 10, height: 10)
                                            Circle()
                                                .fill(color)
                                                .frame(width: 6.5, height: 6.5)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                .chartXSelection(value: $selectedDate)
                .chartLegend(.hidden)
                .modifier(OptionalXDomainModifier(domain: barStyle ? nil : xBounds))
                .modifier(OptionalYDomainModifier(domain: yAxisSpec?.domain))
                .chartYAxis {
                    if let ticks = yAxisSpec?.ticks {
                        AxisMarks(position: .leading, values: ticks) { value in
                            if value.index == 0 {
                                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.75))
                                    .foregroundStyle(Color.primary.opacity(0.14))
                            } else {
                                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                                    .foregroundStyle(Color.primary.opacity(0.07))
                            }
                            AxisValueLabel(horizontalSpacing: 8) {
                                if let num = value.as(Double.self) {
                                    // Ticks pick their own precision; the panel's decimals are for values.
                                    Text(UnitFormatter.format(value: num, unit: unit, decimals: nil).text)
                                        .font(.system(size: axisFontSize))
                                        .monospacedDigit()
                                        .foregroundStyle(Color.girafanaSecondaryText)
                                }
                            }
                        }
                    } else {
                        AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) { value in
                            if value.index == 0 {
                                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.75))
                                    .foregroundStyle(Color.primary.opacity(0.14))
                            } else {
                                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                                    .foregroundStyle(Color.primary.opacity(0.07))
                            }
                            AxisValueLabel(horizontalSpacing: 8) {
                                if let num = value.as(Double.self) {
                                    // Ticks pick their own precision; the panel's decimals are for values.
                                    Text(UnitFormatter.format(value: num, unit: unit, decimals: nil).text)
                                        .font(.system(size: axisFontSize))
                                        .monospacedDigit()
                                        .foregroundStyle(Color.girafanaSecondaryText)
                                }
                            }
                        }
                    }
                }
                .chartXAxis {
                    AxisMarks(preset: .aligned, values: .automatic(desiredCount: metrics.isWide ? 5 : 4)) { value in
                        let date = value.as(Date.self)
                        let scrubTextLen = snappedDate.map {
                            Self.formatScrubDate($0, span: xSpan, sampleStep: sampleStep).count
                        } ?? 5
                        let occlusionFactor: Double = {
                            if scrubTextLen > 8 {
                                return metrics.isWide ? 0.20 : 0.28
                            } else if scrubTextLen > 5 {
                                return metrics.isWide ? 0.145 : 0.22
                            }
                            return metrics.isWide ? 0.105 : 0.17
                        }()
                        let isOccluded: Bool = {
                            guard let date, let snappedDate else { return false }
                            return abs(date.timeIntervalSince(snappedDate)) < max(60, xSpan * occlusionFactor)
                        }()
                        let tickOpacity: Double = isOccluded ? 0 : (isScrubbing ? 0.42 : 1)

                        AxisTick(length: 4, stroke: StrokeStyle(lineWidth: 0.75))
                            .foregroundStyle(Color.primary.opacity(0.18 * tickOpacity))
                        AxisValueLabel(anchor: .top, verticalSpacing: 5) {
                            if let date {
                                Text(Self.formatXAxisDate(date, span: xSpan))
                                    .font(.system(size: axisFontSize))
                                    .monospacedDigit()
                                    .foregroundStyle(Color.girafanaSecondaryText)
                                    .opacity(tickOpacity)
                            }
                        }
                    }
                }
                .chartOverlay { proxy in
                    GeometryReader { geo in
                        if let snappedDate,
                           let plotFrameAnchor = proxy.plotFrame,
                           let xPos = proxy.position(forX: snappedDate)
                        {
                            let plotFrame = geo[plotFrameAnchor]
                            let labelText = Self.formatScrubDate(snappedDate, span: xSpan, sampleStep: sampleStep)
                            let pillFontSize = max(10, axisFontSize)
                            let approxHalfWidth = CGFloat(labelText.count) * pillFontSize * 0.35 + 10
                            let rawX = plotFrame.minX + xPos
                            let clampedX = min(
                                max(rawX, plotFrame.minX + approxHalfWidth),
                                plotFrame.maxX - approxHalfWidth
                            )
                            let pillY = plotFrame.maxY + 4 + 5 + pillFontSize * 0.52

                            Text(labelText)
                                .font(.system(size: pillFontSize, weight: .semibold).monospacedDigit())
                                .foregroundStyle(.primary)
                                .girafanaPillPadding()
                                .background(
                                    Capsule()
                                        .fill(Color.girafanaCardBackground)
                                        .overlay(Capsule().fill(Color.primary.opacity(0.12)))
                                        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.20), lineWidth: 0.75))
                                )
                                .shadow(color: .black.opacity(0.24), radius: 3, y: 1)
                                .fixedSize()
                                .position(x: clampedX, y: pillY)
                        }
                    }
                    .allowsHitTesting(false)
                }
                .padding(.top, GirafanaSpacing.xs)
                .frame(height: effectiveChartHeight + 6)
            case .empty:
                Text("No data in selected range")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 80)
            case .error(let msg):
                Text(msg)
                    .font(.caption)
                    .foregroundStyle(.red)
            default:
                EmptyView()
            }
        }
        .padding(metrics.cardPadding)
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .girafanaCard()
        .overlay(alignment: .bottom) {
            if let onCommitChartHeight {
                ChartHeightResizeHandle(
                    currentHeight: effectiveChartHeight,
                    hasCustomHeight: customChartHeight != nil,
                    onLiveHeightChange: { liveChartHeight = $0 },
                    onCommit: onCommitChartHeight
                )
            }
        }
    }

    @ViewBuilder
    private func seriesLegend(
        lines: [TimeSeriesLine],
        unit: String?,
        decimals: Int?,
        snappedDate: Date?
    ) -> some View {
        let maxNameLen = lines.map { compactSeriesName($0.name).count }.max() ?? 0
        let isScrubbing = snappedDate != nil
        let useCompactChips = lines.count <= 6 && maxNameLen <= 16

        if useCompactChips {
            GirafanaFlowLayout(spacing: GirafanaSpacing.s, lineSpacing: GirafanaSpacing.xs) {
                ForEach(Array(lines.enumerated()), id: \.element.id) { idx, series in
                    let color = GirafanaChartPalette.color(at: idx)
                    let displayValue = valueFor(series: series, at: snappedDate)
                    HStack(spacing: GirafanaSpacing.xs) {
                        Circle()
                            .fill(color)
                            .frame(width: 7, height: 7)
                        Text(compactSeriesName(series.name))
                            .font(.system(size: metrics.chartLegendSize, weight: .medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        if let val = displayValue {
                            Text(UnitFormatter.format(value: val, unit: unit, decimals: decimals).text)
                                .font(.system(size: metrics.chartLegendSize, weight: .semibold).monospacedDigit())
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                        }
                    }
                    .girafanaPillPadding()
                    .background(
                        isScrubbing ? color.opacity(0.14) : Color.girafanaTertiaryFill,
                        in: Capsule()
                    )
                    .overlay(
                        Capsule()
                            .strokeBorder(
                                isScrubbing ? color.opacity(0.38) : Color.primary.opacity(0.06),
                                lineWidth: 0.75
                            )
                    )
                    .fixedSize()
                }
            }
        } else {
            VStack(alignment: .leading, spacing: metrics.isWide ? 6 : 5) {
                ForEach(Array(lines.enumerated()), id: \.element.id) { idx, series in
                    let color = GirafanaChartPalette.color(at: idx)
                    let displayValue = valueFor(series: series, at: snappedDate)
                    HStack(spacing: GirafanaSpacing.xs) {
                        Circle()
                            .fill(color)
                            .frame(width: 7, height: 7)
                        Text(compactSeriesName(series.name))
                            .font(.system(size: metrics.chartLegendSize))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer(minLength: 10)
                        if let val = displayValue {
                            Text(UnitFormatter.format(value: val, unit: unit, decimals: decimals).text)
                                .font(.system(size: metrics.chartLegendSize, weight: .semibold))
                                .monospacedDigit()
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .foregroundStyle(.primary)
                        }
                    }
                }
            }
        }
    }

    private func compactSeriesName(_ raw: String) -> String {
        raw.replacingOccurrences(of: "kb-prd-", with: "")
    }

    private func isSeriesNameRedundant(_ name: String, title: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed.caseInsensitiveCompare("value") == .orderedSame {
            return true
        }
        let lowerTitle = title.lowercased()
        let tokens = trimmed.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { $0.count >= 2 }
        guard !tokens.isEmpty else { return true }
        return tokens.allSatisfy { lowerTitle.contains($0) }
    }

    private func nearestPoint(in series: TimeSeriesLine, to date: Date) -> TimeSeriesPoint? {
        let pts = series.points
        guard !pts.isEmpty else { return nil }
        let target = date.timeIntervalSince1970
        var low = 0
        var high = pts.count - 1
        while low < high {
            let mid = (low + high) >> 1
            if pts[mid].date.timeIntervalSince1970 < target {
                low = mid + 1
            } else {
                high = mid
            }
        }
        if low == 0 { return pts[0] }
        let prev = pts[low - 1]
        let curr = pts[low]
        return abs(prev.date.timeIntervalSince1970 - target) <= abs(curr.date.timeIntervalSince1970 - target) ? prev : curr
    }

    private func nearestSampleDate(in lines: [TimeSeriesLine], to date: Date) -> Date? {
        guard let reference = lines.first(where: { !$0.points.isEmpty }) else { return nil }
        return nearestPoint(in: reference, to: date)?.date
    }

    private func medianSampleStep(in lines: [TimeSeriesLine]) -> TimeInterval? {
        guard let pts = lines.first(where: { $0.points.count >= 2 })?.points else { return nil }
        var deltas: [TimeInterval] = []
        deltas.reserveCapacity(min(pts.count - 1, 20))
        let limit = min(pts.count - 1, 20)
        for i in 0..<limit {
            let d = abs(pts[i + 1].date.timeIntervalSince(pts[i].date))
            if d > 0 { deltas.append(d) }
        }
        guard !deltas.isEmpty else { return nil }
        deltas.sort()
        return deltas[deltas.count / 2]
    }

    private func valueFor(series: TimeSeriesLine, at date: Date?) -> Double? {
        guard let date else { return series.points.last?.value }
        return nearestPoint(in: series, to: date)?.value
    }

    private func computeXBounds(lines: [TimeSeriesLine]) -> ClosedRange<Date>? {
        var minDate: Date?
        var maxDate: Date?
        for series in lines {
            if let first = series.points.first?.date {
                minDate = minDate.map { min($0, first) } ?? first
            }
            if let last = series.points.last?.date {
                maxDate = maxDate.map { max($0, last) } ?? last
            }
        }
        guard let minDate, let maxDate, minDate < maxDate else { return nil }
        return minDate...maxDate
    }

    private struct YAxisSpec {
        let domain: ClosedRange<Double>
        let ticks: [Double]?
    }

    private func computeYAxisSpec(lines: [TimeSeriesLine], barStyle: Bool) -> YAxisSpec? {
        guard !barStyle else { return nil }
        let values = lines.flatMap { $0.points.map(\.value) }.filter(\.isFinite)
        guard let minVal = values.min(), let maxVal = values.max() else { return nil }
        if minVal == 0 && maxVal == 0 {
            return YAxisSpec(domain: 0...1, ticks: [0, 0.5, 1])
        }
        guard minVal >= 0, maxVal > 0 else { return nil }
        if (maxVal - minVal) < 0.0001 {
            let ceiling = niceCeiling(for: maxVal * 1.25)
            return YAxisSpec(domain: 0...ceiling.max, ticks: ceiling.ticks)
        }
        let targetMax = maxVal * 1.05
        let ceiling = niceCeiling(for: targetMax)
        return YAxisSpec(domain: 0...ceiling.max, ticks: ceiling.ticks)
    }

    private func niceCeiling(for targetMax: Double) -> (max: Double, ticks: [Double]) {
        let intervalCount = 3
        let rawStep = targetMax / Double(intervalCount)
        let exponent = floor(log10(max(rawStep, 1e-9)))
        let magnitude = pow(10.0, exponent)
        let normalized = rawStep / magnitude
        let niceBase: Double
        if normalized <= 1.0 { niceBase = 1.0 }
        else if normalized <= 1.5 { niceBase = 1.5 }
        else if normalized <= 2.0 { niceBase = 2.0 }
        else if normalized <= 2.5 { niceBase = 2.5 }
        else if normalized <= 4.0 { niceBase = 4.0 }
        else if normalized <= 5.0 { niceBase = 5.0 }
        else if normalized <= 7.5 { niceBase = 7.5 }
        else { niceBase = 10.0 }
        let step = niceBase * magnitude
        let top = step * Double(intervalCount)
        let ticks = (0...intervalCount).map { Double($0) * step }
        return (top, ticks)
    }

    private static func formatXAxisDate(_ date: Date, span: TimeInterval) -> String {
        if span > 36 * 3600 {
            return xAxisDayFormatter.string(from: date)
        }
        return xAxisTimeFormatter.string(from: date)
    }

    private static func formatScrubDate(_ date: Date, span: TimeInterval, sampleStep: TimeInterval?) -> String {
        if span > 36 * 3600 {
            return scrubDayTimeFormatter.string(from: date)
        }
        if span <= 3600 || (sampleStep ?? 60) < 60 {
            return scrubTimeFormatter.string(from: date)
        }
        return xAxisTimeFormatter.string(from: date)
    }
}

/// Isolated hover/drag resize handle so macOS pointer hover while scrolling never invalidates
/// `TimeSeriesPanelCard`'s Swift Chart layout.
private struct ChartHeightResizeHandle: View {
    let currentHeight: CGFloat
    let hasCustomHeight: Bool
    let onLiveHeightChange: (CGFloat?) -> Void
    let onCommit: (CGFloat?) -> Void

    @State private var isHovering = false
    @State private var dragStartHeight: CGFloat?

    var body: some View {
        let isActive = isHovering || dragStartHeight != nil
        ZStack {
            Capsule()
                .fill(isActive ? Color.accentColor.opacity(0.75) : Color.secondary.opacity(hasCustomHeight ? 0.35 : 0.0))
                .frame(width: isActive ? 42 : 28, height: 3)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 12)
        .contentShape(Rectangle())
        .girafanaRowResizeCursor()
        #if os(macOS)
        .onHover { hovering in
            isHovering = hovering
        }
        #endif
        .onTapGesture(count: 2) {
            dragStartHeight = nil
            onLiveHeightChange(nil)
            onCommit(nil)
        }
        #if !os(tvOS)
        .highPriorityGesture(
            DragGesture(minimumDistance: 2, coordinateSpace: .global)
                .onChanged { value in
                    let base = dragStartHeight ?? currentHeight
                    if dragStartHeight == nil {
                        dragStartHeight = base
                    }
                    let clamped = CGFloat(DashboardLayoutState.clampPanelHeight(Double(base + value.translation.height)))
                    onLiveHeightChange(clamped)
                }
                .onEnded { value in
                    let base = dragStartHeight ?? currentHeight
                    dragStartHeight = nil
                    let final = CGFloat(DashboardLayoutState.clampPanelHeight(Double(base + value.translation.height)))
                    onLiveHeightChange(nil)
                    onCommit(final)
                }
        )
        #endif
        .help("Drag vertically to resize chart height · Double-click to reset")
    }
}

/// Lays chips out left to right and wraps to a new line when the next one does not fit.
struct GirafanaFlowLayout: Layout {
    var spacing: CGFloat = 8
    var lineSpacing: CGFloat = 6

    /// Its ideal size, or, when that is wider than a line, its size at the line's width (so text
    /// in it wraps and the row grows).
    private static func size(of subview: LayoutSubview, maxWidth: CGFloat) -> CGSize {
        let ideal = subview.sizeThatFits(.unspecified)
        guard ideal.width > maxWidth, maxWidth.isFinite else { return ideal }
        return subview.sizeThatFits(ProposedViewSize(width: maxWidth, height: nil))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var maxRowWidth: CGFloat = 0

        for subview in subviews {
            let size = Self.size(of: subview, maxWidth: maxWidth)
            if x > 0 && x + size.width > maxWidth {
                maxRowWidth = max(maxRowWidth, x - spacing)
                x = 0
                y += rowHeight + lineSpacing
                rowHeight = 0
            }
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        maxRowWidth = max(maxRowWidth, max(0, x - spacing))
        return CGSize(width: min(maxWidth, maxRowWidth), height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = Self.size(of: subview, maxWidth: bounds.width)
            if x > bounds.minX && x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + lineSpacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

private struct OptionalXDomainModifier: ViewModifier {
    let domain: ClosedRange<Date>?

    func body(content: Content) -> some View {
        if let domain {
            content.chartXScale(domain: domain)
        } else {
            content
        }
    }
}

private struct OptionalYDomainModifier: ViewModifier {
    let domain: ClosedRange<Double>?

    func body(content: Content) -> some View {
        if let domain {
            content.chartYScale(domain: domain)
        } else {
            content
        }
    }
}

// MARK: - 6. Resizable & Sortable Table Card + Row Inspector

struct TablePanelCard: View {
    let title: String
    let data: PanelRenderData?
    let metrics: DisplayMetrics
    var layout: TablePanelLayout = TablePanelLayout()
    var onUpdateLayout: ((inout TablePanelLayout) -> Void) -> Void = { _ in }
    var onResetLayout: () -> Void = {}
    let onSelectRow: ([String], [String]) -> Void

    @State private var availableWidth: CGFloat = 0
    @State private var resizingColumnIndex: Int?
    @State private var resizingColumnName: String?
    @State private var resizeStartWidth: CGFloat = 0
    @State private var liveResizeWidth: CGFloat?
    @State private var hoveredResizeIndex: Int?
    @State private var hoveredRowIndex: Int?

    var body: some View {
        VStack(alignment: .leading, spacing: GirafanaSpacing.m) {
            HStack(alignment: .center, spacing: GirafanaSpacing.s) {
                Text(title)
                    .font(.system(size: metrics.cardTitleSize, weight: .semibold))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 6)
                if case .table(let columns, let rows) = data, !columns.isEmpty {
                    tableOptionsMenu(columns: columns, rows: rows)
                }
            }

            switch data {
            case .none:
                GirafanaSpinner(size: 20, lineWidth: 2.25)
                    .frame(maxWidth: .infinity, minHeight: 60)
            case .table(let columns, let rows):
                let numericFlags = TableLayoutHelper.detectNumericColumns(columnCount: columns.count, rows: rows)
                let sortedRows = TableLayoutHelper.sortRows(rows, columns: columns, sort: layout.sort)
                let effectiveLimit = layout.rowLimit ?? TablePanelLayout.defaultRowLimit
                let visibleRows = effectiveLimit <= 0 ? sortedRows : Array(sortedRows.prefix(effectiveLimit))
                let resolvedWidths = computeEffectiveWidths(
                    columns: columns,
                    rows: sortedRows,
                    numericFlags: numericFlags
                )
                let totalTableWidth = max(availableWidth, resolvedWidths.reduce(0, +))
                let isHorizontallyScrollable = availableWidth > 0 && resolvedWidths.reduce(0, +) > availableWidth + 2

                ScrollView(.horizontal, showsIndicators: isHorizontallyScrollable) {
                    VStack(alignment: .leading, spacing: 0) {
                        // Header Row
                        HStack(spacing: 0) {
                            ForEach(Array(columns.enumerated()), id: \.offset) { cIdx, col in
                                let isNum = cIdx < numericFlags.count && numericFlags[cIdx]
                                let width = cIdx < resolvedWidths.count ? resolvedWidths[cIdx] : 120
                                columnHeaderCell(
                                    column: col,
                                    index: cIdx,
                                    width: width,
                                    isNumeric: isNum,
                                    allColumns: columns,
                                    allRows: sortedRows,
                                    numericFlags: numericFlags
                                )
                            }
                        }

                        Divider()

                        // Data Rows
                        ForEach(Array(visibleRows.enumerated()), id: \.offset) { rIdx, row in
                            HStack(alignment: layout.wrapText ? .top : .center, spacing: 0) {
                                ForEach(Array(columns.indices), id: \.self) { cIdx in
                                    let rawCell = cIdx < row.count ? row[cIdx] : ""
                                    let isNum = cIdx < numericFlags.count && numericFlags[cIdx]
                                    let width = cIdx < resolvedWidths.count ? resolvedWidths[cIdx] : 120
                                    tableCellView(
                                        TableLayoutHelper.formatCell(rawCell, isNumeric: isNum),
                                        isNumeric: isNum
                                    )
                                    .padding(.leading, cIdx == 0 ? 0 : 10)
                                    .padding(.trailing, 10)
                                    .frame(width: width, alignment: isNum ? .trailing : .leading)
                                }
                            }
                            .padding(.vertical, metrics.isWide ? 9 : 7)
                            .frame(width: totalTableWidth, alignment: .leading)
                            .background(
                                hoveredRowIndex == rIdx
                                    ? Color.girafanaTertiaryFill.opacity(0.45)
                                    : Color.clear,
                                in: .girafanaChip
                            )
                            .contentShape(Rectangle())
                            #if os(macOS)
                            .onHover { hovering in
                                hoveredRowIndex = hovering ? rIdx : (hoveredRowIndex == rIdx ? nil : hoveredRowIndex)
                            }
                            #endif
                            .onTapGesture {
                                onSelectRow(columns, row)
                            }
                            .accessibilityElement(children: .combine)
                            .accessibilityAddTraits(.isButton)
                            .accessibilityAction { onSelectRow(columns, row) }

                            if rIdx < visibleRows.count - 1 {
                                Divider()
                                    .opacity(0.35)
                                    .frame(width: totalTableWidth)
                            }
                        }
                    }
                    .frame(width: totalTableWidth, alignment: .leading)
                    .overlay(alignment: .topLeading) {
                        if let activeIdx = resizingColumnIndex, activeIdx < resolvedWidths.count {
                            let guideX = resolvedWidths.prefix(activeIdx + 1).reduce(0, +)
                            Rectangle()
                                .fill(Color.accentColor.opacity(0.65))
                                .frame(width: 1.5)
                                .offset(x: max(0, guideX - 0.75))
                                .allowsHitTesting(false)
                        }
                    }
                }
                .scrollDisabled(!isHorizontallyScrollable)
                .onGeometryChange(for: CGFloat.self) { proxy in
                    proxy.size.width
                } action: { newWidth in
                    // Hysteresis (> 24pt) prevents macOS scrollbar width (~15pt) from oscillating table layout.
                    guard newWidth > 0, (availableWidth == 0 || abs(newWidth - availableWidth) > 24) else { return }
                    availableWidth = newWidth
                }

                tableFooter(totalRowCount: rows.count, visibleRowCount: visibleRows.count)
            case .empty:
                Text("No rows")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .error(let msg):
                Text(msg)
                    .font(.caption)
                    .foregroundStyle(.red)
            default:
                EmptyView()
            }
        }
        .padding(metrics.cardPadding)
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .girafanaCard()
    }

    private func computeEffectiveWidths(
        columns: [String],
        rows: [[String]],
        numericFlags: [Bool]
    ) -> [CGFloat] {
        var effectiveSaved = layout.columnWidths
        if let resizingName = resizingColumnName, let live = liveResizeWidth {
            effectiveSaved[resizingName] = Double(live)
        }
        return TableLayoutHelper.resolveColumnWidths(
            columns: columns,
            rows: rows,
            numericFlags: numericFlags,
            savedWidths: effectiveSaved,
            availableWidth: availableWidth,
            isWide: metrics.isWide,
            headerFontSize: metrics.tableHeaderSize,
            cellFontSize: metrics.tableCellSize,
            badgeFontSize: metrics.badgeFontSize
        )
    }

    @ViewBuilder
    private func columnHeaderCell(
        column: String,
        index: Int,
        width: CGFloat,
        isNumeric: Bool,
        allColumns: [String],
        allRows: [[String]],
        numericFlags: [Bool]
    ) -> some View {
        let sortDirection: TableSortDirection? = (layout.sort?.columnName == column) ? layout.sort?.direction : nil
        let isResizing = resizingColumnIndex == index
        let isHovered = hoveredResizeIndex == index

        HStack(spacing: GirafanaSpacing.xxs) {
            if isNumeric {
                Spacer(minLength: 0)
            }
            Text(column)
                .font(.system(size: metrics.tableHeaderSize, weight: .semibold))
                .foregroundStyle(sortDirection != nil ? Color.accentColor : .secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            if let sortDirection {
                Image(systemName: sortDirection == .ascending ? "chevron.up" : "chevron.down")
                    .font(.system(size: max(8, metrics.tableHeaderSize - 3), weight: .bold))
                    .foregroundStyle(Color.accentColor)
            }
            if !isNumeric {
                Spacer(minLength: 0)
            }
        }
        .padding(.leading, index == 0 ? 0 : 10)
        .padding(.trailing, 12)
        .padding(.bottom, GirafanaSpacing.s)
        .frame(width: width, alignment: isNumeric ? .trailing : .leading)
        .contentShape(Rectangle())
        .onTapGesture {
            cycleSort(column: column)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityValue(sortDirection == .ascending ? "Sorted ascending" : sortDirection == .descending ? "Sorted descending" : "")
        .accessibilityAction { cycleSort(column: column) }
        .contextMenu {
            Button {
                onUpdateLayout { $0.sort = TableSortState(columnName: column, direction: .ascending) }
            } label: {
                Label("Sort Ascending", systemImage: "arrow.up")
            }
            Button {
                onUpdateLayout { $0.sort = TableSortState(columnName: column, direction: .descending) }
            } label: {
                Label("Sort Descending", systemImage: "arrow.down")
            }
            if layout.sort != nil {
                Button("Clear Sort") {
                    onUpdateLayout { $0.sort = nil }
                }
            }
            Divider()
            Button {
                autoFitColumn(column, index: index, rows: allRows, isNumeric: isNumeric)
            } label: {
                Label("Auto-Fit \"\(column)\"", systemImage: "arrow.left.and.right")
            }
            if layout.columnWidths[column] != nil {
                Button("Reset Column Width") {
                    onUpdateLayout { $0.columnWidths.removeValue(forKey: column) }
                }
            }
            Divider()
            Button {
                autoFitAllColumns(columns: allColumns, rows: allRows, numericFlags: numericFlags)
            } label: {
                Label("Auto-Fit All Columns", systemImage: "arrow.up.left.and.arrow.down.right")
            }
            Toggle("Wrap Cell Text", isOn: Binding(
                get: { layout.wrapText },
                set: { newVal in onUpdateLayout { $0.wrapText = newVal } }
            ))
            if !layout.isDefault {
                Button("Reset Table Layout", role: .destructive) {
                    onResetLayout()
                }
            }
        }
        .overlay(alignment: .trailing) {
            ZStack {
                Capsule()
                    .fill(
                        isResizing || isHovered
                            ? Color.accentColor
                            : Color.secondary.opacity(0.24)
                    )
                    .frame(width: (isResizing || isHovered) ? 2 : 1, height: (isResizing || isHovered) ? 18 : 13)
            }
            .frame(width: metrics.isWide ? 14 : 20, height: 26)
            .padding(.bottom, GirafanaSpacing.xs)
            .contentShape(Rectangle())
            .offset(x: index == allColumns.count - 1 ? 0 : (metrics.isWide ? 5 : 7))
            .girafanaColumnResizeCursor()
            #if os(macOS)
            .onHover { hovering in
                hoveredResizeIndex = hovering ? index : (hoveredResizeIndex == index ? nil : hoveredResizeIndex)
            }
            #endif
            .onTapGesture(count: 2) {
                autoFitColumn(column, index: index, rows: allRows, isNumeric: isNumeric)
            }
            #if !os(tvOS)
            .highPriorityGesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { value in
                        if resizingColumnIndex != index {
                            resizingColumnIndex = index
                            resizingColumnName = column
                            resizeStartWidth = width
                        }
                        let proposed = CGFloat(TablePanelLayout.clampColumnWidth(Double(resizeStartWidth + value.translation.width)))
                        liveResizeWidth = proposed
                    }
                    .onEnded { value in
                        let base = resizingColumnIndex == index ? resizeStartWidth : width
                        let final = TablePanelLayout.clampColumnWidth(Double(base + value.translation.width))
                        resizingColumnIndex = nil
                        resizingColumnName = nil
                        liveResizeWidth = nil
                        onUpdateLayout { $0.columnWidths[column] = final }
                    }
            )
            #endif
            .help("Drag to resize \"\(column)\" · Double-click to auto-fit")
        }
    }

    private func tableOptionsMenu(columns: [String], rows: [[String]]) -> some View {
        let numericFlags = TableLayoutHelper.detectNumericColumns(columnCount: columns.count, rows: rows)
        return Menu {
            Toggle("Wrap Cell Text", isOn: Binding(
                get: { layout.wrapText },
                set: { newVal in onUpdateLayout { $0.wrapText = newVal } }
            ))

            Button {
                autoFitAllColumns(columns: columns, rows: rows, numericFlags: numericFlags)
            } label: {
                Label("Auto-Fit All Columns", systemImage: "arrow.left.and.right")
            }

            Menu("Sort By") {
                Button {
                    onUpdateLayout { $0.sort = nil }
                } label: {
                    HStack {
                        Text("Default Order")
                        if layout.sort == nil { Image(systemName: "checkmark") }
                    }
                }
                Divider()
                ForEach(columns, id: \.self) { col in
                    Button {
                        cycleSort(column: col)
                    } label: {
                        HStack {
                            Text(col)
                            if let sort = layout.sort, sort.columnName == col {
                                Image(systemName: sort.direction == .ascending ? "chevron.up" : "chevron.down")
                            }
                        }
                    }
                }
            }

            if rows.count > TablePanelLayout.defaultRowLimit {
                let currentLimit = layout.rowLimit ?? TablePanelLayout.defaultRowLimit
                Menu("Visible Rows") {
                    ForEach([15, 30, 50, 0], id: \.self) { limit in
                        Button {
                            onUpdateLayout {
                                $0.rowLimit = (limit == TablePanelLayout.defaultRowLimit) ? nil : limit
                            }
                        } label: {
                            HStack {
                                Text(limit == 0 ? "All (\(rows.count))" : "\(limit) Rows")
                                if currentLimit == limit { Image(systemName: "checkmark") }
                            }
                        }
                    }
                }
            }

            if !layout.isDefault {
                Divider()
                if !layout.columnWidths.isEmpty {
                    Button {
                        onUpdateLayout { $0.columnWidths.removeAll() }
                    } label: {
                        Label("Reset Column Widths", systemImage: "arrow.counterclockwise")
                    }
                }
                Button(role: .destructive) {
                    onResetLayout()
                } label: {
                    Label("Reset Table Layout", systemImage: "arrow.uturn.backward")
                }
            }
        } label: {
            Image(systemName: layout.isDefault ? "slider.horizontal.3" : "slider.horizontal.3")
                .font(.system(size: metrics.badgeFontSize))
                .foregroundStyle(layout.isDefault ? .secondary.opacity(0.65) : Color.accentColor)
                .padding(GirafanaSpacing.xxs)
                .girafanaTouchArea()
        }
        .girafanaPlainMenu()
        .help("Table columns, sorting, wrapping, and layout")
        .accessibilityLabel("Table Options")
    }

    @ViewBuilder
    private func tableFooter(totalRowCount: Int, visibleRowCount: Int) -> some View {
        if totalRowCount > 1 || !layout.columnWidths.isEmpty {
            HStack(spacing: GirafanaSpacing.s) {
                if totalRowCount > visibleRowCount {
                    Text("Showing \(visibleRowCount) of \(totalRowCount) rows · Tap any row to inspect")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    Button("Show All") {
                        onUpdateLayout { $0.rowLimit = 0 }
                    }
                    .buttonStyle(.plain)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                } else if totalRowCount > 1 {
                    Text("Tap any row to inspect · Drag column dividers to resize")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func cycleSort(column: String) {
        onUpdateLayout { table in
            if let current = table.sort, current.columnName == column {
                if current.direction == .ascending {
                    table.sort = TableSortState(columnName: column, direction: .descending)
                } else {
                    table.sort = nil
                }
            } else {
                table.sort = TableSortState(columnName: column, direction: .ascending)
            }
        }
    }

    private func autoFitColumn(_ column: String, index: Int, rows: [[String]], isNumeric: Bool) {
        let cells = rows.compactMap { index < $0.count ? $0[index] : nil }
        let fit = TableLayoutHelper.contentFitWidth(
            header: column,
            cells: cells,
            isNumeric: isNumeric,
            headerFontSize: metrics.tableHeaderSize,
            cellFontSize: metrics.tableCellSize,
            badgeFontSize: metrics.badgeFontSize,
            maxWidth: 560
        )
        onUpdateLayout { $0.columnWidths[column] = Double(fit) }
    }

    private func autoFitAllColumns(columns: [String], rows: [[String]], numericFlags: [Bool]) {
        var fitted: [String: Double] = [:]
        for (idx, col) in columns.enumerated() {
            let isNum = idx < numericFlags.count && numericFlags[idx]
            let cells = rows.compactMap { idx < $0.count ? $0[idx] : nil }
            let fit = TableLayoutHelper.contentFitWidth(
                header: col,
                cells: cells,
                isNumeric: isNum,
                headerFontSize: metrics.tableHeaderSize,
                cellFontSize: metrics.tableCellSize,
                badgeFontSize: metrics.badgeFontSize,
                maxWidth: 560
            )
            fitted[col] = Double(fit)
        }
        onUpdateLayout { $0.columnWidths = fitted }
    }

    @ViewBuilder
    private func tableCellView(_ text: String, isNumeric: Bool) -> some View {
        let lower = text.lowercased()
        let badgeColor: Color? = switch lower {
        case "healthy", "ok", "up", "ready", "primary": SemanticColor.green.swiftUIColor
        case "degraded", "warning", "warn", "pending": SemanticColor.orange.swiftUIColor
        case "error", "critical", "down", "failed", "fout": SemanticColor.red.swiftUIColor
        default: nil
        }

        if let badgeColor {
            Text(text)
                .font(.system(size: metrics.badgeFontSize, weight: .semibold))
                .lineLimit(1)
                .girafanaPillPadding()
                .background(badgeColor.opacity(0.15), in: Capsule())
                .foregroundStyle(badgeColor)
        } else {
            Text(text)
                .font(.system(size: metrics.tableCellSize))
                .monospacedDigit()
                .foregroundStyle(.primary)
                .lineLimit(layout.wrapText ? nil : 1)
                .truncationMode(.tail)
                .fixedSize(horizontal: false, vertical: layout.wrapText)
        }
    }
}

struct TableRowDetailSheet: View {
    let inspected: InspectedTableRow
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    var body: some View {
        NavigationStack {
            List {
                ForEach(Array(inspected.columns.enumerated()), id: \.offset) { idx, col in
                    let val = idx < inspected.cells.count ? inspected.cells[idx] : "-"
                    VStack(alignment: .leading, spacing: GirafanaSpacing.xxs) {
                        Text(col)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Text(val)
                            .font(.system(.subheadline, design: val.count > 40 ? .monospaced : .default))
                            .girafanaSelectableText()
                    }
                    .padding(.vertical, GirafanaSpacing.xxxs)
                }
            }
            .girafanaScreen(inspected.panelTitle)
            .toolbar {
                ToolbarItem(placement: .girafanaSheetLeading) {
                    Button(copied ? "Copied" : "Copy") {
                        let summary = zip(inspected.columns, inspected.cells)
                            .map { "\($0): \($1)" }
                            .joined(separator: "\n")
                        GirafanaClipboard.copy(summary)
                        copied = true
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .girafanaSheetEscapeDismiss(dismiss)
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 360)
        #endif
    }
}

// MARK: - 7. Logs Card + Structured Row + Detail Sheet

struct LogsPanelCard: View {
    let title: String
    let data: PanelRenderData?
    let metrics: DisplayMetrics
    let onSelect: (LogEntry) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: GirafanaSpacing.m) {
            Text(title)
                .font(.system(size: metrics.cardTitleSize, weight: .semibold))

            switch data {
            case .none:
                GirafanaSpinner(size: 20, lineWidth: 2.25)
                    .frame(maxWidth: .infinity, minHeight: 80)
            case .logs(let entries):
                LazyVStack(alignment: .leading, spacing: GirafanaSpacing.xs) {
                    ForEach(entries.prefix(40)) { entry in
                        LogRowView(entry: entry, fontSize: metrics.logFontSize)
                            .contentShape(Rectangle())
                            .onTapGesture { onSelect(entry) }
                            .accessibilityElement(children: .combine)
                            .accessibilityAddTraits(.isButton)
                            .accessibilityAction { onSelect(entry) }
                        Divider().opacity(0.35)
                    }
                }
            case .empty:
                Text("No matching log lines")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 50)
            case .error(let msg):
                Text(msg)
                    .font(.caption)
                    .foregroundStyle(.red)
            default:
                EmptyView()
            }
        }
        .padding(metrics.cardPadding)
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .girafanaCard()
    }
}

struct LogRowView: View {
    let entry: LogEntry
    var fontSize: CGFloat = 12
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    var body: some View {
        HStack(alignment: .top, spacing: GirafanaSpacing.s) {
            if entry.level == "error" || entry.level == "warn" {
                Capsule()
                    .fill(entry.levelColor.swiftUIColor)
                    .frame(width: 3)
                    .padding(.vertical, GirafanaSpacing.xxxs)
            }

            VStack(alignment: .leading, spacing: GirafanaSpacing.xxs) {
                HStack(spacing: GirafanaSpacing.xs) {
                    Text(entry.level.uppercased().prefix(3))
                        .font(.system(size: max(10, fontSize - 2), weight: .bold, design: .monospaced))
                        .girafanaPillPadding(.small)
                        .background(entry.levelColor.swiftUIColor.opacity(0.16), in: .girafanaChip)
                        .foregroundStyle(entry.levelColor.swiftUIColor)
                        .accessibilityLabel(entry.levelName)

                    Text(Self.timeFormatter.string(from: entry.timestamp))
                        .font(.system(size: max(11, fontSize - 1), design: .monospaced))
                        .foregroundStyle(Color.girafanaSecondaryText)
                        .lineLimit(1)
                        .fixedSize()

                    if !dynamicTypeSize.isAccessibilitySize {
                        sourceLabels
                    }
                    Spacer(minLength: 0)
                }

                // At the largest text sizes the instance and unit get a line of their own.
                if dynamicTypeSize.isAccessibilitySize, !entry.instance.isEmpty || !entry.unit.isEmpty {
                    GirafanaFlowLayout(spacing: GirafanaSpacing.xs, lineSpacing: GirafanaSpacing.xxxs) {
                        sourceLabels
                    }
                }

                if let structured = entry.structuredSummary {
                    VStack(alignment: .leading, spacing: GirafanaSpacing.xxs) {
                        Text(structured.headline)
                            .font(.system(size: fontSize + 1, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.primary)
                            .lineLimit(2)

                        if !structured.pairs.isEmpty {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: GirafanaSpacing.xs) {
                                    ForEach(structured.pairs) { pair in
                                        HStack(spacing: GirafanaSpacing.xxxs) {
                                            Text("\(pair.key)=")
                                                .foregroundStyle(Color.girafanaSecondaryText)
                                            Text(pair.value)
                                                .foregroundStyle(.primary)
                                        }
                                        .font(.system(size: max(11, fontSize - 1), design: .monospaced))
                                        .girafanaPillPadding(.small)
                                        .background(Color.girafanaTertiaryFill, in: .girafanaChip)
                                    }
                                }
                            }
                            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                            .girafanaTrailingFade()
                            .clipped()
                        }
                    }
                } else {
                    Text(entry.line.trimmingCharacters(in: .whitespacesAndNewlines))
                        .font(.system(size: fontSize, design: .monospaced))
                        .foregroundStyle(.primary)
                        .lineLimit(3)
                }
            }
        }
        .padding(.vertical, GirafanaSpacing.xxs)
    }

    @ViewBuilder
    private var sourceLabels: some View {
        if !entry.instance.isEmpty {
            Text(entry.instance.replacingOccurrences(of: "kb-prd-", with: ""))
                .font(.system(size: max(11, fontSize - 1), weight: .medium, design: .monospaced))
                .foregroundStyle(Color.girafanaSecondaryText)
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? 3 : 1)
        }

        if !entry.unit.isEmpty {
            Text(entry.unit)
                .font(.system(size: max(11, fontSize - 1), weight: .medium, design: .monospaced))
                .foregroundStyle(Color.accentColor)
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? 3 : 1)
        }
    }
}

/// A log line's message and metadata: the same in the iPhone sheet and the iPad and Mac inspector.
struct LogEntryDetailList: View {
    let entry: LogEntry

    var body: some View {
        Form {
            Section("Message") {
                Text(entry.prettyJSON ?? entry.line)
                    .font(.system(.footnote, design: .monospaced))
                    .girafanaSelectableText()
            }

            Section("Metadata") {
                row("Timestamp", entry.timestamp.formatted(date: .numeric, time: .standard))
                row("Level", entry.levelName)
                ForEach(entry.labels.sorted(by: { $0.key < $1.key }), id: \.key) { k, v in
                    if k != "level" {
                        row(k, v)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    /// A label and its value, the value in the readable secondary colour.
    private func row(_ label: String, _ value: String) -> some View {
        LabeledContent {
            Text(value)
                .foregroundStyle(Color.girafanaSecondaryText)
        } label: {
            Text(label)
        }
    }
}

struct LogDetailSheet: View {
    let entry: LogEntry
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    var body: some View {
        NavigationStack {
            LogEntryDetailList(entry: entry)
            .girafanaScreen(entry.unit.isEmpty ? "Log Entry" : entry.unit)
            .toolbar {
                ToolbarItem(placement: .girafanaSheetLeading) {
                    Button(copied ? "Copied" : "Copy") {
                        GirafanaClipboard.copy(entry.prettyJSON ?? entry.line)
                        copied = true
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .girafanaSheetEscapeDismiss(dismiss)
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 420)
        #endif
    }
}

/// The pin on every panel card: pins the panel to a Home Screen widget. Small to look at, but
/// a full 44 pt to tap on iPhone and iPad, and named for VoiceOver.
struct PanelPinButton: View {
    let isPinned: Bool
    let panelTitle: String
    let size: CGFloat
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: isPinned ? "pin.fill" : "pin")
                .font(.system(size: size, weight: .medium))
                .foregroundStyle(isPinned ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
                #if os(iOS)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
                .padding(-13)
                #else
                .padding(GirafanaSpacing.xxs)
                .contentShape(Rectangle())
                #endif
        }
        .buttonStyle(.plain)
        .girafanaHiddenOnTV()
        .sensoryFeedback(.selection, trigger: isPinned)
        .accessibilityLabel(isPinned ? "Unpin \(panelTitle) from Widgets" : "Pin \(panelTitle) to Widgets")
        .help(isPinned ? "Unpin from widgets" : "Pin to widgets")
    }
}
