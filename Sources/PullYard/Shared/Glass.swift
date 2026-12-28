import SwiftUI

private struct PYGlassModifier<S: Shape>: ViewModifier {
    let shape: S
    let tint: Color?
    let interactive: Bool
    let fallback: Color?
    let outline: Bool
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        if !Theme.usesGlass {
            plain(content)
        } else if reduceTransparency {
            content
                .background(fallback ?? .syRaised, in: shape)
                .overlay(shape.stroke(Color.syLineStrong))
        } else {
            styled(content)
        }
    }

    /// PullYard's own frosted glass (not the system Liquid Glass): see `FrostedGlass`.
    private func styled(_ content: Content) -> some View {
        content.background { FrostedGlass(shape: shape, tint: tint) }
    }

    @ViewBuilder
    private func plain(_ content: Content) -> some View {
        if let fallback {
            content
                .background(fallback, in: shape)
                .overlay { if outline { shape.stroke(Color.syLineStrong) } }
        } else {
            content
                .background(.regularMaterial, in: shape)
                .overlay { if outline { shape.stroke(Color.syLineStrong) } }
        }
    }

    #if compiler(>=6.2)
    @available(macOS 26.0, *)
    private var glass: Glass {
        var value = Theme.glass == .clear ? Glass.clear : Glass.regular
        if let tint { value = value.tint(tint) }
        if interactive { value = value.interactive() }
        return value
    }
    #endif
}

extension View {
    func pyGlass<S: Shape>(in shape: S, tint: Color? = nil, interactive: Bool = false, fallback: Color? = nil, outline: Bool = true) -> some View {
        modifier(PYGlassModifier(shape: shape, tint: tint, interactive: interactive, fallback: fallback, outline: outline))
    }

    func pyGlassCapsule(tint: Color? = nil, interactive: Bool = false, fallback: Color? = nil, outline: Bool = true) -> some View {
        pyGlass(in: Capsule(), tint: tint, interactive: interactive, fallback: fallback, outline: outline)
    }

    /// A floating Liquid Glass panel (sidebar, inspector, bar strip). When glass is off,
    /// unsupported, or Reduce Transparency is on, it falls back to the flat `surface` exactly
    /// as before, so the opaque look is unchanged.
    func pyGlassPanel(radius: CGFloat = GlassChrome.panelRadius, fallback: Surface) -> some View {
        modifier(PYGlassPanelModifier(radius: radius, fallback: fallback))
    }

    @ViewBuilder
    func pyGlassButton(prominent: Bool = false, tint: Color? = nil) -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            if prominent {
                self.buttonStyle(.glassProminent).tint(tint ?? .syAccentFill)
            } else {
                self.buttonStyle(.glass).tint(tint)
            }
        } else {
            borderedButton(prominent: prominent, tint: tint)
        }
        #else
        borderedButton(prominent: prominent, tint: tint)
        #endif
    }

    @ViewBuilder
    private func borderedButton(prominent: Bool, tint: Color?) -> some View {
        if prominent {
            self.buttonStyle(.borderedProminent).tint(tint ?? .syAccentFill)
        } else {
            self.buttonStyle(.bordered).tint(tint)
        }
    }
}

struct PYGlassGroup<Content: View>: View {
    var spacing: CGFloat = 8
    @ViewBuilder var content: Content

    var body: some View { content }
}

enum GlassSupport {
    static var isAvailable: Bool {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) { return true }
        #endif
        return false
    }
}

/// Shared metrics and the on/off gate for Liquid Glass chrome.
enum GlassChrome {
    static let panelRadius: CGFloat = 20
    /// Gap between floating glass panels and the window edge / each other.
    static let gutter: CGFloat = 12
    /// The content layer (chat, PR detail) is almost opaque so text stays crisp, but lets the
    /// theme backdrop tint it slightly, like the approved mockup.
    static let contentOpacity: Double = 0.88

    /// True when glass chrome should be drawn for this view.
    static func isActive(reduceTransparency: Bool) -> Bool {
        Theme.usesGlass && !reduceTransparency
    }
}

