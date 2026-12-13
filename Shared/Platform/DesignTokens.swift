import SwiftUI

// MARK: - Design tokens
//
// One set of shapes, spacing and headers for every screen, so cards, banners, panels and the
// system's own grouped lists look like one family on each platform.
//
// - Spacing: one scale (`GirafanaSpacing.xxxs` … `.huge`) and the named roles built from it
//   (page margin, card padding, gap between cards). Apple TV has its own, larger scale
//   (`GirafanaTVSpacing`), seen from across the room.
// - Radius: `GirafanaRadius` (card, inset, tile, chip, the app icon's shape, chart marks).
//   Pills and badges use `Capsule()`, thin accent bars too.
// - Headers: a top-level screen uses `girafanaTabRoot(_:)` (Girafana/Components/TabRoot.swift);
//   every pushed screen and sheet uses `girafanaScreen(_:)`: its title, always inline.

public enum GirafanaRadius {
    /// Cards, banners and dashboard panels. Matches the corners of the system's inset-grouped
    /// list sections, so a custom card next to a `List` or `Form` section has the same shape.
    public static var card: CGFloat {
        #if os(iOS)
        if #available(iOS 26.0, *) {
            return 26
        }
        return 12
        #elseif os(macOS)
        return 12
        #else
        return 20
        #endif
    }

    /// Smaller surfaces nested inside a card: an inspector field, an error strip, a code block.
    public static var inset: CGFloat {
        #if os(iOS)
        if #available(iOS 26.0, *) {
            return 14
        }
        return 8
        #else
        return 8
        #endif
    }

    /// Square icon tiles in rows and headers (28–44 pt).
    public static let tile: CGFloat = 10

    /// Key=value and code chips. Badges and pills use `Capsule()`.
    public static let chip: CGFloat = 6

    /// The mascot, a server's icon or any other app-icon-like square image: a quarter of its side,
    /// so every size has the same shape.
    public static func icon(size: CGFloat) -> CGFloat {
        max(4, size * 0.25)
    }

    /// The rounded ends of bars in a bar chart. Chart marks are small, so they get their own,
    /// smaller radius instead of one of the surface radii above.
    public static let chartBar: CGFloat = 2.5

    /// The rounded corners of a pie or donut slice.
    public static let chartSector: CGFloat = 4
}

/// The spacing scale for iPhone, iPad and Mac: 2, 4, 6, 8, then steps of 4 to 24, then 32 and 48.
/// Every padding and stack spacing in a screen is one of these steps or a named role below.
public enum GirafanaSpacing {
    public static let xxxs: CGFloat = 2
    public static let xxs: CGFloat = 4
    public static let xs: CGFloat = 6
    public static let s: CGFloat = 8
    public static let m: CGFloat = 12
    public static let l: CGFloat = 16
    public static let xl: CGFloat = 20
    public static let xxl: CGFloat = 24
    public static let xxxl: CGFloat = 32
    public static let huge: CGFloat = 48

    /// Horizontal page margin for custom scroll content on a compact screen: the same as the
    /// system list inset there.
    public static let page: CGFloat = l
    /// Horizontal page margin beside a sidebar or on a wide screen, where the system's grouped
    /// lists sit further in.
    public static let pageWide: CGFloat = xl

    /// The page margin for this width.
    public static func page(isWide: Bool) -> CGFloat {
        isWide ? pageWide : page
    }

    /// Gap between cards in a stack or grid.
    public static let cardGap: CGFloat = m
    /// Inner padding of a card.
    public static let cardPadding: CGFloat = l
    /// Inner padding of a dashboard panel on a compact screen, where two panels share a row.
    public static let cardPaddingCompact: CGFloat = m
    /// Gap between one section of cards and the next.
    public static let sectionGap: CGFloat = xxl
    /// Vertical padding of a row inside a card (a settings-style row).
    public static let rowVertical: CGFloat = m
    /// The widest a single column of onboarding, paywall or sign-in content gets.
    public static let readableWidth: CGFloat = 460

