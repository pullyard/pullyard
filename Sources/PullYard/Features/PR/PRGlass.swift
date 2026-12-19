import SwiftUI

/// Glass styling for the pull request / issue detail pages (approved mockup:
/// docs/ux-overhaul/mockups/liquid-glass/agents.html). Every helper here is a no-op with glass
/// off, so the classic look stays exactly as it was. All fills are flat colours: no blur or
/// shadow per row, so long conversations and diffs keep scrolling at full frame rate.
enum PRGlass {
    static func isOn(_ reduceTransparency: Bool) -> Bool {
        GlassChrome.isActive(reduceTransparency: reduceTransparency)
    }

    /// Card/block on the content layer (shared `GlassChrome` tokens).
    static func cardFill(dark: Bool) -> Color { GlassChrome.cardFill(dark: dark) }
    static func cardRing(dark: Bool) -> Color { GlassChrome.cardRing(dark: dark) }
    /// Raised capsule control (pills, sort buttons).
    static func pillFill(dark: Bool) -> Color { GlassChrome.pillFill(dark: dark) }
    static func pillRing(dark: Bool) -> Color { GlassChrome.pillRing(dark: dark) }
    /// One leading/trailing inset for the page header, banners, tab strip and composer.
    static let inset: CGFloat = 16
}

private struct PRGlassCard: ViewModifier {
    var radius: CGFloat
    var fallback: Color?
    var fallbackRadius: CGFloat
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        if PRGlass.isOn(reduceTransparency) {
            content.glassCardStyle(radius: radius)
        } else if let fallback {
            content.background(RoundedRectangle(cornerRadius: fallbackRadius).fill(fallback))
        } else {
            content
        }
    }
}

/// Rounded tinted banner (colour @ .12 fill, colour @ .25 ring) under glass; with glass off the
/// classic fill (and optional ring) the banner had before.
private struct PRGlassBanner: ViewModifier {
    let color: Color
    var radius: CGFloat = 11
    var fill: Double = 0.12
    var classicOpacity: Double?
    var classicRadius: CGFloat = 10
    var classicRing: (opacity: Double, width: CGFloat)?
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        if PRGlass.isOn(reduceTransparency) {
            let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
            content
                .background(shape.fill(color.opacity(fill)))
                .overlay(shape.strokeBorder(color.opacity(fill + 0.13), lineWidth: 0.5))
        } else {
            let shape = RoundedRectangle(cornerRadius: classicRadius)
            content
                .background { if let classicOpacity { shape.fill(color.opacity(classicOpacity)) } }
                .overlay { if let classicRing { shape.strokeBorder(color.opacity(classicRing.opacity), lineWidth: classicRing.width) } }
        }
    }
}

/// Raised capsule pill (black @ .22 / text @ .06, 0.5pt ring) under glass.
private struct PRGlassPill: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        if PRGlass.isOn(reduceTransparency) {
            content.glassPillStyle()
        } else {
            content
        }
    }
}

extension View {
    /// Card on the content layer under glass; with glass off draws `fallback` (if any) as before.
    func prGlassCard(radius: CGFloat = 12, fallback: Color? = nil, fallbackRadius: CGFloat = 10) -> some View {
        modifier(PRGlassCard(radius: radius, fallback: fallback, fallbackRadius: fallbackRadius))
    }

    /// Tinted rounded banner under glass. With glass off: `classic` fill opacity (radius
    /// `classicRadius`, plain `RoundedRectangle` unless the caller used `.continuous`) as before.
    func prGlassBanner(_ color: Color, radius: CGFloat = 11, fill: Double = 0.12, classic: Double? = nil, classicRadius: CGFloat = 10, classicRing: (opacity: Double, width: CGFloat)? = nil) -> some View {
        modifier(PRGlassBanner(color: color, radius: radius, fill: fill, classicOpacity: classic, classicRadius: classicRadius, classicRing: classicRing))
    }

    /// Raised capsule under glass; unchanged with glass off.
    func prGlassPill() -> some View { modifier(PRGlassPill()) }

    /// Glass: content as is; otherwise the given modifier output. Keeps glass-off code paths intact.
    @ViewBuilder
    func unlessGlass<V: View>(_ glass: Bool, _ transform: (Self) -> V) -> some View {
        if glass { self } else { transform(self) }
    }
}