private struct PYGlassPanelModifier: ViewModifier {
    let radius: CGFloat
    let fallback: Surface
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        if GlassChrome.isActive(reduceTransparency: reduceTransparency) {
            content
                .scrollContentBackground(.hidden)
                .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
                .pyGlass(in: RoundedRectangle(cornerRadius: radius, style: .continuous), outline: false)
        } else {
            content.surface(fallback)
        }
    }
}

/// Space that floating glass chrome covers over a scrolling content view, so the content can
/// scroll underneath it while its first and last lines stay reachable. Set by the view that
/// owns the floating chrome (e.g. the agents tab/control bar), read by the scrolling view.
extension EnvironmentValues {
    @Entry var glassChromeInsets = EdgeInsets()
    /// True inside an area whose content scrolls (the chat). Glass there skips the live blur,
    /// which would re-render on every scroll frame, and uses a pre-blended fill instead.
    @Entry var glassOverScroll = false
}

extension GlassChrome {
    /// Opaque colour of the content layer (chat, detail pages): the theme panel colour at 55%
    /// over the backdrop behind it, pre-blended so the layer stays opaque and cheap to scroll.
    static func contentColor(dark: Bool) -> Color {
        let g = ThemeBackdrop.grid(dark: dark)
        let avg = [g[7], g[12], g[17], g[8], g[13], g[18]].map { NSColor(hex: $0) }
        // Resolve the panel colour under the requested appearance (not whatever is current), and
        // fall back to the mockup's panel when the theme token is clear (System style, light).
        var resolved: NSColor?
        NSAppearance(named: dark ? .darkAqua : .aqua)?.performAsCurrentDrawingAppearance {
            resolved = NSColor.syPanel.usingColorSpace(.sRGB)
        }
        let fallback = NSColor(hex: dark ? 0x1C1C1B : 0xFFFFFF)
        let panel = (resolved.map { $0.alphaComponent < 0.5 ? fallback : $0 } ?? fallback)
        func ch(_ f: (NSColor) -> CGFloat) -> CGFloat {
            let back = avg.map { f($0.usingColorSpace(.sRGB)!) }.reduce(0, +) / CGFloat(avg.count)
            // 55/45: a step darker than the glass panels, in the same hue — never near-black.
            return f(panel) * 0.55 + back * 0.45
        }
        return Color(nsColor: NSColor(srgbRed: ch { $0.redComponent }, green: ch { $0.greenComponent }, blue: ch { $0.blueComponent }, alpha: 1))
    }
}

/// The soft, theme-coloured backdrop the window draws under its Liquid Glass panels, so the glass
/// has light and colour to refract (a flat grey window makes glass read as flat grey).
/// Static: it redraws only when the theme or appearance changes, never while scrolling.
/// Where the window backdrop is drawn, so glass panels can re-draw the same backdrop behind
/// themselves in window coordinates (static, so this changes only on window resize).
@MainActor @Observable
final class GlassWindowMetrics {
    static let shared = GlassWindowMetrics()
    var frame: CGRect = .zero
}

struct ThemeBackdrop: View {
    /// True only for the full-window instance, which reports its frame.
    var reportsFrame = false

    var body: some View {
        mesh.background {
            if reportsFrame {
                GeometryReader { geo in
                    Color.clear
                        .onAppear { GlassWindowMetrics.shared.frame = geo.frame(in: .global) }
                        .onChange(of: geo.frame(in: .global)) { _, f in GlassWindowMetrics.shared.frame = f }
                }
            }
        }
    }

    @Environment(\.colorScheme) private var scheme

