import SwiftUI

/// Glass-design styling for the content pages of Jira, Repositories and Projects
/// (docs/ux-overhaul/mockups/liquid-glass/agents.html). Every modifier here draws the design's
/// look only while glass chrome is on; with glass off (or Reduce Transparency) it draws exactly
/// what the page drew before. No blur anywhere: plain fills keep scrolling at full frame rate.
enum WorkGlass {
    // Card / pill colours come from the shared tokens (GlassChrome.cardFill/cardRing/pillFill/pillRing).

    /// Opaque background for AppKit code views: under glass the card fill pre-blended over the
    /// content layer (an opaque text view scrolls cheaply), sunken grey otherwise.
    static func codeBackground(glass: Bool, dark: Bool) -> NSColor {
        guard glass else { return .sySunken }
        let base = NSColor(GlassChrome.contentColor(dark: dark)).usingColorSpace(.sRGB) ?? .sySunken
        let over = dark ? NSColor.black : (NSColor.syText.usingColorSpace(.sRGB) ?? .black)
        return base.blended(withFraction: dark ? 0.20 : 0.04, of: over) ?? base
    }
}

/// True while the glass design is on for this view.
private struct WorkGlassGate<Glass: View, Plain: View>: View {
    @ViewBuilder var glass: (Bool) -> Glass
    @ViewBuilder var plain: Plain
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        if GlassChrome.isActive(reduceTransparency: reduceTransparency) {
            glass(scheme == .dark)
        } else {
            plain
        }
    }
}

/// A content card (issue card, column, panel): the design card under glass, `pyCardSurface` otherwise.
private struct WorkCardModifier: ViewModifier {
    var radius: CGFloat
    var hover: Bool
    var accent: Color
    var selected: Bool
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        if GlassChrome.isActive(reduceTransparency: reduceTransparency) {
            let dark = scheme == .dark
            let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
            content
                .background {
                    shape.fill(GlassChrome.cardFill(dark: dark))
                        .overlay { if hover { shape.fill(GlassChrome.hoverFill(dark: dark)) } }
                }
                .overlay { shape.strokeBorder(selected ? accent.opacity(0.55) : GlassChrome.cardRing(dark: dark), lineWidth: selected ? 1 : 0.5) }
        } else {
            content.pyCardSurface(radius: radius, hover: hover, accent: accent, selected: selected)
        }
    }
}

/// A board-column / section container: design card under glass, the given fill and line otherwise.
private struct WorkContainerModifier<S: InsettableShape>: ViewModifier {
    var shape: S
    var plainFill: Color
    var plainStroke: Color = .syLine
    var plainLineWidth: CGFloat = 1
    /// Highlight ring (drop target) that wins over the plain ring in both modes.
    var highlight: Color?
    var highlightWidth: CGFloat = 1.5
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        if GlassChrome.isActive(reduceTransparency: reduceTransparency) {
            let dark = scheme == .dark
            content
                .background(shape.fill(GlassChrome.cardFill(dark: dark)))
                .overlay { shape.strokeBorder(highlight ?? GlassChrome.cardRing(dark: dark), lineWidth: highlight == nil ? 0.5 : highlightWidth) }
        } else {
            content
                .background(shape.fill(plainFill))
                .overlay { shape.strokeBorder(highlight ?? plainStroke, lineWidth: highlight == nil ? plainLineWidth : highlightWidth) }
        }
    }
}

/// Raised capsule control (menus, filters): design pill under glass, `jiraPill` look otherwise.
private struct WorkPillModifier: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        if GlassChrome.isActive(reduceTransparency: reduceTransparency) {
            content.glassPillStyle()
        } else {
            content
                .background(Capsule().fill(Color.syRaised))
                .overlay(Capsule().strokeBorder(Color.syLine, lineWidth: 1))
        }
    }
}

/// Replaces an opaque page/base fill with nothing under glass, so the shell's content layer shows.
private struct WorkBaseFillModifier: ViewModifier {
    var fill: Color
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        if GlassChrome.isActive(reduceTransparency: reduceTransparency) {
            content
        } else {
            content.background(fill)
        }
    }
}

extension View {
    func workCard(radius: CGFloat = 12, hover: Bool = false, accent: Color = .syAccent, selected: Bool = false) -> some View {
        modifier(WorkCardModifier(radius: radius, hover: hover, accent: accent, selected: selected))
    }