/// The review side panel. With glass off it is the system inspector (unchanged). Under glass the
/// system inspector is replaced by a plain trailing column: `.inspector` makes the detail view
/// extend under the window toolbar (its first rows end up hidden under the transparent toolbar,
/// "scrolled" with no way back) and paints its own opaque split-view background over the content
/// layer.
struct ReviewPanelHost<Panel: View>: ViewModifier {
    @Binding var isPresented: Bool
    @ViewBuilder let panel: () -> Panel
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        if PRGlass.isOn(reduceTransparency) {
            HStack(spacing: 0) {
                content.frame(maxWidth: .infinity, maxHeight: .infinity)
                if isPresented {
                    Rectangle().fill(Color.syText.opacity(scheme == .dark ? 0.08 : 0.10)).frame(width: 0.5)
                    panel()
                        .frame(width: 320)
                        .frame(maxHeight: .infinity)
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
            .animation(Motion.smooth, value: isPresented)
        } else {
            content.inspector(isPresented: $isPresented) {
                panel().inspectorColumnWidth(min: 280, ideal: 320, max: 440)
            }
        }
    }
}

/// The comment box under glass. `raised` (the page composers): the agents chat composer look,
/// a raised frosted capsule (radius 22) with the round send button inside its trailing edge.
/// Otherwise (review panel summary): a rounded inset field on the content layer (card fill,
/// 0.5pt ring). The frosted capsule uses the pre-blended over-scroll fill (no live blur). Glass
/// off keeps the classic `ComposerBox` + button row (see callers).
struct PRGlassComposer<Trailing: View>: View {
    @Binding var text: String
    var placeholder: String
    /// Editor height; longer text scrolls inside the field.
    var minHeight: CGFloat = 44
    var raised = false
    @ViewBuilder var trailing: () -> Trailing
    @Environment(\.colorScheme) private var scheme
    @FocusState private var focused: Bool

    var body: some View {
        if raised {
            let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
            row(spacing: 10)
                .padding(EdgeInsets(top: 9, leading: 14, bottom: 9, trailing: 9))
                .pyGlass(in: shape)
                .environment(\.glassOverScroll, true)
                .contentShape(shape)
                .onTapGesture { focused = true }
        } else {
            let dark = scheme == .dark
            let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
            row(spacing: 8)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(shape.fill(GlassChrome.cardFill(dark: dark)))
                .overlay(shape.strokeBorder(focused ? Color.syText.opacity(dark ? 0.18 : 0.16) : GlassChrome.cardRing(dark: dark), lineWidth: focused ? 1 : 0.5))
                .contentShape(shape)
                .onTapGesture { focused = true }
        }
    }

    private func row(spacing: CGFloat) -> some View {
        HStack(alignment: .bottom, spacing: spacing) {
            ZStack(alignment: .topLeading) {
                TextEditor(text: $text)
                    .font(.syBody)
                    .scrollContentBackground(.hidden)
                    .focused($focused)
                    .accessibilityLabel(placeholder)
                if text.isEmpty {
                    Text(placeholder)
                        .font(.syBody)
                        .foregroundStyle(Color.syDim)
                        .padding(.leading, 5)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .frame(height: minHeight)
            trailing()
                .padding(.bottom, 1)
        }
    }
}

/// The glass composer's send button: the agents chat's round 30pt accent button (arrow up),
/// ⌘↩ to send, a loader while sending.
struct PRRoundSendButton: View {
    let text: String
    let busy: Bool
    let action: () -> Void
    @State private var hover = false

    private var empty: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        let enabled = !empty && !busy
        Button(action: action) {
            ZStack {
                Circle().fill(enabled || busy ? Color.syAccentFill : Color.syText.opacity(0.08))
                if busy {
                    PYLoader(size: 14)
                } else {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(enabled ? Color.white : Color.syDim)
                }
            }
            .frame(width: 30, height: 30)
            .brightness(hover && enabled ? 0.06 : 0)
            .contentShape(Circle())
        }
        .buttonStyle(PYPress())
        .keyboardShortcut(.return, modifiers: .command)
        .disabled(!enabled)
        .animation(Motion.smooth, value: enabled)
        .onHover { hover = $0 }
        .help(empty ? "Write a comment to send it" : "Send comment (⌘↩)")
        .accessibilityLabel(busy ? "Sending" : "Send comment")
    }
}

// MARK: - Buttons and banner glyphs (glass only; no-ops with glass off)

private struct PRGlassButtonModifier: ViewModifier {
    let primary: Bool
    let tint: Color
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        if PRGlass.isOn(reduceTransparency) {
            if primary {
                content.buttonStyle(GlassPrimaryButtonStyle(tint: tint))
            } else {
                content.buttonStyle(GlassPillButtonStyle())
            }
        } else {
            content
        }
    }
}

extension View {
    /// Under glass: the shared primary button (filled `tint`, radius 9). Glass off: no-op, so the
    /// button style applied after this (outer) stays in charge. Put it right after the `Button`.
    func prGlassPrimary(_ tint: Color = .syAccentFill) -> some View {
        modifier(PRGlassButtonModifier(primary: true, tint: tint))
    }