    @ViewBuilder
    private var mesh: some View {
        let c = Self.grid(dark: scheme == .dark).map { Color(nsColor: NSColor(hex: $0)) }
        if #available(macOS 15.0, *) {
            MeshGradient(
                width: 5, height: 5,
                points: (0..<25).map { i in SIMD2<Float>(Float(i % 5) / 4, Float(i / 5) / 4) },
                colors: c
            )
        } else {
            LinearGradient(colors: [c[0], c[12], c[24]], startPoint: .topLeading, endPoint: .bottomTrailing)
        }
    }

    /// 5×5 colour grid (row-major, top-left first) sampled from the approved mockup
    /// (docs/ux-overhaul/mockups/liquid-glass/agents.html) rendered at 1728×998 with its panels
    /// hidden, one grid per colour theme and appearance.
    static func grid(dark: Bool) -> [UInt32] {
        if Theme.customEnabled, Theme.customBackdrop.count == 3 { return customGrid(dark: dark) }
        let key = Theme.isBrand ? Theme.colorMode.rawValue : "system"
        switch (key, dark) {
        case ("graphite", true): return [0x314867, 0x334869, 0x2A3447, 0x333F55, 0x3C4962, 0x334868, 0x33486A, 0x525F78, 0x4D5C7A, 0x4E5E7C, 0x29344B, 0x30425E, 0x54617C, 0x4E5E7C, 0x4E5F7C, 0x273043, 0x2F3A50, 0x303F5D, 0x43516B, 0x4B5A77, 0x2D364B, 0x2E3D5C, 0x2E3E5E, 0x40506C, 0x4E5E7C]
        case ("graphite", false): return [0xBDCFE4, 0xBDCFE4, 0xE9EEF6, 0xEAEFF7, 0xEAF1F7, 0xBDCFE4, 0xBDCFE4, 0xDEE7F2, 0xEEF3F9, 0xEEF3F9, 0xD9E3EF, 0xCEDBEB, 0xDEE7F2, 0xEEF3F9, 0xEEF3F9, 0xE8EEF6, 0xE9EFF6, 0xC1D1E4, 0xECF1F7, 0xEDF2F8, 0xE8EEF6, 0xB8CBE1, 0xB2C6DE, 0xDCE4F0, 0xEDF2F8]
        case ("classic", true): return [0x1B4288, 0x1D438A, 0x1B2761, 0x232F73, 0x2C3582, 0x1D4289, 0x1D438B, 0x3D499A, 0x3A41A0, 0x3A41A2, 0x172D67, 0x1F397D, 0x404CA0, 0x3A41A2, 0x3B43A3, 0x18255D, 0x212D6D, 0x075181, 0x31398D, 0x37409B, 0x1E2A66, 0x015680, 0x005B84, 0x274690, 0x3A41A2]
        case ("classic", false): return [0xDED2B7, 0xDED2B7, 0xF4ECDD, 0xF4EDE0, 0xF4EEE1, 0xDED2B7, 0xDED2B7, 0xEEE3CF, 0xF7F1E5, 0xF7F1E6, 0xEBE2D0, 0xE7DBC7, 0xEEE3CF, 0xF7F1E6, 0xF7F1E6, 0xF3EBDC, 0xF3EDDF, 0xD1DCE9, 0xF6EFE2, 0xF7F0E3, 0xF2ECDD, 0xC9D8EA, 0xC4D6EC, 0xE7E8E6, 0xF7F1E5]
        case ("tide", true): return [0x00587E, 0x005880, 0x003E51, 0x004D61, 0x005B6E, 0x00587F, 0x005981, 0x006F82, 0x00748A, 0x00768B, 0x004059, 0x005070, 0x007387, 0x00768B, 0x00778C, 0x003A4E, 0x00485B, 0x004C6D, 0x006579, 0x007185, 0x004255, 0x00496C, 0x00496F, 0x00627C, 0x00768A]
        case ("tide", false): return [0xA4DAF6, 0xA3DAF6, 0xDEF1FA, 0xE0F2FB, 0xE1F3FB, 0xA3DAF6, 0xA3DAF6, 0xCEEDF9, 0xE5F5FC, 0xE5F4FC, 0xCAE9F8, 0xBAE3F7, 0xCEEDF9, 0xE5F4FC, 0xE5F4FC, 0xDEF1FB, 0xDEF1FA, 0xA3D9F3, 0xE2F3FB, 0xE4F4FB, 0xDEF1FA, 0x94D5F1, 0x8BD2F0, 0xCAEAF8, 0xE4F3FB]
        case ("signals", true): return [0x66430E, 0x67430E, 0x3B1C1E, 0x4A2125, 0x57252B, 0x67430E, 0x68430E, 0x6C4311, 0x722C36, 0x742D37, 0x442816, 0x593616, 0x704414, 0x742D37, 0x742D38, 0x361A1C, 0x451F23, 0x473052, 0x62292F, 0x6F2C33, 0x3F1D1F, 0x453259, 0x45355F, 0x5F2D41, 0x742D36]
        case ("signals", false): return [0xF5DFB8, 0xF5DFB8, 0xF8ECE2, 0xF9EAE2, 0xF9E9E1, 0xF5DFB8, 0xF5DFB8, 0xF9E8CF, 0xFCE7E1, 0xFCE7E1, 0xF6E8D4, 0xF6E3C8, 0xF9E8CF, 0xFCE7E1, 0xFCE7E1, 0xF8ECE2, 0xF8EAE1, 0xEBE1F2, 0xFAE8E1, 0xFBE8E1, 0xF8EAE1, 0xE7E0F6, 0xE7DEF8, 0xF5E4E8, 0xFCE7E1]
        case ("fleet", true): return [0x005852, 0x005853, 0x2F203E, 0x3B2649, 0x482B54, 0x005852, 0x005953, 0x195258, 0x5F3469, 0x61346B, 0x1A3240, 0x17444E, 0x20535B, 0x61346A, 0x61346C, 0x2B1E3B, 0x382347, 0x333673, 0x502E5D, 0x5C3267, 0x322341, 0x303778, 0x2E3A7F, 0x4C336B, 0x61346B]
        case ("fleet", false): return [0xB9E5DF, 0xB9E5DF, 0xEFE7F3, 0xF0E5F3, 0xF2E3F3, 0xB9E5DF, 0xB9E5DF, 0xE0EDEF, 0xF6DEF3, 0xF6DEF3, 0xDCE8EE, 0xCFE6E7, 0xE0ECEF, 0xF6DEF3, 0xF6DEF3, 0xEFE7F3, 0xF0E5F3, 0xDDDEFB, 0xF4E1F3, 0xF5DFF3, 0xEFE6F3, 0xD9DDFD, 0xD7DDFD, 0xEBDFF7, 0xF6DDF2]
        case ("system", true): return [0x2F425D, 0x32425F, 0x2B3343, 0x323B50, 0x3B455B, 0x32425F, 0x324260, 0x4D5870, 0x475571, 0x495673, 0x293346, 0x2F3E56, 0x505A74, 0x495673, 0x495774, 0x293040, 0x2F394B, 0x2F394B, 0x3F4C64, 0x455470, 0x2D3546, 0x2D3647, 0x2B3647, 0x3D4960, 0x495775]
        case ("system", false): return [0xC6D2E1, 0xC6D2E1, 0xEAEDF3, 0xEBEEF3, 0xEBEFF3, 0xC6D2E1, 0xC6D2E1, 0xE1E7EF, 0xEEF1F6, 0xEEF1F6, 0xDDE3EC, 0xD5DCE7, 0xE1E7EF, 0xEEF1F6, 0xEEF1F6, 0xE9EDF1, 0xEAEDF3, 0xC6D1E0, 0xEDEFF4, 0xEEF1F5, 0xE9EDF1, 0xBECBDC, 0xB9C7D9, 0xDEE4EC, 0xEEF1F5]
        default: return grid(forGraphite: dark)
        }
    }

    /// 5×5 grid from the user's three backdrop colours: top-left, top-right and bottom, blended
    /// bilinearly; dark mode deepens them toward black, light mode lifts them toward white.
    private static func customGrid(dark: Bool) -> [UInt32] {
        func rgb(_ h: UInt32) -> SIMD3<Double> { SIMD3(Double(h >> 16 & 255), Double(h >> 8 & 255), Double(h & 255)) }
        let tl = rgb(Theme.customBackdrop[0]), tr = rgb(Theme.customBackdrop[1]), b = rgb(Theme.customBackdrop[2])
        let br = (tr + b) / 2, bl = b
        var out: [UInt32] = []
        for row in 0..<5 {
            for col in 0..<5 {
                let x = Double(col) / 4, y = Double(row) / 4
                let top = tl * (1 - x) + tr * x
                let bottom = bl * (1 - x) + br * x
                var c = top * (1 - y) + bottom * y
                c = dark ? c * 0.55 : c * 0.35 + SIMD3(repeating: 255 * 0.65)
                let v = c.clamped(lowerBound: SIMD3(repeating: 0), upperBound: SIMD3(repeating: 255))
                out.append(UInt32(v.x) << 16 | UInt32(v.y) << 8 | UInt32(v.z))
            }
        }
        return out
    }

    private static func grid(forGraphite dark: Bool) -> [UInt32] {
        Array(repeating: dark ? 0x2A3447 : 0xE9EEF6, count: 25)
    }
}

