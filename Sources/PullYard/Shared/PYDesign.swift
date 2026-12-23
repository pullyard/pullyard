import SwiftUI

struct PYBackdrop: View, Equatable {
    var tints: [Color] = []
    var base: Color = .syWindow
    var strength: Double = 1

    static func == (a: Self, b: Self) -> Bool {
        a.base == b.base
    }

    var body: some View {
        // Under glass the shell's content layer is the backdrop; an opaque window fill here
        // would paint the page black over it.
        (Theme.usesGlass && !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency ? Color.clear : base)
            .ignoresSafeArea()
            .allowsHitTesting(false)
    }
}

struct PYCardSurface: ViewModifier {
    var radius: CGFloat = 12
    var hover = false
    var accent: Color = .syAccent
    var selected = false
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .background {
                shape
                    .fill(Color.syRaised)
                    .overlay { if hover || selected { shape.fill(selected ? accent.opacity(scheme == .dark ? 0.10 : 0.06) : Color.syHover) } }
            }
            .overlay {
                shape.strokeBorder(selected ? accent.opacity(0.55) : (hover ? Color.syLineStrong : Color.syLine), lineWidth: 1)
            }
    }
}

extension View {
    func pyCardSurface(radius: CGFloat = 12, hover: Bool = false, accent: Color = .syAccent, selected: Bool = false) -> some View {
        modifier(PYCardSurface(radius: radius, hover: hover, accent: accent, selected: selected))
    }
}

struct PYGlowDot: View {
    let color: Color
    var size: CGFloat = 9

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

struct PYCountBadge: View {
    let count: Int
    var tint: Color = .syAccent

    var body: some View {
        Text("\(count)")
            .font(.syCaption.monospacedDigit())
            .foregroundStyle(Color.syMuted)
            .countTransition(count)
    }
}

struct PYSearchPill: View {
    @Binding var text: String
    var prompt: String
    var width: CGFloat? = 220
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(focused ? Color.syAccent : Color.syMuted)
            TextField(prompt, text: $text)
                .textFieldStyle(.plain)
                .focused($focused)
            if !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(Color.syDim)
                }
                .buttonStyle(PYPress())
                .accessibilityLabel("Clear search")
            }
        }
        .font(.syCaption)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(width: width)
        .background(Capsule().fill(Color.syRaised))
        .overlay(Capsule().strokeBorder(focused ? Color.syAccent.opacity(0.55) : Color.syLine, lineWidth: 1))
        .animation(Motion.fade, value: focused)
    }
}

struct PYEmptySlot: View {
    var title: String
    var icon: String = "tray"
    var active = false
    var activeTitle: String?
    var tint: Color = .syAccent

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: active ? "arrow.down.circle.fill" : icon)
                .font(.system(size: 18, weight: .medium))
            Text(active ? (activeTitle ?? title) : title)
                .font(.syCaption)
        }
        .foregroundStyle(active ? tint : Color.syDim)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 24)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(active ? tint : Color.syLineStrong, style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
        )
    }
}

struct PYPillMenuLabel: View {
    let icon: String
    let title: String
    var value: String?

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: icon).foregroundStyle(Color.syMuted)
            Text(title).foregroundStyle(value == nil ? Color.syText : Color.syMuted)
            if let value { Text(value).fontWeight(.medium).foregroundStyle(Color.syText) }
        }
        .font(.syCaption.weight(.medium))
    }
}

extension View {
    func pyPill(interactive: Bool = true) -> some View {
        padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Capsule().fill(Color.syRaised))
            .overlay(Capsule().strokeBorder(Color.syLine, lineWidth: 1))
    }
}

struct WindowRootFrame: Layout {
    var minWidth: CGFloat
    var minHeight: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        CGSize(width: max(proposal.width ?? minWidth, minWidth), height: max(proposal.height ?? minHeight, minHeight))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for subview in subviews {
            subview.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
        }
    }
}

struct PYListRowBackground: View {
    let selected: Bool
    var hover = false
    var accent: Color = .syAccent
    var rail: Color?

    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        if GlassChrome.isActive(reduceTransparency: reduceTransparency) {
            glass
        } else {
            flat
        }
    }

    /// Glass: no base fill (the list sits on the backdrop), the app-wide selection and hover.
    private var glass: some View {
        ZStack(alignment: .leading) {
            if selected {
                GlassSelection().background(NativeHighlightOff())
            } else if hover {
                RoundedRectangle(cornerRadius: 10, style: .continuous).fill(GlassChrome.hoverFill(dark: scheme == .dark))
            }
            if let rail {
                Capsule().fill(rail).frame(width: 3).padding(.vertical, 9).padding(.leading, 2)
            }
        }
    }

    private var flat: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        return ZStack(alignment: .leading) {
            Color.syList
            if let rail, !selected {
                shape
                    .fill(rail.opacity(0.06))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
            }
            shape
                .fill(selected ? accent.opacity(0.12) : (hover ? Color.syHover : Color.clear))
                .padding(.horizontal, 6)
                .padding(.vertical, 1)
            if let rail {
                Capsule()
                    .fill(rail)
                    .frame(width: 3)
                    .padding(.vertical, 9)
                    .padding(.leading, 8)
            }
        }
    }
}

struct PYListRow: ViewModifier {
    let selected: Bool
    var trailing: CGFloat = 22
    var rail: Color?
    @State private var hover = false

    func body(content: Content) -> some View {
        if Theme.isBrand {
            content
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onScrollSafeHover { hover = $0 }
                .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: trailing))
                .listRowBackground(PYListRowBackground(selected: selected, hover: hover, rail: rail))
                .listRowSeparator(.hidden)
        } else {
            content
                .listRowSeparator(.visible)
                .listRowSeparatorTint(Color.syLine)
        }
    }
}

extension View {
    func pyListRow(selected: Bool, trailing: CGFloat = 22, rail: Color? = nil) -> some View { modifier(PYListRow(selected: selected, trailing: trailing, rail: rail)) }
}