    /// Under glass: the shared secondary capsule pill. Glass off: no-op.
    func prGlassSecondary() -> some View {
        modifier(PRGlassButtonModifier(primary: false, tint: .clear))
    }
}

/// Banner leading icon: a bare coloured 13pt glyph under glass (like the merge bar's), the
/// classic 18pt `IconTile` with glass off.
struct PRBannerGlyph: View {
    let systemImage: String
    let color: Color
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        if PRGlass.isOn(reduceTransparency) {
            Image(systemName: systemImage)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(color)
                .frame(width: 16)
                .accessibilityHidden(true)
        } else {
            IconTile(systemImage: systemImage, color: color, size: 18)
        }
    }
}

/// A split toolbar action under the glass shell (Review, Fix N comments): a plain label
/// (13pt glyph, 12.5pt muted title) that runs the primary action, plus a small light chevron that
/// opens the menu. No bezels of its own; it sits in the toolbar's shared glass capsule.
struct PRToolbarSplitMenu<Items: View>: View {
    let title: String
    let systemImage: String
    let primary: () -> Void
    @ViewBuilder let items: () -> Items
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        HStack(spacing: 2) {
            Button(action: primary) {
                HStack(spacing: 5) {
                    Image(systemName: systemImage)
                        .font(GlassToolbarMetrics.glyph)
                    Text(title)
                        .font(.system(size: 12.5, weight: .medium))
                        .lineLimit(1)
                        .fixedSize()
                }
                .foregroundStyle(Color.syMuted.opacity(enabled ? 1 : 0.5))
                .padding(.leading, 8)
                .frame(height: 28)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(title)
            Menu {
                items()
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(Color.syDim)
                    .frame(width: 16, height: 28)
                    .contentShape(Rectangle())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("\(title) options")
        }
        .padding(.trailing, 2)
    }
}

private struct PRGlassList: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        if PRGlass.isOn(reduceTransparency) {
            content.scrollContentBackground(.hidden)
        } else {
            content
        }
    }
}

extension View {
    /// Lists on the content layer: no system list background under glass (it would paint an
    /// opaque slab over the layer); unchanged with glass off.
    func prGlassList() -> some View { modifier(PRGlassList()) }
}

extension PRGlass {
    /// Static gate for views that cannot read the environment cheaply (Equatable canvas cards).
    static var active: Bool {
        Theme.usesGlass && !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
    }

    /// Card fill that follows the appearance on its own: black @ .20 (dark) / text @ .04 (light).
    static let cardFillDynamic = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor.black.withAlphaComponent(0.20)
            : NSColor.syText.withAlphaComponent(0.04)
    })

    /// `syRaised` with glass off; the glass card fill under glass.
    static var raised: Color { active ? cardFillDynamic : .syRaised }
}

/// Under glass: the page's 16pt side inset and 6pt top gap (like the other PR banners). Glass
/// off: unchanged.
struct PRGlassPageInset: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        if PRGlass.isOn(reduceTransparency) {
            content.padding(.horizontal, PRGlass.inset).padding(.top, 6)
        } else {
            content
        }
    }
}