/// Frosted glass drawn by PullYard itself, matching the approved mockup
/// (docs/ux-overhaul/mockups/liquid-glass/agents.html, `.glass`):
/// in-window blur of what is behind it, a theme-coloured tint, a faint top-down light,
/// a lens rim (bright top-left edge fading to a dim bottom-right edge), a soft top-left sheen
/// and a drop shadow.
struct FrostedGlass<S: Shape>: View {
    let shape: S
    var tint: Color? = nil
    @Environment(\.colorScheme) private var scheme
    @Environment(\.glassOverScroll) private var overScroll

    private var dark: Bool { scheme == .dark }
    private var clear: Bool { Theme.glass == .clear }

    var body: some View {
        fill
            .clipShape(shape)
            .overlay { lensRim }
            .overlay { hairline }
            .overlay { topHighlight }
            .overlay { bottomShade }
            .shadow(color: .black.opacity(dark ? 0.40 : 0.14), radius: 15, y: 10)
            // Flatten the whole glass (fills, rims, masks, shadow) into one cached bitmap layer:
            // drawn once, then only composited. Without this, every mask/shadow layer is
            // re-rendered offscreen on each frame while the chat scrolls underneath (120 Hz jank).
            .padding(Self.shadowRoom)
            .drawingGroup()
            .padding(-Self.shadowRoom)
            .allowsHitTesting(false)
    }

