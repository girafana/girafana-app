import Foundation
import SwiftUI

#if os(iOS) || os(tvOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

// MARK: - Cross-Platform Semantic Colors

public extension Color {
    static var girafanaGroupedBackground: Color {
        #if os(iOS)
        Color(uiColor: .systemGroupedBackground)
        #elseif os(macOS)
        Color(nsColor: .windowBackgroundColor)
        #elseif os(tvOS)
        tvColor(light: 0.92, dark: 0.06)
        #endif
    }

    static var girafanaCardBackground: Color {
        #if os(iOS)
        Color(uiColor: .secondarySystemGroupedBackground)
        #elseif os(macOS)
        Color(nsColor: .controlBackgroundColor)
        #elseif os(tvOS)
        tvColor(light: 1.0, dark: 0.13)
        #endif
    }

    static var girafanaSubtleBackground: Color {
        #if os(iOS)
        Color(uiColor: .tertiarySystemGroupedBackground)
        #elseif os(macOS)
        Color(nsColor: .underPageBackgroundColor)
        #elseif os(tvOS)
        tvColor(light: 0.96, dark: 0.18)
        #endif
    }

    static var girafanaTertiaryFill: Color {
        #if os(iOS)
        Color(uiColor: .tertiarySystemFill)
        #elseif os(macOS)
        Color(nsColor: .quaternaryLabelColor).opacity(0.28)
        #elseif os(tvOS)
        Color.gray.opacity(0.22)
        #endif
    }

    static var girafanaSecondaryFill: Color {
        #if os(iOS)
        Color(uiColor: .secondarySystemFill)
        #elseif os(macOS)
        Color(nsColor: .quaternaryLabelColor).opacity(0.40)
        #elseif os(tvOS)
        Color.gray.opacity(0.32)
        #endif
    }

    #if os(tvOS)
    /// tvOS has no grouped background colors; these follow the TV's light or dark appearance.
    private static func tvColor(light: CGFloat, dark: CGFloat) -> Color {
        Color(uiColor: UIColor { traits in
            UIColor(white: traits.userInterfaceStyle == .dark ? dark : light, alpha: 1)
        })
    }
    #endif
}

// MARK: - Cross-Platform Clipboard & System Utilities

@MainActor
public enum GirafanaClipboard {
    public static func copy(_ string: String) {
        #if os(iOS)
        UIPasteboard.general.string = string
        #elseif os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
        #else
        _ = string
        #endif
    }

    public static func read() -> String? {
        #if os(iOS)
        UIPasteboard.general.string
        #elseif os(macOS)
        NSPasteboard.general.string(forType: .string)
        #else
        nil
        #endif
    }
}

// MARK: - Cross-Platform Toolbar Placements & View Modifiers

public extension ToolbarItemPlacement {
    static var girafanaTrailing: ToolbarItemPlacement {
        #if os(iOS)
        .topBarTrailing
        #else
        .primaryAction
        #endif
    }

    static var girafanaLeading: ToolbarItemPlacement {
        #if os(iOS)
        .topBarLeading
        #else
        .cancellationAction
        #endif
    }

    /// Leading auxiliary placement for modal sheets that renders on macOS without binding Escape.
    static var girafanaSheetLeading: ToolbarItemPlacement {
        #if os(iOS)
        .topBarLeading
        #else
        .destructiveAction
        #endif
    }
}

public extension View {
    @ViewBuilder
    func girafanaInlineTitle() -> some View {
        #if os(iOS)
        self.navigationBarTitleDisplayMode(.inline)
        #else
        self
        #endif
    }

    @ViewBuilder
    func girafanaURLInput() -> some View {
        #if os(iOS)
        self
            .keyboardType(.URL)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
        #else
        self.autocorrectionDisabled()
        #endif
    }

    @ViewBuilder
    func girafanaCodeInput() -> some View {
        #if os(iOS)
        self
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
        #else
        self.autocorrectionDisabled()
        #endif
    }

    @ViewBuilder
    func girafanaDismissKeyboardOnScroll() -> some View {
        #if os(iOS)
        self.scrollDismissesKeyboard(.interactively)
        #else
        self
        #endif
    }