    /// How far a section heading sits in from the card edge, as a grouped list's header does.
    #if os(iOS)
    public static let sectionHeaderInset: CGFloat = xl
    #else
    public static let sectionHeaderInset: CGFloat = xxs
    #endif
}

/// Apple TV's spacing scale: about twice the iPhone's, for a screen seen from across the room.
/// Every Apple TV screen uses only these steps.
public enum GirafanaTVSpacing {
    public static let xxs: CGFloat = 4
    public static let xs: CGFloat = 8
    public static let sm: CGFloat = 12
    public static let s: CGFloat = 16
    public static let m: CGFloat = 24
    public static let l: CGFloat = 32
    public static let xl: CGFloat = 40
    public static let xxl: CGFloat = 48
    public static let xxxl: CGFloat = 64
    /// Between a hero image and its text, and the gaps that frame a whole screen.
    public static let hero: CGFloat = 96

    /// Inner padding of a card.
    public static let cardPadding: CGFloat = l
    /// Gap between cards in a list or grid, with room for the focused one to lift.
    public static let cardGap: CGFloat = xl
    /// Gap between one section and the next.
    public static let sectionGap: CGFloat = xxxl
    /// Vertical breathing room above and below a screen's scroll content.
    public static let pageVertical: CGFloat = m
}

/// Padding of the two pill sizes, always drawn in a `Capsule()`.
public enum GirafanaPillSize {
    /// Tags and small labels beside a title ("Pro", "Offline Demo", a count).
    case small
    /// Status pills and filter chips ("Firing", "Healthy", "Copy").
    case regular

    var horizontal: CGFloat {
        switch self {
        case .small: GirafanaSpacing.xs
        case .regular: GirafanaSpacing.s
        }
    }

    var vertical: CGFloat {
        switch self {
        case .small: GirafanaSpacing.xxxs
        case .regular: GirafanaSpacing.xxs
        }
    }
}

public extension Shape where Self == RoundedRectangle {
    static var girafanaCard: RoundedRectangle {
        RoundedRectangle(cornerRadius: GirafanaRadius.card, style: .continuous)
    }

    static var girafanaInset: RoundedRectangle {
        RoundedRectangle(cornerRadius: GirafanaRadius.inset, style: .continuous)
    }

    static var girafanaTile: RoundedRectangle {
        RoundedRectangle(cornerRadius: GirafanaRadius.tile, style: .continuous)
    }

    static var girafanaChip: RoundedRectangle {
        RoundedRectangle(cornerRadius: GirafanaRadius.chip, style: .continuous)
    }

    /// The app icon's shape for a square image of this side (`GirafanaRadius.icon(size:)`).
    static func girafanaIcon(size: CGFloat) -> RoundedRectangle {
        RoundedRectangle(cornerRadius: GirafanaRadius.icon(size: size), style: .continuous)
    }
}

public extension View {
    /// The header of a pushed screen or a sheet: its title, inline on iPhone and iPad, so a sheet
    /// and a screen pushed from a list look alike. Top-level screens use `girafanaTabRoot(_:)`.
    func girafanaScreen(_ title: String) -> some View {
        navigationTitle(title)
            .girafanaInlineTitle()
    }

    /// Horizontal page margin for custom scroll content: `GirafanaSpacing.page` on a compact
    /// width, `pageWide` on a regular one and on the Mac, as the system's grouped lists do.
    func girafanaPageMargins() -> some View {
        modifier(GirafanaPageMarginsModifier())
    }

    /// Padding of one row in a custom card (a settings-style row, a list row inside a card): the
    /// card's own padding at the sides and the row height of a grouped list.
    func girafanaCardRowPadding() -> some View {
        self
            .padding(.horizontal, GirafanaSpacing.cardPadding)
            .padding(.vertical, GirafanaSpacing.rowVertical)
    }

    /// Padding for a pill or badge in a `Capsule()`, or a key=value chip in `.girafanaChip`.
    func girafanaPillPadding(_ size: GirafanaPillSize = .regular) -> some View {
        self
            .padding(.horizontal, size.horizontal)
            .padding(.vertical, size.vertical)
    }