    // Split into small typed pieces so the compiler type-checks quickly (CI timed out).

    private var tintColor: Color { tint ?? Color.syPanel }

    private var tintOpacity: Double {
        if overScroll { return dark ? 0.42 : 0.40 }
        if clear { return dark ? 0.18 : 0.16 }
        return dark ? 0.42 : 0.40
    }

    @ViewBuilder
    private var base: some View {
        if overScroll {
            // Over scrolling content: same look as blurred content under the tint, without a
            // per-frame blur.
            GlassChrome.contentColor(dark: dark)
        } else {
            // The window backdrop is static, so instead of a live blur draw the same backdrop
            // here in window coordinates, boosted like CSS `saturate(180%) brightness(1.05)`.
            WindowBackdropSlice(dark: dark)
        }
    }

    private var fill: some View {
        ZStack {
            base
            tintColor.opacity(tintOpacity)
            topLight
            GlassSheen(opacity: dark ? (clear ? 0.10 : 0.07) : 0.35)
        }
    }

    private var topLight: LinearGradient {
        LinearGradient(colors: [Color.white.opacity(dark ? 0.07 : 0.35), Color.white.opacity(dark ? 0.015 : 0.10)],
                       startPoint: .top, endPoint: .bottom)
    }

    private var lensGradient: LinearGradient {
        let top: Double = dark ? (overScroll ? 0.20 : 0.45) : 0.95
        let bottom: Double = dark ? (overScroll ? 0.06 : 0.12) : 0.10
        let bottomColor: Color = dark ? Color.white : Color.black
        let stops: [Gradient.Stop] = [
            Gradient.Stop(color: Color.white.opacity(top), location: 0),
            Gradient.Stop(color: Color.clear, location: 0.35),
            Gradient.Stop(color: Color.clear, location: 0.65),
            Gradient.Stop(color: bottomColor.opacity(bottom), location: 1),
        ]
        return LinearGradient(stops: stops, startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    private var lensRim: some View { shape.stroke(lensGradient, lineWidth: 1) }

    private var hairline: some View {
        let colour: Color = dark ? Color.white : Color.black
        let opacity: Double = dark ? (overScroll ? 0.07 : 0.14) : 0.08
        return shape.stroke(colour.opacity(opacity), lineWidth: 0.5)
    }

    // CSS `inset 0 1px 0` highlight on top and `inset 0 -1px 0` shade at the bottom.
    private var topHighlight: some View {
        let opacity: Double = dark ? (overScroll ? 0.12 : 0.22) : 0.9
        return shape.stroke(Color.white.opacity(opacity), lineWidth: 2)
            .mask(EdgeStrip(top: true))
            .clipShape(shape)
    }

    private var bottomShade: some View {
        shape.stroke(Color.black.opacity(dark ? 0.25 : 0.06), lineWidth: 2)
            .mask(EdgeStrip(top: false))
            .clipShape(shape)
    }

    private static var shadowRoom: CGFloat { 30 }
}

/// Blurs the window content behind the view (NSVisualEffectView, within-window blending).
/// Neutral material; colour comes from the tint layer above it.
private struct WithinWindowBlur: NSViewRepresentable {
    @Environment(\.colorScheme) private var scheme

    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.blendingMode = .withinWindow
        v.state = .active
        v.material = .hudWindow
        return v
    }

    func updateNSView(_ v: NSVisualEffectView, context: Context) {
        v.appearance = NSAppearance(named: scheme == .dark ? .vibrantDark : .vibrantLight)
    }
}

extension GlassChrome {
    /// Floating chrome inside the chat column and its insets; the column's corners are
    /// concentric with them (outer radius = inner radius + inset).
    static let topPanelRadius: CGFloat = 14
    static let topPanelInset: CGFloat = 10
    static let composerRadius: CGFloat = 18
    static let composerInset: CGFloat = 12
    static var chatTopRadius: CGFloat { topPanelRadius + topPanelInset }
    static var chatBottomRadius: CGFloat { composerRadius + composerInset }