    /// Before iOS 26 an open dashboard hides the iPhone tab bar for room. From iOS 26 the tab
    /// bar stays and shrinks while scrolling (`girafanaMinimizingTabBar`), as the system does.
    @ViewBuilder
    func girafanaHideCompactTabBar(isCompact: Bool) -> some View {
        #if os(iOS)
        if #available(iOS 26.0, *) {
            self
        } else {
            self.toolbar(isCompact ? .hidden : .automatic, for: .tabBar)
        }
        #else
        self
        #endif
    }

    @ViewBuilder
    func girafanaMinimizingTabBar() -> some View {
        #if os(iOS)
        if #available(iOS 26.0, *) {
            self.tabBarMinimizeBehavior(.onScrollDown)
        } else {
            self
        }
        #else
        self
        #endif
    }

    @ViewBuilder
    func girafanaGroupedFormStyle() -> some View {
        #if os(macOS)
        self.formStyle(.grouped)
        #else
        self
        #endif
    }

    @ViewBuilder
    func girafanaPlainMenu() -> some View {
        #if os(macOS)
        self
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
        #else
        self
            .buttonStyle(.plain)
        #endif
    }

    /// Enables Escape-key dismissal for macOS sheets that only expose a `.confirmationAction` button.
    @ViewBuilder
    func girafanaSheetEscapeDismiss(_ dismiss: DismissAction) -> some View {
        #if os(macOS)
        self.background {
            Button("") { dismiss() }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
                .frame(width: 1, height: 1)
                .opacity(0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        #else
        self
        #endif
    }

    /// Leaves out controls that mean nothing on a wallboard, like pinning a panel to a widget.
    @ViewBuilder
    func girafanaHiddenOnTV() -> some View {
        #if os(tvOS)
        EmptyView()
        #else
        self
        #endif
    }

    /// Lets people select and copy the text. Apple TV has no text selection.
    @ViewBuilder
    func girafanaSelectableText() -> some View {
        #if os(tvOS)
        self
        #else
        self.textSelection(.enabled)
        #endif
    }

    @ViewBuilder
    func girafanaColumnResizeCursor() -> some View {
        #if os(macOS)
        self.pointerStyle(.columnResize)
        #else
        self
        #endif
    }

    @ViewBuilder
    func girafanaRowResizeCursor() -> some View {
        #if os(macOS)
        self.pointerStyle(.rowResize)
        #else
        self
        #endif
    }
}

// MARK: - Apple TV Panel Focus

public extension View {
    /// On Apple TV the remote moves focus, and a scroll view only scrolls to focused views, so
    /// each dashboard panel takes focus. Elsewhere this does nothing.
    @ViewBuilder
    func girafanaTVPanelFocus(cornerRadius: CGFloat = GirafanaRadius.card) -> some View {
        #if os(tvOS)
        modifier(TVPanelFocusModifier(cornerRadius: cornerRadius))
        #else
        self
        #endif
    }
}

extension EnvironmentValues {
    /// Whether dashboard panels take focus on Apple TV. A rotating wallboard turns it off, so the
    /// remote's swipes switch dashboards instead of moving between panels.
    @Entry var girafanaPanelFocusEnabled: Bool = true
}

// MARK: - Apple TV Wallboard Scrolling

public extension View {
    /// On a scroll view: while a rotating wallboard's turn counts down to `deadline`, a
    /// dashboard taller than the screen moves down by itself so that its end is on screen
    /// before the wallboard switches, and starts again from the top with every new `turn`,
    /// also when the same dashboard stays up. A nil deadline (paused, not rotating) keeps it
    /// where it is. Only on Apple TV, where a rotating wallboard has nobody at the remote.
    @ViewBuilder
    func girafanaWallboardAutoScroll(
        _ mode: WallboardScroll,
        deadline: ContinuousClock.Instant?,
        turn: Int,
        cycleSeconds: Int
    ) -> some View {
        #if os(tvOS)
        modifier(TVWallboardAutoScroll(mode: mode, deadline: deadline, turn: turn, cycleSeconds: cycleSeconds))
        #else
        self
        #endif
    }
}

#if os(tvOS)
private struct TVWallboardAutoScroll: ViewModifier {
    let mode: WallboardScroll
    let deadline: ContinuousClock.Instant?
    let turn: Int
    let cycleSeconds: Int

    @State private var position = ScrollPosition(edge: .top)
    /// How far the content reaches below the screen, and how tall the screen part is.
    @State private var overflow: CGFloat = 0
    @State private var viewport: CGFloat = 0
    /// How far down it has moved, and in which turn: a pause keeps its place, a new turn starts
    /// from the top and stands still there until `topHoldEnds`.
    @State private var y: CGFloat = 0
    @State private var shownTurn: Int?
    @State private var topHoldEnds: ContinuousClock.Instant?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Less than this below the screen isn't worth moving for.
    private static let worthScrolling: CGFloat = 40

    /// Everything a schedule is made from. When any of it changes (a new turn, a pause, a
    /// panel that grew) the moves still to come are scheduled again from where it stands.
    private struct Run: Equatable {
        var deadline: ContinuousClock.Instant?
        var turn: Int
        var stepping: Bool
        var overflow: CGFloat
        var viewport: CGFloat
    }

    private var current: Run? {
        guard mode != .off, let deadline, overflow > Self.worthScrolling else { return nil }
        // Reduce Motion: no long glide, only the short moves between stops.
        return Run(deadline: deadline, turn: turn, stepping: mode == .steps || reduceMotion, overflow: overflow, viewport: viewport)
    }

    func body(content: Content) -> some View {
        content
            .scrollPosition($position)
            .onScrollGeometryChange(for: [CGFloat].self) { geometry in
                [
                    max(0, geometry.contentSize.height + geometry.contentInsets.top + geometry.contentInsets.bottom - geometry.containerSize.height).rounded(),
                    geometry.containerSize.height.rounded()
                ]
            } action: { _, new in
                overflow = new[0]
                viewport = new[1]
            }
            .task(id: current) {
                if let current, let deadline = current.deadline {
                    await run(current, until: deadline)
                }
            }
    }

    /// Makes the schedule for what's left of the turn and follows it. Every move starts at its
    /// own time before the deadline, however late this got going, and none runs past it.
    private func run(_ run: Run, until deadline: ContinuousClock.Instant) async {
        let clock = ContinuousClock()
        func timeLeft() -> Double {
            let left = clock.now.duration(to: deadline)
            return Double(left.components.seconds) + Double(left.components.attoseconds) / 1e18
        }
        let turnSeconds = Double(max(1, cycleSeconds))

        if shownTurn != run.turn {
            shownTurn = run.turn
            let back = y > 1 ? WallboardScrollTiming.clipped(WallboardScrollTiming.moveSeconds, timeLeft: timeLeft()) : 0
            y = 0
            if back > 0 {
                withAnimation(.easeInOut(duration: back)) { position.scrollTo(edge: .top) }
            } else {
                position.scrollTo(edge: .top)
            }
            // Stepping stands still at the top anyway, before its first move.
            let hold = run.stepping ? 0 : WallboardScrollTiming.hold(turn: turnSeconds)
            topHoldEnds = clock.now.advanced(by: .seconds(back + hold))
        }

        let made = clock.now
        let left = timeLeft()
        let topHold = topHoldEnds.map { made.duration(to: $0) }.map {
            Double($0.components.seconds) + Double($0.components.attoseconds) / 1e18
        } ?? 0
        let moves = WallboardScrollTiming.schedule(
            stepping: run.stepping,
            timeLeft: left,
            turn: turnSeconds,
            topHold: topHold,
            from: y,
            to: run.overflow,
            viewport: run.viewport
        )
        for move in moves {
            do {
                try await Task.sleep(until: made.advanced(by: .seconds(move.start)), clock: clock)
            } catch {
                return
            }
            let remaining = timeLeft()
            guard remaining > 0 else { return }
            let seconds = WallboardScrollTiming.clipped(move.seconds, timeLeft: remaining)
            y = move.to
            if seconds > 0 {
                withAnimation(run.stepping ? .easeInOut(duration: seconds) : .linear(duration: seconds)) {
                    position.scrollTo(y: move.to)
                }
            } else {
                position.scrollTo(y: move.to)
            }
        }
    }
}

private struct TVPanelFocusModifier: ViewModifier {
    let cornerRadius: CGFloat
    @Environment(\.girafanaPanelFocusEnabled) private var isEnabled
    @FocusState private var isFocused: Bool

    func body(content: Content) -> some View {
        content
            .focusable(isEnabled)
            .focused($isFocused)
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(Color.accentColor, lineWidth: isFocused ? 4 : 0)
            }
            .scaleEffect(isFocused ? 1.02 : 1)
            .shadow(color: .black.opacity(isFocused ? 0.35 : 0), radius: 18, y: 10)
            .animation(.easeOut(duration: 0.15), value: isFocused)
    }
}
#endif

