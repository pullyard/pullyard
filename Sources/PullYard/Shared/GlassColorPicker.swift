import SwiftUI

/// PullYard's own colour well + picker (the system ColorPicker panel does not behave well here).
/// A swatch button opens a popover with a saturation/brightness square, a hue bar, preset
/// swatches and a hex field. The value is committed when a drag ends (or a preset / hex is
/// chosen), so the app's theme is not rebuilt on every drag frame.
struct GlassColorWell: View {
    @Binding var hex: UInt32
    var help = ""
    @State private var open = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Button { open.toggle() } label: {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color(nsColor: NSColor(hex: hex)))
                .frame(width: 30, height: 22)
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Color.white.opacity(scheme == .dark ? 0.25 : 0.6), lineWidth: 1))
                .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help.isEmpty ? "Colour" : help)
        .popover(isPresented: $open, arrowEdge: .bottom) {
            GlassColorPanel(hex: $hex)
        }
    }
}

private struct GlassColorPanel: View {
    @Binding var hex: UInt32
    @State private var h: Double = 0
    @State private var s: Double = 0
    @State private var b: Double = 0
    @State private var hexText = ""
    @State private var original: UInt32 = 0

    private static let presets: [UInt32] = [
        0x0A84FF, 0x5BB8EC, 0x56C2B0, 0x5DBE8A, 0xE8B44C,
        0xEE6F5F, 0xD08BC6, 0x9C8FE0, 0x6B7486, 0x2A3447,
    ]

    private var current: Color { Color(hue: h, saturation: s, brightness: b) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            svSquare.frame(width: 220, height: 150)
            hueBar.frame(width: 220, height: 14)
            HStack(spacing: 6) {
                ForEach(Self.presets, id: \.self) { p in
                    Button { set(hex: p, commit: true) } label: {
                        Circle().fill(Color(nsColor: NSColor(hex: p)))
                            .frame(width: 16, height: 16)
                            .overlay(Circle().strokeBorder(Color.white.opacity(p == hex ? 0.9 : 0.2), lineWidth: p == hex ? 2 : 0.5))
                    }
                    .buttonStyle(.plain)
                }
            }
            HStack(spacing: 8) {
                HStack(spacing: 0) {
                    Rectangle().fill(Color(nsColor: NSColor(hex: original)))
                    Rectangle().fill(current)
                }
                .frame(width: 44, height: 22)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .help("Before / after")
                Text("#").foregroundStyle(Color.syDim)
                TextField("RRGGBB", text: $hexText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5, design: .monospaced))
                    .frame(width: 70)
                    .onSubmit {
                        if let v = UInt32(hexText.trimmingCharacters(in: CharacterSet(charactersIn: "# ")), radix: 16), v <= 0xFFFFFF {
                            set(hex: v, commit: true)
                        }
                    }
                    .padding(.horizontal, 8)
                    .frame(height: 24)
                    .glassPillStyle()
            }
        }
        .padding(14)
        .glassSheetBackground()
        .onAppear { original = hex; set(hex: hex, commit: false) }
    }

    // MARK: Pieces

    private var svSquare: some View {
        GeometryReader { g in
            ZStack {
                Color(hue: h, saturation: 1, brightness: 1)
                LinearGradient(colors: [.white, .white.opacity(0)], startPoint: .leading, endPoint: .trailing)
                LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
                Circle()
                    .strokeBorder(Color.white, lineWidth: 2)
                    .background(Circle().fill(current))
                    .frame(width: 14, height: 14)
                    .shadow(color: .black.opacity(0.4), radius: 2)
                    .position(x: s * g.size.width, y: (1 - b) * g.size.height)
            }
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.white.opacity(0.15), lineWidth: 0.5))
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { v in
                    s = min(max(v.location.x / g.size.width, 0), 1)
                    b = 1 - min(max(v.location.y / g.size.height, 0), 1)
                    hexText = Self.format(Self.toHex(h, s, b))
                }
                .onEnded { _ in commit() })
        }
    }

    private var hueBar: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                LinearGradient(colors: stride(from: 0.0, through: 1.0, by: 1.0 / 6).map { Color(hue: $0, saturation: 1, brightness: 1) },
                               startPoint: .leading, endPoint: .trailing)
                    .clipShape(Capsule())
                Circle()
                    .strokeBorder(Color.white, lineWidth: 2)
                    .background(Circle().fill(Color(hue: h, saturation: 1, brightness: 1)))
                    .frame(width: 16, height: 16)
                    .shadow(color: .black.opacity(0.4), radius: 2)
                    .offset(x: h * (g.size.width - 16))
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { v in
                    h = min(max(v.location.x / g.size.width, 0), 0.999)
                    hexText = Self.format(Self.toHex(h, s, b))
                }
                .onEnded { _ in commit() })
        }
    }

    // MARK: Model

    private func commit() { hex = Self.toHex(h, s, b) }

    private func set(hex v: UInt32, commit: Bool) {
        let c = NSColor(hex: v).usingColorSpace(.sRGB) ?? .gray
        var hh: CGFloat = 0, ss: CGFloat = 0, bb: CGFloat = 0, aa: CGFloat = 0
        c.getHue(&hh, saturation: &ss, brightness: &bb, alpha: &aa)
        h = hh; s = ss; b = bb
        hexText = Self.format(v)
        if commit { hex = v }
    }

    private static func toHex(_ h: Double, _ s: Double, _ b: Double) -> UInt32 {
        let c = NSColor(hue: h, saturation: s, brightness: b, alpha: 1).usingColorSpace(.sRGB) ?? .gray
        return UInt32((c.redComponent * 255).rounded()) << 16 | UInt32((c.greenComponent * 255).rounded()) << 8 | UInt32((c.blueComponent * 255).rounded())
    }

    private static func format(_ v: UInt32) -> String { String(format: "%06X", v) }
}