    static var chatShape: UnevenRoundedRectangle {
        UnevenRoundedRectangle(
            topLeadingRadius: chatTopRadius, bottomLeadingRadius: chatBottomRadius,
            bottomTrailingRadius: chatBottomRadius, topTrailingRadius: chatTopRadius,
            style: .continuous
        )
    }
}

/// The chat column's content layer: same colour and rim as `GlassContentLayer`, with corners
/// concentric to the floating top panel and composer.
struct GlassChatContentLayer: ViewModifier {
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        let shape = GlassChrome.chatShape
        content
            .background(GlassChrome.contentColor(dark: scheme == .dark), in: shape)
            .overlay(shape.stroke(Color.white.opacity(scheme == .dark ? 0.08 : 0.5), lineWidth: 0.5))
    }
}

/// The opaque, pre-blended content layer (chat, detail pages) drawn as a rounded card.
/// No clip by default: masking a scroll view costs a pass on every frame.
struct GlassContentLayer: ViewModifier {
    var clip = false
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: GlassChrome.panelRadius, style: .continuous)
        let rim = shape.stroke(Color.white.opacity(scheme == .dark ? 0.08 : 0.5), lineWidth: 0.5)
        if clip {
            content.background(GlassChrome.contentColor(dark: scheme == .dark), in: shape).clipShape(shape).overlay(rim)
        } else {
            content.background(GlassChrome.contentColor(dark: scheme == .dark), in: shape).overlay(rim)
        }
    }
}