// MARK: - Resizable Split Pane Divider

public struct GirafanaSplitDivider: View {
    public let currentWidth: CGFloat
    public let range: ClosedRange<CGFloat>
    public let isTrailingPane: Bool
    /// What VoiceOver calls it: the pane whose width it sets, e.g. "Inspector Width".
    public let accessibilityName: String
    public let onLiveWidthChange: (CGFloat?) -> Void
    public let onCommitWidth: (CGFloat) -> Void
    public let onResetWidth: () -> Void

    @State private var isHovering = false
    @State private var dragStartWidth: CGFloat?

    public init(
        currentWidth: CGFloat,
        range: ClosedRange<CGFloat>,
        isTrailingPane: Bool = false,
        accessibilityName: String,
        onLiveWidthChange: @escaping (CGFloat?) -> Void,
        onCommitWidth: @escaping (CGFloat) -> Void,
        onResetWidth: @escaping () -> Void
    ) {
        self.currentWidth = currentWidth
        self.range = range
        self.isTrailingPane = isTrailingPane
        self.accessibilityName = accessibilityName
        self.onLiveWidthChange = onLiveWidthChange
        self.onCommitWidth = onCommitWidth
        self.onResetWidth = onResetWidth
    }

    private var isActive: Bool {
        isHovering || dragStartWidth != nil
    }

