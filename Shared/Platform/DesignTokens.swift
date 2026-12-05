import SwiftUI

// MARK: - Design tokens
//
// One set of shapes and spacing for every custom surface, so cards, banners, panels and the
// system's own grouped lists look like one family on each platform.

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
        return 16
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
}

public enum GirafanaSpacing {
    /// Horizontal page margin for custom scroll content, the same as the system list inset.
    public static let page: CGFloat = 16
    /// Gap between cards in a stack.
    public static let cardGap: CGFloat = 10
    /// Inner padding of a card.
    public static let cardPadding: CGFloat = 14
    /// How far a section heading sits in from the card edge, as a grouped list's header does.
    #if os(iOS)
    public static let sectionHeaderInset: CGFloat = 20
    #else
    public static let sectionHeaderInset: CGFloat = 4
    #endif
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
}

public extension View {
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
