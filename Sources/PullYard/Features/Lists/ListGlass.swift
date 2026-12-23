import AppKit
import SwiftUI

// Glass styling for the list column (every PR section, Stacks, Notifications), modelled on the
// Agents sessions list in docs/ux-overhaul/mockups/liquid-glass/agents.html (`.srow`, `.open`).
// Everything here only changes the look when glass is on; with glass off each helper falls back
// to the exact view it replaces.

/// A list row: no opaque fill, no separators, hover = `GlassChrome.hoverFill`, selection =
/// `GlassSelection()` (radius 10). Static fills only, so scrolling stays cheap.
private struct GlassListRow: ViewModifier {
    let selected: Bool
    var trailing: CGFloat
    var rail: Color?
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var hover = false

    func body(content: Content) -> some View {
        if GlassChrome.isActive(reduceTransparency: reduceTransparency) {
            content
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onScrollSafeHover { hover = $0 }
                .listRowInsets(EdgeInsets(top: 7, leading: 6, bottom: 7, trailing: 6))
                .listRowBackground(GlassListRowBackground(selected: selected, hover: hover, rail: rail))
                .listRowSeparator(.hidden)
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
                GlassSelection().background(NativeHighlightOff())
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

/// Keeps AppKit's blue selection highlight off for one table while glass is on. SwiftUI sets the
/// style again when it updates a `List`, so setting it once is not enough.
@MainActor
final class NativeHighlightGuard {
    private static var key: UInt8 = 0
    private var observation: NSKeyValueObservation?

    static func attach(to table: NSTableView) {
        silence(table)
        guard objc_getAssociatedObject(table, &key) == nil else { return }
        let guardian = NativeHighlightGuard()
        guardian.observation = table.observe(\.selectionHighlightStyle) { table, _ in
            MainActor.assumeIsolated { silence(table) }
        }
        objc_setAssociatedObject(table, &key, guardian, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }

    private static func silence(_ table: NSTableView) {
        let glass = GlassChrome.isActive(reduceTransparency: NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency)
        guard glass, table.selectionHighlightStyle != .none else { return }
        table.selectionHighlightStyle = .none
    }
}

/// Sits behind the selected row only (no cost for the other rows) and guards the table it is in,
/// however late that table was created.
struct NativeHighlightOff: NSViewRepresentable {
    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ nsView: Probe, context: Context) { nsView.guardTable() }

    final class Probe: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guardTable()
        }

        func guardTable() {
            var view = superview
            while let v = view {
                if let table = v as? NSTableView { return NativeHighlightGuard.attach(to: table) }
                view = v.superview
            }
        }
    }
}

extension View {
    /// `pyListRow` that switches to the glass sessions-list look when glass is on.
    func glassListRow(selected: Bool, trailing: CGFloat = 22, rail: Color? = nil) -> some View {
        modifier(GlassListRow(selected: selected, trailing: trailing, rail: rail))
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
