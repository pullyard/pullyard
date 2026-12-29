import SwiftUI

extension WhatsNewKind {
    var symbol: String {
        switch self {
        case .new: "sparkles"
        case .improved: "arrow.up.forward"
        case .fixed: "wrench.adjustable"
        case .security: "lock.shield"
        case .note: "info.circle"
        }
    }

    var tint: Color {
        switch self {
        case .new: .syAccent
        case .improved: .syTeal
        case .fixed: .syAmber
        case .security: .syViolet
        case .note: .syDim
        }
    }
}

struct WhatsNewPanel: View {
    let release: WhatsNewRelease
    let onClose: () -> Void

    @State private var shown = false
    @State private var closing = false

    private let corner: CGFloat = 18

    var body: some View {
        ZStack {
            Color.black.opacity(shown ? 0.32 : 0)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture { dismiss() }
            WhatsNewCard(release: release, meta: meta) {
                WhatsNewSkipButton { dismiss() }
            } footer: {
                WhatsNewFooterBar {
                    WhatsNewChangelogLink(version: release.version)
                    Spacer()
                    Text("\(release.itemCount) changes")
                        .font(.syFootnote.monospacedDigit())
                        .foregroundStyle(Color.syDim)
                    Button("Continue") { dismiss() }
                        .keyboardShortcut(.defaultAction)
                        .glassSheetPrimary(tint: Color.syAccentFill, plainTint: Color.syAccentFill)
                        .controlSize(.large)
                }
            }
            .glassSwitch { $0.glassSheetBackground() } plain: { base in
                base.background {
                    RoundedRectangle(cornerRadius: corner, style: .continuous)
                        .fill(Color.syRaised)
                        .shadow(color: .black.opacity(0.32), radius: 36, y: 16)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: corner, style: .continuous).strokeBorder(Color.syLineStrong, lineWidth: 1))
            .frame(width: 620)
            .frame(maxHeight: 660)
            .padding(36)
            .scaleEffect(shown || Motion.reduced ? 1 : 0.94)
            .offset(y: shown || Motion.reduced ? 0 : 24)
            .opacity(shown ? 1 : 0)
        }
        .onAppear {
            withAnimation(Motion.reduced ? .easeOut(duration: 0.2) : .spring(response: 0.5, dampingFraction: 0.86)) { shown = true }
        }
    }

    private var meta: String {
        let head = "What’s new in \(release.version)"
        guard let date = release.date, !date.isEmpty else { return head }
        return "\(head) · \(date)"
    }

    private func dismiss() {
        guard !closing else { return }
        closing = true
        withAnimation(Motion.reduced ? .easeOut(duration: 0.15) : .timingCurve(0.4, 0, 0.9, 0.6, duration: 0.22)) { shown = false }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.23) { onClose() }
    }
}

struct WhatsNewCard<Trailing: View, Footer: View>: View {
    let release: WhatsNewRelease
    let meta: String
    @ViewBuilder let trailing: Trailing
    @ViewBuilder let footer: Footer

    @State private var revealed = false
    @State private var selected = 0
    @State private var scroll = PYScrollProxy()
    @Namespace private var pill

    var body: some View {
        VStack(spacing: 0) {
            WhatsNewHero(meta: meta, title: release.title, lede: release.lede, compact: release.groups.count > 1) { trailing }
            if release.groups.count > 1 { tabs }
            Rectangle().fill(Color.syLine).frame(height: 1)
            list
            footer
        }
        .onAppear {
            if Motion.reduced { revealed = true } else { DispatchQueue.main.async { revealed = true } }
        }
    }

