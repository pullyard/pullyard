import SwiftUI

// MARK: - Sheets, dialogs and popovers under glass
//
// Small switches so a sheet can swap in the shared glass tokens (Glass.swift) while keeping the
// exact pre-glass look when glass is off. Every helper reads the same gate as the rest of the
// app: `GlassChrome.isActive(reduceTransparency:)`.

/// Applies `glass` under glass and `plain` otherwise. Use it when the glass-off branch must keep
/// a modifier that would otherwise override the glass one (e.g. `.buttonStyle(.borderedProminent)`).
struct GlassSwitch<Base: View, G: View, P: View>: View {
    let base: Base
    let glass: (Base) -> G
    let plain: (Base) -> P
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        if GlassChrome.isActive(reduceTransparency: reduceTransparency) { glass(base) } else { plain(base) }
    }
}

extension View {
    func glassSwitch<G: View, P: View>(
        @ViewBuilder glass: @escaping (Self) -> G,
        @ViewBuilder plain: @escaping (Self) -> P
    ) -> some View {
        GlassSwitch(base: self, glass: glass, plain: plain)
    }

    /// Glass-only modifier; glass off leaves the view untouched.
    func glassOnly<G: View>(@ViewBuilder _ glass: @escaping (Self) -> G) -> some View {
        GlassSwitch(base: self, glass: glass, plain: { $0 })
    }

    /// Root of a sheet/popover that had no background of its own: the glass sheet background
    /// under glass, unchanged otherwise.
    func glassSheetRoot() -> some View { glassOnly { $0.glassSheetBackground() } }

    /// Secondary buttons (Cancel, Choose folder…) become capsule pills under glass. Put it on the
    /// footer container; buttons with their own style keep it.
    func glassSheetPills() -> some View { glassOnly { $0.buttonStyle(GlassPillButtonStyle()) } }

    /// The sheet's primary action: `GlassPrimaryButtonStyle(tint:)` under glass; with glass off
    /// `.borderedProminent`, tinted with `plainTint` when given (the pre-glass look).
    func glassSheetPrimary(tint: Color = .syAccentFill, plainTint: Color? = nil) -> some View {
        glassSwitch { $0.buttonStyle(GlassPrimaryButtonStyle(tint: tint)) } plain: { base in
            if let plainTint { base.buttonStyle(.borderedProminent).tint(plainTint) } else { base.buttonStyle(.borderedProminent) }
        }
    }

    /// Buttons that used `.pyGlassButton(prominent:)` (system glass on macOS 26): our
    /// `GlassPrimaryButtonStyle` / `GlassPillButtonStyle` under glass, the old button otherwise.
    func glassSheetPYPrimary(_ prominent: Bool = true, tint: Color = .syAccentFill) -> some View {
        glassSwitch { base in
            if prominent { base.buttonStyle(GlassPrimaryButtonStyle(tint: tint)) } else { base.buttonStyle(GlassPillButtonStyle()) }
        } plain: { $0.pyGlassButton(prominent: prominent) }
    }

    /// A rounded-border text field that becomes an inset capsule field under glass. Pass
    /// `roundedBorder: false` for fields that used the default style (left untouched off glass).
    func glassSheetTextField(height: CGFloat = 28, roundedBorder: Bool = true) -> some View {
        glassSwitch { base in
            base.textFieldStyle(.plain)
                .padding(.horizontal, 12)
                .frame(height: height)
                .glassPillStyle()
        } plain: { base in
            if roundedBorder { base.textFieldStyle(.roundedBorder) } else { base }
        }
    }

    /// A secondary `.bordered` button that becomes a capsule pill under glass.
    func glassSheetSecondary() -> some View {
        glassSwitch { $0.buttonStyle(GlassPillButtonStyle()) } plain: { $0.buttonStyle(.bordered) }
    }

    /// A multi-line editor/text block that becomes a glass card under glass.
    func glassSheetCard<P: View>(radius: CGFloat = 12, @ViewBuilder plain: @escaping (Self) -> P) -> some View {
        glassSwitch(glass: { $0.scrollContentBackground(.hidden).glassCardStyle(radius: radius) }, plain: plain)
    }

    /// `.card(radius:fill:)` off glass; a glass card (`glassRadius`) under glass.
    func glassCardOr(radius: CGFloat = Radius.card, fill: Color = .syRaised, glassRadius: CGFloat = 12) -> some View {
        glassSwitch { $0.glassCardStyle(radius: glassRadius) } plain: { $0.card(radius: radius, fill: fill) }
    }

    /// The old sunken box (sySunken fill + syLine ring) that becomes a glass card under glass.
    func glassSheetBox(radius: CGFloat = 10, glassRadius: CGFloat = 12) -> some View {
        glassSwitch { $0.glassCardStyle(radius: glassRadius) } plain: { base in
            base.background(RoundedRectangle(cornerRadius: radius).fill(Color.sySunken))
                .overlay(RoundedRectangle(cornerRadius: radius).strokeBorder(Color.syLine))
        }
    }
}

/// Selected/hovered row background for lists inside sheets: `GlassSelection()` / hover fill under
/// glass; glass off keeps the old text@.1 selection and `HoverHighlight`.
struct GlassSheetRow: ViewModifier {
    var selected: Bool
    var radius: CGFloat = 8
    @State private var hover = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        if GlassChrome.isActive(reduceTransparency: reduceTransparency) {
            content
                .background {
                    if selected {
                        GlassSelection()
                    } else if hover {
                        RoundedRectangle(cornerRadius: 10, style: .continuous).fill(GlassChrome.hoverFill(dark: scheme == .dark))
                    }
                }
                .onScrollSafeHover { hover = $0 }
        } else {
            content
                .background(RoundedRectangle(cornerRadius: radius).fill(selected ? Color.syText.opacity(0.1) : Color.clear))
                .modifier(HoverHighlight(radius: radius))
        }
    }
}

/// Section header inside a glass sheet list: 11.5pt semibold dim under glass.
struct GlassSheetHeader: View {
    let title: String
    var plainFont: Font = .syCaption.weight(.semibold)
    var plainColor: Color = .syMuted
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        let glass = GlassChrome.isActive(reduceTransparency: reduceTransparency)
        Text(title)
            .font(glass ? .system(size: 11.5, weight: .semibold) : plainFont)
            .foregroundStyle(glass ? Color.syDim : plainColor)
    }
}