/// The design's segmented control: a capsule track (black @ .22) with 2pt padding holding
/// capsule segments; the selected one is text @ .11 with a 0.5pt top highlight. Use it instead of
/// `.pickerStyle(.segmented)` when glass is on (`GlassSegmented.isActive`); with glass off keep
/// the native picker.
struct GlassSegmented<Value: Hashable>: View {
    @Binding var selection: Value
    let options: [(value: Value, title: String)]
    var height: CGFloat = 26
    var fill = false
    /// Tighter segment padding for narrow headers (list columns).
    var compact = false
    @Environment(\.colorScheme) private var scheme
    @Namespace private var ns

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(options.enumerated()), id: \.offset) { _, o in
                let on = o.value == selection
                Button { selection = o.value } label: {
                    Text(o.title)
                        .font(.system(size: 12.5, weight: on ? .semibold : .medium))
                        .foregroundStyle(on ? Color.syText : Color.syMuted)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, compact ? 9 : 12)
                        .frame(maxWidth: fill ? .infinity : nil)
                        .frame(height: height - 4)
                        .background {
                            if on {
                                GlassSelection(shape: Capsule())
                                    .matchedGeometryEffect(id: "sel", in: ns)
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .padding(2)
        .fixedSize(horizontal: !fill, vertical: false)
        .background(Capsule().fill(scheme == .dark ? Color.black.opacity(0.22) : Color.syText.opacity(0.06)))
        .overlay(Capsule().stroke(Color.syText.opacity(scheme == .dark ? 0.06 : 0.08), lineWidth: 0.5))
        .animation(.easeOut(duration: 0.18), value: selection)
    }

    static var isActive: Bool { Theme.usesGlass }
}

// MARK: - One selection style for the whole app (glass on)

extension GlassChrome {
    /// The single selection fill used everywhere under glass: sidebar items, list rows, session
    /// rows, tab chips, segmented controls, menus. Tide tints it with the accent; the other
    /// themes use a neutral lift of the text colour.
    static func selectionFill(dark: Bool) -> Color {
        if Theme.isTide { return Color.syAccent.opacity(dark ? 0.20 : 0.15) }
        return Color.syText.opacity(dark ? 0.09 : 0.07)
    }

    static func hoverFill(dark: Bool) -> Color { Color.syText.opacity(dark ? 0.05 : 0.04) }
}

/// The app-wide selected-row/chip background under glass: `GlassChrome.selectionFill` plus the
/// design's 0.5pt top highlight. Use `GlassSelection(shape: Capsule())` for chips/segments and
/// the default (radius 10) for rows.
struct GlassSelection<S: Shape>: View {
    var shape: S
    var cached = true
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        if cached {
            pill
                .drawingGroup() // one cached bitmap, no live masks while lists scroll
                .allowsHitTesting(false)
        } else {
            pill.allowsHitTesting(false)
        }
    }

    private var pill: some View {
        let dark = scheme == .dark
        return shape.fill(GlassChrome.selectionFill(dark: dark))
            .overlay {
                shape.stroke(Color.white.opacity(dark ? 0.22 : 0.9), lineWidth: 1)
                    .mask(VStack(spacing: 0) { Rectangle().frame(height: 0.75); Spacer(minLength: 0) })
                    .clipShape(shape)
            }
    }
}

extension GlassSelection where S == RoundedRectangle {
    init() { self.shape = RoundedRectangle(cornerRadius: 10, style: .continuous) }
}

// MARK: - Shared glass tokens: cards, pills, buttons (use these, don't copy values)

extension GlassChrome {
    static func cardFill(dark: Bool) -> Color { dark ? Color.black.opacity(0.20) : Color.syText.opacity(0.04) }
    static func cardRing(dark: Bool) -> Color { dark ? Color.white.opacity(0.08) : Color.black.opacity(0.08) }
    static func pillFill(dark: Bool) -> Color { dark ? Color.black.opacity(0.22) : Color.syText.opacity(0.06) }
    static func pillRing(dark: Bool) -> Color { Color.syText.opacity(dark ? 0.06 : 0.08) }
}

private struct GlassCardStyle: ViewModifier {
    var radius: CGFloat
    @Environment(\.colorScheme) private var scheme
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .background(GlassChrome.cardFill(dark: scheme == .dark), in: shape)
            .overlay(shape.strokeBorder(GlassChrome.cardRing(dark: scheme == .dark), lineWidth: 0.5))
    }
}

private struct GlassPillStyle: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    func body(content: Content) -> some View {
        content
            .background(Capsule().fill(GlassChrome.pillFill(dark: scheme == .dark)))
            .overlay(Capsule().strokeBorder(GlassChrome.pillRing(dark: scheme == .dark), lineWidth: 0.5))
    }
}

extension View {
    /// Card inside the content layer: black@.20 / text@.04, 0.5pt ring, radius 12–14.
    func glassCardStyle(radius: CGFloat = 13) -> some View { modifier(GlassCardStyle(radius: radius)) }
    /// Raised capsule control background: black@.22 / text@.06 with a 0.5pt ring.
    func glassPillStyle() -> some View { modifier(GlassPillStyle()) }
}

/// Primary action (Merge, Allow, Fix with agent…): filled tint, radius 9, white 12.5pt semibold.
struct GlassPrimaryButtonStyle: ButtonStyle {
    var tint: Color = .syAccentFill
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12.5, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .frame(height: 26)
            .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(tint.opacity(enabled ? 1 : 0.4)))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5))
            .opacity(configuration.isPressed ? 0.85 : 1)
    }
}

/// Secondary action (Deny, Cancel, Copy, Show all…): capsule pill, 12.5pt muted.
struct GlassPillButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12.5, weight: .medium))
            .foregroundStyle(enabled ? Color.syText : Color.syDim)
            .padding(.horizontal, 12)
            .frame(height: 26)
            .glassPillStyle()
            .opacity(configuration.isPressed ? 0.8 : 1)
    }
}

