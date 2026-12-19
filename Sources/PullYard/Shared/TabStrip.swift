import SwiftUI

struct TabItem<ID: Hashable>: Identifiable {
    let id: ID
    let title: String
    let icon: String
    var badge: String?
    var badgeColor: Color = .secondary
    var badgeLabel: String?
}

struct TabStrip<ID: Hashable>: View {
    let items: [TabItem<ID>]
    @Binding var selection: ID
    var shortcuts = false
    /// Leading/trailing inset under glass (PR detail aligns its strip with the page's 16pt
    /// inset); 8 otherwise and with glass off.
    var glassInset: CGFloat? = nil
    @Namespace private var ns
    @State private var hovered: ID?
    @State private var available: CGFloat = 0
    @State private var fullWidth: CGFloat = 0
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    /// Under glass the tabs are chips: the app-wide selection capsule, a hover capsule, no
    /// accent underline (design rules: one selection colour for the whole app).
    private var glass: Bool { GlassChrome.isActive(reduceTransparency: reduceTransparency) }
    private var inset: CGFloat { glass ? (glassInset ?? 8) : 8 }

    var body: some View {
        let titles = fullWidth == 0 || available == 0 || fullWidth <= available
        strip(titles: titles)
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { available = $0 }
            .clipped()
            .onChange(of: items.map { "\($0.title)|\($0.badge ?? "")" }) { fullWidth = 0 }
            .animation(Motion.smooth, value: selection)
    }

    private func strip(titles: Bool) -> some View {
        HStack(spacing: 2) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                let selected = item.id == selection
                Button {
                    selection = item.id
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: item.icon).imageScale(.small)
                        if titles {
                            Text(item.title).lineLimit(1).fixedSize()
                        }
                        if let badge = item.badge {
                            Text(badge)
                                .contentTransition(.numericText())
                                .animation(Motion.count, value: badge)
                                .font(.syCaption.monospacedDigit().weight(.semibold))
                                .foregroundStyle(item.badgeColor)
                                .lineLimit(1)
                                .fixedSize()
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(glass ? Color.syText.opacity(scheme == .dark ? 0.08 : 0.07) : Color.syLine))
                        }
                    }
                    .font(.syCallout.weight(selected ? .semibold : .regular))
                    .foregroundStyle(selected || hovered == item.id ? Color.syText : Color.syMuted)
                    .padding(.horizontal, titles ? 12 : 10)
                    .padding(.vertical, glass ? 5 : 6)
                    .padding(.vertical, glass ? 0 : 2)
                    .background {
                        if glass {
                            if selected {
                                GlassSelection(shape: Capsule())
                                    .matchedGeometryEffect(id: titles ? "chip" : "chip.compact", in: ns)
                            } else if hovered == item.id {
                                Capsule().fill(GlassChrome.hoverFill(dark: scheme == .dark))
                            }
                        }
                    }
                    .contentShape(glass ? AnyShape(Capsule()) : AnyShape(Rectangle()))
                    .overlay(alignment: .bottom) {
                        if selected, !glass {
                            Rectangle()
                                .fill(Color.sySky)
                                .frame(height: 2)
                                .padding(.horizontal, titles ? 12 : 10)
                                .matchedGeometryEffect(id: titles ? "underline" : "underline.compact", in: ns)
                        }
                    }
                }
                .buttonStyle(PYPress())
                .onScrollSafeHover { h in withAnimation(Motion.fade) { hovered = h ? item.id : (hovered == item.id ? nil : hovered) } }
                .modifier(OptionalShortcut(key: shortcuts && index < 9 ? Character("\(index + 1)") : nil))
                .help(shortcuts && index < 9 ? "\(item.title) (⌥⌘\(index + 1))" : item.title)
                .accessibilityLabel(item.badgeLabel.map { "\(item.title), \($0)" } ?? item.badge.map { "\(item.title), \($0)" } ?? item.title)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .fixedSize()
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { if titles { fullWidth = $0 + 2 * inset } }
        .padding(.horizontal, inset)
    }
}

struct OptionalShortcut: ViewModifier {
    let key: Character?

    func body(content: Content) -> some View {
        if let key {
            content.keyboardShortcut(KeyEquivalent(key), modifiers: [.command, .option])
        } else {
            content
        }
    }
}
