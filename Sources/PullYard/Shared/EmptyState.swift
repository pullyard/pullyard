import SwiftUI

struct Keycap: View {
    let key: String
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let cap = Text(key)
            .font(.sy(size: 11, weight: .medium, design: .monospaced))
            .foregroundStyle(Color.syText)
            .padding(.horizontal, 6)
            .frame(minWidth: TextZoom.shared.size(22), minHeight: TextZoom.shared.size(20))
        if Theme.usesGlass {
            // Glass: a raised control (shared pill fill + 0.5pt ring), no solid fill.
            let dark = scheme == .dark
            let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
            cap
                .background(shape.fill(GlassChrome.pillFill(dark: dark)))
                .overlay(shape.strokeBorder(GlassChrome.pillRing(dark: dark), lineWidth: 0.5))
        } else {
            cap
                .background(RoundedRectangle(cornerRadius: Radius.xs).fill(Color.syRaised))
                .overlay(RoundedRectangle(cornerRadius: Radius.xs).strokeBorder(Color.syLineStrong, lineWidth: 1))
        }
    }
}

struct HarborWaves: View {
    var body: some View {
        Canvas { ctx, size in
            for (i, y) in [size.height * 0.35, size.height * 0.8].enumerated() {
                var p = Path()
                let inset = size.width * (i == 0 ? 0 : 0.12)
                let w = size.width - inset * 2
                p.move(to: CGPoint(x: inset, y: y))
                let steps = 4
                for s in 0..<steps {
                    let x0 = inset + w * CGFloat(s) / CGFloat(steps)
                    let x1 = inset + w * CGFloat(s + 1) / CGFloat(steps)
                    let dip: CGFloat = s.isMultiple(of: 2) ? -4 : 4
                    p.addQuadCurve(to: CGPoint(x: x1, y: y), control: CGPoint(x: (x0 + x1) / 2, y: y + dip))
                }
                ctx.stroke(p, with: .color(Color.syHarborLine.opacity(i == 0 ? 1 : 0.6)), style: StrokeStyle(lineWidth: 2, lineCap: .round))
            }
        }
        .accessibilityHidden(true)
    }
}

struct BrandAurora: View {
    var body: some View {
        Color.clear
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

struct PYEmptyState: View {
    var key = "detail-empty"
    var title: String
    var message: String
    var shortcuts: [(key: String, label: String)] = []
    var aurora = true
    var nextUp = false

    var body: some View {
        VStack(spacing: 10) {
            DrawnLogoMark(key: key, size: 40)
                .padding(.bottom, 4)
            Text(title)
                .font(.sy(size: 17, weight: .semibold))
                .foregroundStyle(Color.syText)
                .multilineTextAlignment(.center)
            Text(message)
                .font(.syCallout)
                .foregroundStyle(Color.syMuted)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
            if !shortcuts.isEmpty {
                ShortcutHints(shortcuts: shortcuts)
                    .padding(.top, 6)
            }
            if nextUp {
                VStack(spacing: 14) {
                    NextUpPanel()
                    FirstRunChecklist()
                }
                .padding(.top, 18)
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .accessibilityElement(children: .contain)
    }
}

struct ShortcutHints: View {
    let shortcuts: [(key: String, label: String)]

    var body: some View {
        HStack(spacing: 16) {
            ForEach(shortcuts, id: \.key) { item in
                HStack(spacing: 6) {
                    Keycap(key: item.key)
                    Text(item.label).font(.syCaption).foregroundStyle(Color.syMuted)
                }
            }
        }
    }
}

struct QuietDetailPlaceholder: View {
    var line: String
    var shortcuts: [(key: String, label: String)] = [("⌘L", "Open by link"), ("⌘K", "Command palette"), ("⌘/", "Shortcuts")]

    var body: some View {
        VStack(spacing: 12) {
            ShipLineMark(size: 32)
            Text(line)
                .font(Theme.usesGlass ? .sy(size: 13, weight: .semibold) : .syCallout)
                .foregroundStyle(Color.syMuted)
                .multilineTextAlignment(.center)
            if !shortcuts.isEmpty {
                ShortcutHints(shortcuts: shortcuts)
                    .padding(.top, 4)
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
    }
}