    /// Whether the window leaves room to move the divider at all.
    private var canResize: Bool {
        range.upperBound > range.lowerBound
    }

    public var body: some View {
        if canResize {
            handle
        } else {
            // No room to move: a plain separator, with nothing to drag or adjust.
            Rectangle()
                .fill(Color.secondary.opacity(0.20))
                .frame(width: 1)
                .frame(width: 9)
                .frame(maxHeight: .infinity)
                .accessibilityHidden(true)
        }
    }

    private var handle: some View {
        ZStack {
            Rectangle()
                .fill(isActive ? Color.accentColor.opacity(0.65) : Color.secondary.opacity(0.20))
                .frame(width: isActive ? 2 : 1)
        }
        .frame(width: 9)
        .frame(maxHeight: .infinity)
        #if os(iOS)
        // A finger-sized grab area without moving the panes apart.
        .padding(.horizontal, 8)
        .contentShape(Rectangle())
        .padding(.horizontal, -8)
        #else
        .contentShape(Rectangle())
        #endif
        .girafanaColumnResizeCursor()
        #if os(macOS)
        .onHover { hovering in
            isHovering = hovering
        }
        #endif
        .onTapGesture(count: 2) {
            onLiveWidthChange(nil)
            onResetWidth()
        }
        #if !os(tvOS)
        .highPriorityGesture(
            DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { value in
                    let base = dragStartWidth ?? currentWidth
                    if dragStartWidth == nil {
                        dragStartWidth = base
                    }
                    let delta = isTrailingPane ? -value.translation.width : value.translation.width
                    let proposed = min(range.upperBound, max(range.lowerBound, (base + delta).rounded()))
                    onLiveWidthChange(proposed)
                }
                .onEnded { value in
                    let base = dragStartWidth ?? currentWidth
                    dragStartWidth = nil
                    let delta = isTrailingPane ? -value.translation.width : value.translation.width
                    let final = min(range.upperBound, max(range.lowerBound, (base + delta).rounded()))
                    onLiveWidthChange(nil)
                    // Save only a width the divider really moved to.
                    if final != base { onCommitWidth(final) }
                }
        )
        #endif
        .help("Drag to resize · Double-click to reset")
        // VoiceOver and Full Keyboard Access: an adjustable width, with a reset action.
        .accessibilityElement()
        .accessibilityLabel(accessibilityName)
        .accessibilityValue("\(Int(currentWidth)) points")
        .accessibilityAdjustableAction { direction in
            // Swiping up makes the pane wider, whichever side of the divider it is on.
            let step: CGFloat = 20
            let proposed: CGFloat
            switch direction {
            case .increment: proposed = currentWidth + step
            case .decrement: proposed = currentWidth - step
            @unknown default: return
            }
            let clamped = min(range.upperBound, max(range.lowerBound, proposed))
            guard clamped != currentWidth else { return }
            onCommitWidth(clamped)
        }
        .accessibilityAction(named: "Reset Width") {
            onLiveWidthChange(nil)
            onResetWidth()
        }
    }
}