/// Light, see-through glass for panels that sit over the static theme backdrop in their own
/// window (Settings): a thin tint lets the backdrop colour through, with the same white
/// gradient, lens rim, top highlight and soft shadow as `FrostedGlass`. Flattened to one bitmap.
struct LightGlass<S: Shape>: View {
    let shape: S
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let dark = scheme == .dark
        ZStack {
            Color.syPanel.opacity(dark ? 0.22 : 0.30)
            LinearGradient(colors: [.white.opacity(dark ? 0.10 : 0.45), .white.opacity(dark ? 0.03 : 0.18)],
                           startPoint: .top, endPoint: .bottom)
            GeometryReader { geo in
                RadialGradient(colors: [.white.opacity(dark ? 0.10 : 0.35), .clear],
                               center: .topLeading, startRadius: 0,
                               endRadius: max(geo.size.width, geo.size.height) * 0.6)
            }
        }
        .clipShape(shape)
        .overlay {
            shape.stroke(
                LinearGradient(stops: [
                    .init(color: .white.opacity(dark ? 0.50 : 0.95), location: 0),
                    .init(color: .clear, location: 0.35),
                    .init(color: .clear, location: 0.65),
                    .init(color: .white.opacity(dark ? 0.16 : 0.5), location: 1),
                ], startPoint: .topLeading, endPoint: .bottomTrailing),
                lineWidth: 1
            )
        }
        .overlay { shape.stroke(Color.white.opacity(dark ? 0.16 : 0.5), lineWidth: 0.5) }
        .shadow(color: .black.opacity(dark ? 0.25 : 0.10), radius: 14, y: 8)
        .padding(30)
        .drawingGroup()
        .padding(-30)
        .allowsHitTesting(false)
    }
}

/// Background for sheets and dialog windows under glass: the theme backdrop with the content
/// colour over it, so a sheet reads in the same hue as the main window (never near-black).
/// Glass off: the old opaque surface.
private struct GlassSheetBackground: ViewModifier {
    var fallback: Surface = .panel
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        if GlassChrome.isActive(reduceTransparency: reduceTransparency) {
            content
                .scrollContentBackground(.hidden)
                .background {
                    ZStack {
                        ThemeBackdrop()
                        GlassChrome.contentColor(dark: scheme == .dark).opacity(0.62)
                        LinearGradient(colors: [.white.opacity(scheme == .dark ? 0.05 : 0.25), .clear], startPoint: .top, endPoint: .bottom)
                    }
                    .ignoresSafeArea()
                }
        } else {
            content.surface(fallback)
        }
    }
}

extension View {
    /// Use on the root of every sheet / dialog / popover content under glass.
    func glassSheetBackground(fallback: Surface = .panel) -> some View { modifier(GlassSheetBackground(fallback: fallback)) }
}

/// 1pt strip at the top or bottom edge, used to mask the inner highlight / shade lines.
private struct EdgeStrip: View {
    let top: Bool
    var body: some View {
        VStack(spacing: 0) {
            if !top { Spacer(minLength: 0) }
            Rectangle().frame(height: 1)
            if top { Spacer(minLength: 0) }
        }
    }
}

/// Soft top-left sheen of the glass.
private struct GlassSheen: View {
    let opacity: Double
    var body: some View {
        GeometryReader { geo in
            RadialGradient(colors: [Color.white.opacity(opacity), Color.clear],
                           center: .topLeading, startRadius: 0,
                           endRadius: max(geo.size.width, geo.size.height) * 0.62)
        }
    }
}

/// The window backdrop drawn behind a glass panel in window coordinates (static).
private struct WindowBackdropSlice: View {
    let dark: Bool
    var body: some View {
        GeometryReader { geo in
            let win: CGRect = GlassWindowMetrics.shared.frame
            let me: CGRect = geo.frame(in: .global)
            ThemeBackdrop()
                .frame(width: max(win.width, 1), height: max(win.height, 1))
                .offset(x: win.minX - me.minX, y: win.minY - me.minY)
                .saturation(1.8)
                .brightness(dark ? 0.03 : 0.02)
        }
    }
}