    func workContainer<S: InsettableShape>(_ shape: S, plainFill: Color, plainStroke: Color = .syLine, plainLineWidth: CGFloat = 1, highlight: Color? = nil, highlightWidth: CGFloat = 1.5) -> some View {
        modifier(WorkContainerModifier(shape: shape, plainFill: plainFill, plainStroke: plainStroke, plainLineWidth: plainLineWidth, highlight: highlight, highlightWidth: highlightWidth))
    }

    func workPill() -> some View { modifier(WorkPillModifier()) }

    /// An inset block (description, children, links): the design card under glass, sunken grey otherwise.
    func workSunken(radius: CGFloat = 12) -> some View {
        workContainer(RoundedRectangle(cornerRadius: radius, style: .continuous), plainFill: .sySunken, plainStroke: .clear, plainLineWidth: 0)
    }

    /// `.card(radius:fill:)` with glass off; the design card (fill + hairline ring) under glass.
    func workCardFill(radius: CGFloat = 10, plain: Color) -> some View {
        workContainer(RoundedRectangle(cornerRadius: radius), plainFill: plain, plainStroke: .clear, plainLineWidth: 0)
    }

    /// An opaque base fill that only applies with glass off.
    func workBaseFill(_ fill: Color) -> some View { modifier(WorkBaseFillModifier(fill: fill)) }
}

/// The page search field: an inset capsule under glass, `PYSearchPill` otherwise.
struct WorkSearchField: View {
    @Binding var text: String
    var prompt: String
    var width: CGFloat? = 220
    @FocusState private var focused: Bool
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        if GlassChrome.isActive(reduceTransparency: reduceTransparency) {
            let dark = scheme == .dark
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Color.syDim)
                TextField(prompt, text: $text)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5))
                    .focused($focused)
                if !text.isEmpty {
                    Button { text = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(Color.syDim)
                    }
                    .buttonStyle(PYPress())
                    .accessibilityLabel("Clear search")
                }
            }
            .padding(.horizontal, 12)
            .frame(width: width, height: 28)
            .background(Capsule().fill(GlassChrome.pillFill(dark: dark)))
            .overlay(Capsule().strokeBorder(focused ? Color.syAccent.opacity(0.45) : GlassChrome.pillRing(dark: dark), lineWidth: focused ? 1 : 0.5))
            .animation(Motion.fade, value: focused)
        } else {
            PYSearchPill(text: $text, prompt: prompt, width: width)
        }
    }
}

/// "Nothing here" slot in an empty column: a soft dashed inset under glass, `PYEmptySlot` otherwise.
struct WorkEmptySlot: View {
    var title: String
    var icon: String = "tray"
    var active = false
    var activeTitle: String?
    var tint: Color = .syAccent

    var body: some View {
        WorkGlassGate { dark in
            VStack(spacing: 6) {
                Image(systemName: active ? "arrow.down.circle.fill" : icon)
                    .font(.system(size: 16, weight: .medium))
                Text(active ? (activeTitle ?? title) : title)
                    .font(.system(size: 12))
            }
            .foregroundStyle(active ? tint : Color.syDim)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 22)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(active ? tint.opacity(0.08) : Color.syText.opacity(dark ? 0.025 : 0.03)))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(active ? tint.opacity(0.6) : Color.syText.opacity(dark ? 0.12 : 0.14), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
            )
        } plain: {
            PYEmptySlot(title: title, icon: icon, active: active, activeTitle: activeTitle, tint: tint)
        }
    }
}

/// The design's tab chip: 30pt capsule, muted 12.5pt; selected uses the app-wide selection.
struct WorkChipTab<Label: View>: View {
    let selected: Bool
    let action: () -> Void
    @ViewBuilder var label: Label
    @State private var hover = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Button(action: action) {
            label
                .font(.system(size: 12.5, weight: selected ? .semibold : .medium))
                .foregroundStyle(selected ? Color.syText : Color.syMuted)
                .lineLimit(1)
                .padding(.horizontal, 12)
                .frame(height: 28)
                .background {
                    if selected {
                        GlassSelection(shape: Capsule())
                    } else if hover {
                        Capsule().fill(GlassChrome.hoverFill(dark: scheme == .dark))
                    }
                }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onScrollSafeHover { hover = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