// MARK: - Smooth Ring Spinner & Toolbar Refresh Button

public struct GirafanaSpinner: View {
    public var size: CGFloat
    public var lineWidth: CGFloat?
    public var tint: Color

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isRotating = false

    public init(
        size: CGFloat = 18,
        lineWidth: CGFloat? = nil,
        tint: Color = .accentColor
    ) {
        self.size = size
        self.lineWidth = lineWidth
        self.tint = tint
    }

    private var strokeWidth: CGFloat {
        lineWidth ?? max(1.75, (size * 0.13).rounded(.toNearestOrAwayFromZero))
    }

    public var body: some View {
        let span: CGFloat = 0.62
        ZStack {
            Circle()
                .stroke(tint.opacity(0.16), lineWidth: strokeWidth)

            Circle()
                .trim(from: 0, to: span)
                .stroke(
                    AngularGradient(
                        stops: [
                            .init(color: tint.opacity(0.0), location: 0.0),
                            .init(color: tint.opacity(0.22), location: span * 0.35),
                            .init(color: tint.opacity(0.75), location: span * 0.78),
                            .init(color: tint, location: span),
                            .init(color: tint, location: min(0.95, span + 0.08)),
                            .init(color: tint.opacity(0.0), location: 1.0)
                        ],
                        center: .center
                    ),
                    style: StrokeStyle(lineWidth: strokeWidth, lineCap: .round)
                )
                .rotationEffect(.degrees(isRotating ? 360 : 0))
                .animation(
                    isRotating
                        ? .linear(duration: 0.85).repeatForever(autoreverses: false)
                        : .default,
                    value: isRotating
                )
        }
        .padding(strokeWidth / 2)
        .frame(width: size, height: size)
        .onAppear {
            if !reduceMotion {
                isRotating = true
            }
        }
        .onDisappear {
            isRotating = false
        }
        .onChange(of: reduceMotion) { _, reduced in
            isRotating = !reduced
        }
        .accessibilityLabel("Loading")
    }
}

public struct GirafanaLoadingView: View {
    public let title: String
    public var size: CGFloat

    public init(_ title: String, size: CGFloat = 24) {
        self.title = title
        self.size = size
    }

    public var body: some View {
        VStack(spacing: 12) {
            GirafanaSpinner(size: size)
            Text(title)
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }
}

public struct GirafanaRefreshButton: View {
    public let isLoading: Bool
    public let helpText: String
    public let restartsWhileLoading: Bool
    public let action: () -> Void

    /// `restartsWhileLoading`: a tap while loading starts over (with the person's latest settings)
    /// instead of being ignored.
    public init(
        isLoading: Bool,
        restartsWhileLoading: Bool = false,
        help: String = "Refresh",
        action: @escaping () -> Void
    ) {
        self.isLoading = isLoading
        self.restartsWhileLoading = restartsWhileLoading
        self.helpText = help
        self.action = action
    }

    public var body: some View {
        Button {
            guard restartsWhileLoading || !isLoading else { return }
            action()
        } label: {
            ZStack {
                if isLoading {
                    GirafanaSpinner(size: 14, lineWidth: 2, tint: .accentColor)
                        .transition(.scale(scale: 0.72).combined(with: .opacity))
                } else {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 13.5, weight: .medium))
                        .transition(.scale(scale: 0.72).combined(with: .opacity))
                }
            }
            .frame(width: 16, height: 16)
            .animation(.easeInOut(duration: 0.18), value: isLoading)
        }
        .help(helpText)
        .accessibilityLabel(isLoading ? "Refreshing" : helpText)
    }
}

extension EnvironmentValues {
    /// True under the tab bar (iPhone, or iPad in a narrow window); false beside the sidebar.
    @Entry var girafanaUsesTabBar = false
}