    /// The one card surface: the grouped card background in the card shape, no stroke.
    /// A tinted callout passes its tint, which also gets a hairline in the same tint.
    func girafanaCard(tint: Color? = nil) -> some View {
        modifier(GirafanaCardModifier(tint: tint))
    }

    /// Section heading for custom scroll content, the same style as a grouped list's header
    /// ("Favorites", "Grafana Server").
    func girafanaSectionHeaderStyle() -> some View {
        self
            .font(.headline)
            .foregroundStyle(.secondary)
            .padding(.leading, GirafanaSpacing.sectionHeaderInset)
            .accessibilityAddTraits(.isHeader)
    }

    /// A small icon button's label: on iOS its touch area grows to about 44 pt without
    /// changing the layout. Neighbouring buttons need about 8 pt between them.
    func girafanaTouchArea() -> some View {
        #if os(iOS)
        self
            .padding(14)
            .contentShape(Rectangle())
            .padding(-14)
        #else
        self.contentShape(Rectangle())
        #endif
    }

    /// Filled accent controls (prominent buttons, selected rows) behind white text. The bright
    /// dark-mode accent reads well as text on a dark background but gives white text only
    /// 2:1, so fills use the deeper light-mode accent in both modes (4.5:1).
    func girafanaAccentFill() -> some View {
        tint(Color.girafanaAccentFill)
    }
}

/// The tinted icon square that leads a callout card (demo mode, alert status, notifications).
public struct GirafanaIconTile: View {
    let systemImage: String
    let tint: Color

    public init(systemImage: String, tint: Color) {
        self.systemImage = systemImage
        self.tint = tint
    }

    public var body: some View {
        ZStack {
            RoundedRectangle.girafanaTile
                .fill(tint.opacity(0.14))
                .frame(width: 38, height: 38)
            Image(systemName: systemImage)
                .font(.body.weight(.semibold))
                .foregroundStyle(tint)
        }
        .accessibilityHidden(true)
    }
}

public extension Color {
    /// Small, dense operational text (log timestamps and field keys, alert descriptions). The
    /// system secondary label is about 3.5:1 on a white card; this stays above 4.5:1.
    static let girafanaSecondaryText = Color.primary.opacity(0.7)

    /// The accent as a fill behind white text, in both light and dark mode.
    static let girafanaAccentFill = Color(red: 0.706, green: 0.376, blue: 0.059)
}

private struct GirafanaPageMarginsModifier: ViewModifier {
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif

    func body(content: Content) -> some View {
        #if os(iOS)
        content.padding(.horizontal, GirafanaSpacing.page(isWide: horizontalSizeClass == .regular))
        #else
        content.padding(.horizontal, GirafanaSpacing.pageWide)
        #endif
    }
}

private struct GirafanaCardModifier: ViewModifier {
    let tint: Color?

    func body(content: Content) -> some View {
        if let tint {
            content
                .background(tint.opacity(0.09), in: .girafanaCard)
                .overlay(
                    RoundedRectangle.girafanaCard
                        .strokeBorder(tint.opacity(0.22), lineWidth: 0.75)
                )
        } else {
            content
                .background(Color.girafanaCardBackground, in: .girafanaCard)
        }
    }
}

extension View {
    /// On a sideways `ScrollView`: fades its trailing edge while more content sits past it, so
    /// that content reads as more to scroll to instead of being cut off mid-letter. Once the end
    /// is in view, nothing fades.
    func girafanaTrailingFade(width: CGFloat = 20) -> some View {
        modifier(TrailingFadeModifier(width: width))
    }
}

private struct TrailingFadeModifier: ViewModifier {
    let width: CGFloat
    @State private var hasMore = false

    func body(content: Content) -> some View {
        content
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.contentOffset.x + geometry.containerSize.width < geometry.contentSize.width - 1
            } action: { _, more in
                hasMore = more
            }
            .mask(
                HStack(spacing: 0) {
                    Rectangle()
                    LinearGradient(colors: [.black, hasMore ? .clear : .black], startPoint: .leading, endPoint: .trailing)
                        .frame(width: width)
                }
            )
    }
}