    private var tabs: some View {
        HStack(spacing: 4) {
            ForEach(release.groups) { group in
                Button { select(group.id) } label: {
                    HStack(spacing: 6) {
                        Image(systemName: group.kind.symbol)
                            .font(.syIcon(10))
                            .foregroundStyle(group.kind.tint)
                        Text(group.title)
                            .font(.syCallout.weight(.medium))
                        Text("\(group.items.count)")
                            .font(.syCaption.monospacedDigit())
                            .foregroundStyle(Color.syDim)
                    }
                    .foregroundStyle(selected == group.id ? Color.syText : Color.syMuted)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 6)
                    .background {
                        if selected == group.id {
                            WhatsNewTabPill()
                                .matchedGeometryEffect(id: "pill", in: pill)
                        }
                    }
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 22)
        .padding(.bottom, 12)
        .reveal(revealed, delay: 0.28)
    }

    private var list: some View {
        PYScrollView(proxy: scroll) {
            VStack(alignment: .leading, spacing: 26) {
                ForEach(release.groups) { group in
                    VStack(alignment: .leading, spacing: 14) {
                        GroupHeader(group: group)
                            .reveal(revealed, delay: delay(for: group.items.first?.id ?? 0) - 0.02)
                        ForEach(group.items) { item in
                            WhatsNewRow(item: item, kind: group.kind)
                                .reveal(revealed, delay: delay(for: item.id))
                        }
                    }
                    .pyScrollID(group.id)
                }
            }
            .padding(.horizontal, 28)
            .padding(.top, 20)
            .padding(.bottom, 24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func delay(for index: Int) -> Double {
        0.32 + Double(min(index, 12)) * 0.04
    }

    private func select(_ id: Int) {
        withAnimation(Motion.reduced ? nil : .spring(response: 0.36, dampingFraction: 0.82)) { selected = id }
        scroll.scrollTo(id, anchor: .top)
    }
}

struct WhatsNewHero<Trailing: View>: View {
    let meta: String
    let title: String
    let lede: String
    var compact = false
    @ViewBuilder let trailing: Trailing

    @State private var drawn: Double = 0
    @State private var revealed = false

    var body: some View {
        HStack(alignment: .top, spacing: 18) {
            DrawnShipMark(progress: drawn)
                .frame(width: 56, height: 56)
                .background(Circle().fill(Color.syAccent.opacity(0.10)))
                .overlay(Circle().strokeBorder(Color.syAccent.opacity(0.18), lineWidth: 1))
                .scaleEffect(revealed || Motion.reduced ? 1 : 0.7)
                .animation(Motion.reduced ? nil : .spring(response: 0.6, dampingFraction: 0.7).delay(0.08), value: revealed)
            VStack(alignment: .leading, spacing: 6) {
                Text(meta)
                    .font(.syFootnote.weight(.medium))
                    .foregroundStyle(Color.syDim)
                    .contentTransition(.opacity)
                    .reveal(revealed, delay: 0.10)
                Text(title)
                    .font(.sy(size: 24, weight: .semibold))
                    .foregroundStyle(Color.syText)
                    .fixedSize(horizontal: false, vertical: true)
                    .contentTransition(.opacity)
                    .reveal(revealed, delay: 0.16)
                if !lede.isEmpty {
                    Text(lede)
                        .font(.syBody)
                        .foregroundStyle(Color.syMuted)
                        .lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .reveal(revealed, delay: 0.22)
                }
            }
            Spacer(minLength: 0)
            trailing
                .reveal(revealed, delay: 0.3)
        }
        .padding(.horizontal, 28)
        .padding(.top, 26)
        .padding(.bottom, compact ? 16 : 22)
        .background(alignment: .topLeading) {
            RadialGradient(colors: [Color.syAccent.opacity(0.16), .clear], center: .topLeading, startRadius: 0, endRadius: 380)
                .opacity(revealed ? 1 : 0)
                .animation(.easeOut(duration: 0.9), value: revealed)
                .allowsHitTesting(false)
        }
        .onAppear {
            guard !Motion.reduced else {
                drawn = 1
                revealed = true
                return
            }
            withAnimation(.linear(duration: 1.4).delay(0.15)) { drawn = 1 }
            DispatchQueue.main.async { revealed = true }
        }
    }
}

/// The selected group tab: `GlassSelection` capsule under glass, the old selected pill otherwise.
private struct WhatsNewTabPill: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        if GlassChrome.isActive(reduceTransparency: reduceTransparency) {
            GlassSelection(shape: Capsule())
        } else {
            Capsule()
                .fill(Color.sySelected)
                .overlay(Capsule().strokeBorder(Color.syLine, lineWidth: 1))
        }
    }
}

struct WhatsNewFooterBar<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        HStack(spacing: 12) { content }
            .padding(.horizontal, 24)
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity)
            .glassSwitch { $0.glassSheetPills() } plain: { $0.background(Color.syBar.opacity(0.7)) }
            .overlay(alignment: .top) { Rectangle().fill(Color.syLine).frame(height: 1) }
    }
}

struct WhatsNewChangelogLink: View {
    let version: String

    var body: some View {
        Button { openInBrowser(Updater.changelogURL(version)) } label: {
            HStack(spacing: 4) {
                Text("Full changelog")
                Image(systemName: "arrow.up.right").font(.syIcon(9))
            }
        }
        .buttonStyle(.link)
    }
}

struct WhatsNewSkipButton: View {
    var title = "Skip"
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.syCallout.weight(.medium))
                .foregroundStyle(hover ? Color.syText : Color.syMuted)
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .glassSwitch { base in
                    base.glassPillStyle()
                } plain: { base in
                    base.background(Capsule().fill(hover ? Color.sySelected : Color.syHover))
                }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .keyboardShortcut(.cancelAction)
        .onHover { hover = $0 }
        .animation(Motion.quick, value: hover)
        .help("\(title) (Esc)")
    }
}

private struct DrawnShipMark: View, Animatable {
    var progress: Double

    var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    var body: some View {
        ShipLineMark(progress: progress, size: 34, color: .syAccent, lineWidth: 1.8)
    }
}

private struct GroupHeader: View {
    let group: WhatsNewGroup

    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: group.kind.symbol)
                .font(.syIcon(11))
                .foregroundStyle(group.kind.tint)
                .frame(width: 24, height: 24)
                .background(Circle().fill(group.kind.tint.opacity(0.14)))
            Text(group.title)
                .font(.syHeadline)
                .foregroundStyle(Color.syText)
            Text("\(group.items.count)")
                .font(.syFootnote.monospacedDigit())
                .foregroundStyle(Color.syDim)
        }
    }
}

private struct WhatsNewRow: View {
    let item: WhatsNewItem
    let kind: WhatsNewKind

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Circle()
                .fill(kind.tint)
                .frame(width: 6, height: 6)
                .offset(y: -2)
                .padding(.leading, 9)
            VStack(alignment: .leading, spacing: 3) {
                if let headline = item.headline {
                    Text(headline)
                        .font(.syBody.weight(.semibold))
                        .foregroundStyle(Color.syText)
                }
                Text(item.text)
                    .font(.syBody)
                    .foregroundStyle(item.headline == nil ? Color.syText : Color.syMuted)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct Reveal: ViewModifier {
    let on: Bool
    let delay: Double

    func body(content: Content) -> some View {
        content
            .opacity(on ? 1 : 0)
            .offset(y: on || Motion.reduced ? 0 : 10)
            .animation(Motion.reduced ? .easeOut(duration: 0.2) : Motion.curve(0.6).delay(delay), value: on)
    }
}

extension View {
    func reveal(_ on: Bool, delay: Double) -> some View { modifier(Reveal(on: on, delay: delay)) }
}
