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
    func girafanaTVPanelFocus(cornerRadius: CGFloat = 16) -> some View {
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
    /// On a scroll view: while `isActive`, a dashboard taller than the screen moves down by
    /// itself so that its end is on screen before the wallboard switches (`secondsLeft`), then
    /// starts again from the top if the same dashboard stays up. Only on Apple TV, where a
    /// rotating wallboard has nobody at the remote.
    @ViewBuilder
    func girafanaWallboardAutoScroll(
        _ mode: WallboardScroll,
        isActive: Bool,
        cycleSeconds: Int,
        secondsLeft: @escaping @MainActor () -> Int
    ) -> some View {
        #if os(tvOS)
        modifier(TVWallboardAutoScroll(mode: mode, isActive: isActive, cycleSeconds: cycleSeconds, secondsLeft: secondsLeft))
        #else
        self
        #endif
    }
}

#if os(tvOS)
private struct TVWallboardAutoScroll: ViewModifier {
    let mode: WallboardScroll
    let isActive: Bool
    let cycleSeconds: Int
    let secondsLeft: @MainActor () -> Int

    @State private var position = ScrollPosition(edge: .top)
    /// How far the content reaches below the screen, and how tall the screen part is.
    @State private var overflow: CGFloat = 0
    @State private var viewport: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// How long the top and the end each stand still.
    private static let hold: Double = 4
    /// Smooth scrolling is a chain of short straight moves, so a dashboard that grows while its
    /// panels load is still followed to its end.
    private static let segment: Double = 1
    /// Less than this below the screen isn't worth moving for.
    private static let worthScrolling: CGFloat = 40

    private var scrolls: Bool {
        isActive && mode != .off && overflow > Self.worthScrolling
    }

    func body(content: Content) -> some View {
        content
            .scrollPosition($position)
            .onScrollGeometryChange(for: [CGFloat].self) { geometry in
                [
                    max(0, geometry.contentSize.height + geometry.contentInsets.top + geometry.contentInsets.bottom - geometry.containerSize.height),
                    geometry.containerSize.height
                ]
            } action: { _, new in
                overflow = new[0]
                viewport = new[1]
            }
            .task(id: scrolls) {
                guard scrolls else { return }
                await run()
            }
    }

    private func run() async {
        // The first pass has what's left of this dashboard's turn; a dashboard that stays up
        // (the only one, or paused and resumed) gets whole turns after that.
        var turn = Double(max(1, secondsLeft()))
        while !Task.isCancelled {
            position.scrollTo(edge: .top)
            // Reduce Motion: no long glide, only the short moves between stops.
            if mode == .steps || reduceMotion {
                await stepDown(over: turn)
            } else {
                await glideDown(over: turn)
            }
            guard await sleep(Self.hold) else { return }
            withAnimation(.easeInOut(duration: 1)) { position.scrollTo(edge: .top) }
            guard await sleep(1) else { return }
            turn = Double(max(1, cycleSeconds))
        }
    }

    /// Top, a steady move down, end: timed so the end stands still before the turn is over.
    private func glideDown(over turn: Double) async {
        let hold = min(Self.hold, turn / 5)
        guard await sleep(hold) else { return }
        var timeLeft = max(Self.segment, turn - 2 * hold)
        var y: CGFloat = 0
        while !Task.isCancelled, y < overflow - 1 {
            let step = min(Self.segment, timeLeft)
            y = min(overflow, y + (overflow - y) * step / timeLeft)
            withAnimation(.linear(duration: step)) { position.scrollTo(y: y) }
            guard await sleep(step) else { return }
            timeLeft = max(Self.segment, timeLeft - step)
        }
    }

    /// Stops of most of a screen each, shared evenly over the turn but never shorter than a
    /// moment to read.
    private func stepDown(over turn: Double) async {
        let stride = max(200, viewport * 0.8)
        var y: CGFloat = 0
        while !Task.isCancelled, y < overflow - 1 {
            let stops = (overflow / stride).rounded(.up) + 1
            guard await sleep(max(Self.hold, turn / stops)) else { return }
            y = min(overflow, y + stride)
            withAnimation(.easeInOut(duration: 1)) { position.scrollTo(y: y) }
        }
    }

    /// False when the task was cancelled meanwhile.
    private func sleep(_ seconds: Double) async -> Bool {
        do {
            try await Task.sleep(for: .seconds(seconds))
            return true
        } catch {
            return false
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
