import SwiftUI

// Glass styling for the list column (every PR section, Stacks, Notifications), modelled on the
// Agents sessions list in docs/ux-overhaul/mockups/liquid-glass/agents.html (`.srow`, `.open`).
// Everything here only changes the look when glass is on; with glass off each helper falls back
// to the exact view it replaces.

/// The list of a list column. Under glass it is drawn by hand like the Agents sessions list: a
/// lazy stack in a scroll view, with no `NSTableView`, so AppKit has no selection highlight of its
/// own to paint over `GlassSelection`. With glass off it is the native `List`.
///
/// Rows use `.tag(value)` for the native list and `.glassListRow(selected:select:)` for the drawn
/// one. `items` are the selectable rows in display order, for the arrow keys.
struct ColumnList<Item: Identifiable, Value: Hashable, Content: View>: View {
    @Binding var selection: Value?
    let items: [Item]
    let value: (Item) -> Value
    @ViewBuilder let content: Content
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @FocusState private var focused: Bool

    var body: some View {
        if GlassChrome.isActive(reduceTransparency: reduceTransparency) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) { content }
                        .padding(.horizontal, 2)
                        .padding(.vertical, 6)
                }
                .focusable()
                .focused($focused)
                .focusEffectDisabled()
                .simultaneousGesture(TapGesture().onEnded { focused = true })
                .onKeyPress(.downArrow) { move(1, proxy) }
                .onKeyPress(.upArrow) { move(-1, proxy) }
            }
        } else {
            List(selection: $selection) { content }
        }
    }

    private func move(_ delta: Int, _ proxy: ScrollViewProxy) -> KeyPress.Result {
        guard let next = Self.next(items.map(value), from: selection, delta) else { return .ignored }
        selection = value(items[next])
        proxy.scrollTo(items[next].id)
        return .handled
    }

    static func next(_ values: [Value], from current: Value?, _ delta: Int) -> Int? {
        guard !values.isEmpty else { return nil }
        guard let index = values.firstIndex(where: { $0 == current }) else { return delta > 0 ? 0 : values.count - 1 }
        return min(max(index + delta, 0), values.count - 1)
    }
}

/// A list row: no opaque fill, no separators, hover = `GlassChrome.hoverFill`, selection =
/// `GlassSelection()` (radius 10). Static fills only, so scrolling stays cheap.
private struct GlassListRow: ViewModifier {
    let selected: Bool
    var trailing: CGFloat
    var rail: Color?
    let select: () -> Void
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var hover = false

    func body(content: Content) -> some View {
        if GlassChrome.isActive(reduceTransparency: reduceTransparency) {
            content
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(GlassListRowBackground(selected: selected, hover: hover, rail: rail))
                .contentShape(Rectangle())
                .onScrollSafeHover { hover = $0 }
                .onTapGesture(perform: select)
                .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
                .accessibilityAction(.default, select)
        } else {
            content.pyListRow(selected: selected, trailing: trailing, rail: rail)
        }
    }
}

struct GlassListRowBackground: View {
    let selected: Bool
    var hover = false
    var rail: Color?
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        ZStack(alignment: .leading) {
            if selected {
                GlassSelection()
            } else if hover {
                shape.fill(GlassChrome.hoverFill(dark: scheme == .dark))
            }
            if let rail {
                Capsule().fill(rail).frame(width: 3).padding(.vertical, 10).padding(.leading, 2)
            }
        }
        .padding(.vertical, 1)
    }
}

extension View {
    /// `pyListRow` that switches to the glass sessions-list look when glass is on.
    func glassListRow(selected: Bool, trailing: CGFloat = 22, rail: Color? = nil, select: @escaping () -> Void) -> some View {
        modifier(GlassListRow(selected: selected, trailing: trailing, rail: rail, select: select))
    }

    /// The design's raised capsule pill (sort / filter / help buttons): black@.22 (dark) or
    /// text@.06 (light) with a 0.5pt text@.06 ring. With glass off: the old `pyPill()`.
    func glassPill(height: CGFloat = 26, horizontal: CGFloat = 11) -> some View {
        modifier(GlassPillModifier(height: height, horizontal: horizontal))
    }

    /// Menu style for the list-header pills. `.borderlessButton` re-tints the label with the
    /// accent colour, so under glass use a plain button menu (label keeps its muted colour).
    /// Glass off: unchanged `.borderlessButton`.
    @ViewBuilder
    func listPillMenuStyle() -> some View {
        if GlassSegmented<Int>.isActive {
            self.menuStyle(.button).buttonStyle(.plain)
        } else {
            self.menuStyle(.borderlessButton)
        }
    }
}

private struct GlassPillModifier: ViewModifier {
    let height: CGFloat
    let horizontal: CGFloat

    func body(content: Content) -> some View {
        if GlassSegmented<Int>.isActive {
            content
                .padding(.horizontal, horizontal)
                .frame(height: height)
                .glassPillStyle()
                .contentShape(Capsule())
        } else {
            content.pyPill()
        }
    }
}

/// Sort-menu label for the glass pill: icon + 12.5pt muted text.
struct ListPillLabel: View {
    let icon: String
    let title: String

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: icon).font(.system(size: 11, weight: .medium))
            Text(title).font(.system(size: 12.5, weight: .medium))
        }
        .foregroundStyle(Color.syMuted)
    }
}

/// A rounded tinted banner (rules: "Banners"): colour@.12 fill, 0.5pt colour@.25 ring, radius 10.
struct GlassBannerBackground: View {
    var color: Color = .syAccent

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        shape.fill(color.opacity(0.12))
            .overlay(shape.strokeBorder(color.opacity(0.25), lineWidth: 0.5))
    }
}

/// The state segmented control of a list header: `GlassSegmented` under glass, the native
/// segmented picker otherwise (unchanged).
struct ListStatePicker<Value: Hashable>: View {
    @Binding var selection: Value
    let options: [(value: Value, title: String)]
    var fill = false
    var tint: Color?

    var body: some View {
        if GlassSegmented<Value>.isActive {
            GlassSegmented(selection: $selection, options: options, fill: fill, compact: true)
                .accessibilityElement(children: .contain)
                .accessibilityLabel("State")
        } else {
            Picker("", selection: $selection) {
                ForEach(Array(options.enumerated()), id: \.offset) { _, o in Text(o.title).tag(o.value) }
            }
            .pickerStyle(.segmented)
            .tint(tint)
            .labelsHidden()
            .accessibilityLabel("State")
        }
    }
}

/// A count chip on a list row ("3 to fix"): a capsule under glass (chips are capsules), the
/// shared `ChipView` otherwise (unchanged).
struct ListRowChip: View {
    let text: String
    var color: Color = .syMuted

    var body: some View {
        if GlassSegmented<Int>.isActive {
            Text(text)
                .font(.sy(size: 11, weight: .medium))
                .lineLimit(1)
                .foregroundStyle(color)
                .padding(.horizontal, 7)
                .frame(height: TextZoom.shared.size(18))
                .background(Capsule().fill(color.opacity(0.12)))
                .overlay(Capsule().strokeBorder(color.opacity(0.25), lineWidth: 0.5))
                .fixedSize()
        } else {
            ChipView(text: text, color: color)
        }
    }
}
