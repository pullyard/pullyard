import AppKit
import SwiftUI

// The main window's toolbar under glass chrome, matching the approved mockup
// (docs/ux-overhaul/mockups/liquid-glass/agents.html, `.toolbar`): PullYard's own frosted capsules
// instead of the system Liquid Glass. The sidebar toggle sits in a 36 pt capsule, the trailing
// actions share one 36 pt capsule, and the search field is a 300 × 36 capsule 12 pt from the
// window's trailing edge. Glass off (or Reduce Transparency) keeps the native toolbar untouched.

extension EnvironmentValues {
    /// True inside the main window's shell while glass chrome is drawn. Toolbar helpers
    /// (`panelToolbar`, `toolbarSearch`, `RefreshPill`) switch to the custom glass look only then,
    /// so detached windows and the opaque layout keep the native toolbar.
    @Entry var glassShellToolbar = false
}

enum GlassToolbarMetrics {
    static let height: CGFloat = 36
    static let searchWidth: CGFloat = 292
    /// Gap between the trailing action capsule and the search capsule.
    static let groupGap: CGFloat = 10
    /// The action capsule's padding around the toolbar's own item frames. The mockup pads its
    /// 28 pt buttons by 4 (leading) and 6 (trailing); toolbar buttons are ~32 pt wide, so 2 and 4.
    static let groupLeadingPad: CGFloat = 2
    static let groupTrailingPad: CGFloat = 4
    /// Space the window keeps between the search capsule and its trailing edge.
    static let trailingInset: CGFloat = 12
    /// The toolbar's own trailing margin (measured on macOS 26/27), which the search item tops
    /// up to `trailingInset`.
    static let nativeTrailingMargin: CGFloat = 8
    static var glyph: Font { .syIcon(13, weight: .regular) }
}

/// Hides the system glass macOS 26 draws behind toolbar items; we draw our own capsules.
struct NoSharedToolbarBackground<C: ToolbarContent>: ToolbarContent {
    let content: C

    var body: some ToolbarContent {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            content.sharedBackgroundVisibility(.hidden)
        } else {
            content
        }
        #else
        content
        #endif
    }
}

struct NoSharedCustomizableToolbarBackground<C: CustomizableToolbarContent>: CustomizableToolbarContent {
    var hidden = true
    let content: C

    var body: some CustomizableToolbarContent {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            content.sharedBackgroundVisibility(hidden ? .hidden : .automatic)
        } else {
            content
        }
        #else
        content
        #endif
    }
}

// MARK: - Search

/// What a list column asks the toolbar search field to edit.
struct ToolbarSearchSpec: Equatable {
    let prompt: String
    let text: Binding<String>
    private let value: String

    init(prompt: String, text: Binding<String>) {
        self.prompt = prompt
        self.text = text
        self.value = text.wrappedValue
    }

    static func == (a: Self, b: Self) -> Bool { a.prompt == b.prompt && a.value == b.value }
}

struct ToolbarSearchPreference: PreferenceKey {
    static let defaultValue: ToolbarSearchSpec? = nil

    static func reduce(value: inout ToolbarSearchSpec?, nextValue: () -> ToolbarSearchSpec?) {
        if let next = nextValue() { value = next }
    }
}

/// Hosts the glass search field. It is declared after every column of the shell so the toolbar
/// lays it out last (rightmost), after the detail column's own items, like `.searchable` did.
struct GlassToolbarSearchHost: ViewModifier {
    let enabled: Bool

    func body(content: Content) -> some View {
        if enabled {
            content.overlayPreferenceValue(ToolbarSearchPreference.self) { spec in
                if let spec {
                    Color.clear
                        .frame(width: 0, height: 0)
                        .allowsHitTesting(false)
                        .toolbar {
                            NoSharedToolbarBackground(content: ToolbarItem(placement: .primaryAction) {
                                GlassToolbarSearchField(spec: spec)
                            })
                        }
                }
            }
        } else {
            content
        }
    }
}

struct GlassToolbarSearchField: View {
    let spec: ToolbarSearchSpec
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(GlassToolbarMetrics.glyph)
                .foregroundStyle(Color.syDim)
                .accessibilityHidden(true)
            TextField(text: spec.text, prompt: Text(spec.prompt).foregroundStyle(Color.syDim)) {
                Text(spec.prompt)
            }
            .textFieldStyle(.plain)
            .font(.sy(size: 13))
            .foregroundStyle(Color.syText)
            .focused($focused)
            .frame(maxWidth: .infinity)
            .onExitCommand { spec.text.wrappedValue = ""; focused = false }
            if !spec.text.wrappedValue.isEmpty {
                Button { spec.text.wrappedValue = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.syIcon(12, weight: .regular))
                        .foregroundStyle(Color.syDim)
                }
                .buttonStyle(.plain)
                .help("Clear search")
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 14)
        .frame(width: GlassToolbarMetrics.searchWidth, height: GlassToolbarMetrics.height)
        .pyGlassCapsule()
        .background(GlassToolbarSearchMarker())
        // The toolbar puts no gap between the last action and this item and keeps a 4 pt
        // trailing margin; pad to the mockup's 10 pt gap and 12 pt window inset.
        .padding(.leading, GlassToolbarMetrics.groupGap + GlassToolbarMetrics.groupTrailingPad)
        .padding(.trailing, GlassToolbarMetrics.trailingInset - GlassToolbarMetrics.nativeTrailingMargin)
        // Room for the capsule's rim and shadow: the toolbar clips its items at their bounds.
        .padding(.vertical, 2)
        .padding(.trailing, 4)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(spec.prompt)
    }
}

/// Lets the toolbar group backdrop recognise the search item among the toolbar's item views.
private struct GlassToolbarSearchMarker: NSViewRepresentable {
    final class Marker: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> Marker { Marker() }
    func updateNSView(_ nsView: Marker, context: Context) {}
}

// MARK: - Sidebar toggle

/// The sidebar toggle's 36 pt glass capsule (28 pt hit area, 15 pt glyph).
struct GlassToolbarIconButton: View {
    let systemImage: String
    let label: String
    var help: String? = nil
    let action: () -> Void

    @State private var hover = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        // Not a Button: macOS 26 draws its own square hover bezel behind toolbar buttons, which
        // showed through next to the round capsule. A tappable capsule with its own hover instead.
        Image(systemName: systemImage)
            .font(GlassToolbarMetrics.glyph)
            .foregroundStyle(hover ? Color.syText : Color.syMuted)
            .frame(width: 28, height: 28)
            .background(Circle().fill(hover ? GlassChrome.hoverFill(dark: scheme == .dark) : .clear))
            .padding(4)
            .pyGlassCapsule()
            .contentShape(Circle())
            .onHover { hover = $0 }
            .help(help ?? label)
            .onTapGesture(perform: action)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { action() }
        // The toolbar places the first leading item 5 pt right of the mockup's x 82 and the
        // window title 4.5 pt after it (mockup: 12.5). Shift the capsule without moving the
        // layout, and widen the item so the title lands at the mockup's x 130.5.
        .offset(x: -5)
        .padding(.trailing, 3)
        .accessibilityLabel(label)
    }
}

/// A trailing toolbar action. Under the glass shell: the mockup's `.tbtn` — a 13 pt regular
/// glyph in a 28 pt frame, muted, no system bezel (a plain `Label` lets the toolbar size the
/// symbol itself, ~15 pt). Elsewhere the native toolbar `Label` exactly as before.
struct GlassToolbarAction: View {
    let title: String
    let systemImage: String
    let action: () -> Void
    @Environment(\.glassShellToolbar) private var glassShell
    @Environment(\.isEnabled) private var enabled

    init(_ title: String, systemImage: String, action: @escaping () -> Void) {
        self.title = title
        self.systemImage = systemImage
        self.action = action
    }

    var body: some View {
        if glassShell {
            Button(action: action) {
                Image(systemName: systemImage)
                    .font(GlassToolbarMetrics.glyph)
                    .foregroundStyle(Color.syMuted.opacity(enabled ? 1 : 0.5))
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(title)
        } else {
            Button(action: action) { Label(title, systemImage: systemImage) }
        }
    }
}

/// Toggles in the glass toolbar (e.g. Repositories' "Hide archived"): the same 13 pt muted glyph
/// in a 28 pt frame as `GlassToolbarAction`, no square system highlight. On shows the app-wide
/// selection (`GlassSelection`, round) and a full-strength glyph.
struct GlassToolbarToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        GlassToolbarToggleBody(configuration: configuration)
    }
}

private struct GlassToolbarToggleBody: View {
    let configuration: ToggleStyleConfiguration
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        let on = configuration.isOn
        Button { configuration.isOn.toggle() } label: {
            configuration.label
                .labelStyle(.iconOnly)
                .font(GlassToolbarMetrics.glyph)
                .foregroundStyle((on ? Color.syText : Color.syMuted).opacity(enabled ? 1 : 0.5))
                .frame(width: 28, height: 28)
                .background { if on { GlassSelection(shape: Circle()) } }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

// MARK: - Trailing action group

/// One glass capsule behind the toolbar's trailing actions (the items just left of the search
/// field). Toolbar items from different views (the list column's actions, the refresh pill, the
/// detail column's inspector toggle) are separate AppKit items, so no SwiftUI view can wrap them;
/// instead this reads their frames from the window's toolbar and draws the capsule behind them,
/// under the transparent title bar. It re-measures only when the toolbar changes (items added or
/// removed, an item resizing, the window resizing), never per frame.
struct ToolbarGroupBackdrop: View {
    @State private var rect: CGRect = .zero

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear
            if rect.width > 0 {
                Color.clear
                    .frame(width: rect.width, height: rect.height)
                    .pyGlassCapsule()
                    .offset(x: rect.minX, y: rect.minY)
            }
            ToolbarGroupProbe(rect: $rect)
        }
        .allowsHitTesting(false)
    }
}

private struct ToolbarGroupProbe: NSViewRepresentable {
    @Binding var rect: CGRect

    func makeNSView(context: Context) -> Probe {
        let view = Probe()
        view.report = report
        return view
    }

    func updateNSView(_ view: Probe, context: Context) {
        view.report = report
    }

    private func report(_ r: CGRect) {
        if r != rect { rect = r }
    }

    final class Probe: NSView {
        var report: ((CGRect) -> Void)?
        private var observers: [NSObjectProtocol] = []
        private var itemObservers: [NSObjectProtocol] = []
        private var watched: [ObjectIdentifier] = []
        private var pending = false
        private var sweep: Timer?

        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stopObserving()
            guard let window else { return }
            let center = NotificationCenter.default
            for name in [NSWindow.didResizeNotification, NSWindow.didChangeOcclusionStateNotification] {
                observers.append(center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.schedule() }
                })
            }
            if let toolbar = window.toolbar {
                for name in [NSToolbar.didRemoveItemNotification, NSToolbar.willAddItemNotification] {
                    observers.append(center.addObserver(forName: name, object: toolbar, queue: .main) { [weak self] _ in
                        MainActor.assumeIsolated { self?.schedule(settle: true) }
                    })
                }
            }
            // SwiftUI sometimes fills a toolbar item in place (no add/remove, a view we were not
            // yet watching), so a slow sweep catches what the notifications miss. It only reads
            // a handful of frames and publishes nothing unless the capsule moved.
            let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.measure()
                }
            }
            timer.tolerance = 0.5
            RunLoop.main.add(timer, forMode: .common)
            sweep = timer
            schedule(settle: true)
        }

        override func layout() {
            super.layout()
            schedule()
        }

        deinit {
            sweep?.invalidate()
            for o in observers + itemObservers { NotificationCenter.default.removeObserver(o) }
        }

        private func stopObserving() {
            sweep?.invalidate()
            sweep = nil
            for o in observers + itemObservers { NotificationCenter.default.removeObserver(o) }
            observers = []
            itemObservers = []
            watched = []
        }

        /// Coalesces bursts of notifications into one measurement on the next run-loop turn;
        /// `settle` also re-measures once more after new items have laid out.
        private func schedule(settle: Bool = false) {
            if !pending {
                pending = true
                DispatchQueue.main.async { [weak self] in
                    self?.pending = false
                    self?.measure()
                }
            }
            if settle {
                for delay in [0.3, 1.0] {
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.measure() }
                }
            }
        }

        private func watchFrames(of views: [NSView]) {
            let ids = views.map(ObjectIdentifier.init)
            guard ids != watched else { return }
            watched = ids
            let center = NotificationCenter.default
            for o in itemObservers { center.removeObserver(o) }
            itemObservers = []
            for v in views {
                v.postsFrameChangedNotifications = true
                itemObservers.append(center.addObserver(forName: NSView.frameDidChangeNotification, object: v, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.schedule() }
                })
            }
        }

        private static func isSearch(_ view: NSView) -> Bool {
            view is GlassToolbarSearchMarker.Marker || view.subviews.contains(where: isSearch)
        }

        private func measure() {
            guard let window, let toolbar = window.toolbar, toolbar.isVisible else {
                report?(.zero)
                return
            }
            var items: [(frame: CGRect, search: Bool)] = []
            var views: [NSView] = []
            for item in toolbar.items {
                guard let view = item.view else { continue }
                if !views.contains(where: { $0 === view }) { views.append(view) }
                guard view.window === window, !view.isHiddenOrHasHiddenAncestor else { continue }
                let frame = view.convert(view.bounds, to: nil)
                guard frame.width > 1 else { continue }
                items.append((frame, Self.isSearch(view)))
                // Watch the item and every container up to the toolbar view: NSToolbar moves
                // whole item groups by repositioning their containers, not the items.
                var v: NSView? = view
                while let current = v {
                    if !views.contains(where: { $0 === current }) { views.append(current) }
                    if String(describing: type(of: current)).contains("NSToolbarView") { break }
                    v = current.superview
                }
            }
            watchFrames(of: views)
            items.sort { $0.frame.minX < $1.frame.minX }

            // The trailing cluster: the items packed just left of the search field, or, without
            // one, the items packed against the window's trailing edge.
            var index: Int
            var edge: CGFloat
            if let search = items.lastIndex(where: { $0.search }) {
                index = search - 1
                edge = items[search].frame.minX
            } else if let last = items.last, last.frame.maxX > window.frame.width - 30 {
                index = items.count - 1
                edge = last.frame.maxX
            } else {
                report?(.zero)
                return
            }
            var union: CGRect?
            while index >= 0, edge - items[index].frame.maxX <= 12 {
                let f = items[index].frame
                union = union.map { $0.union(f) } ?? f
                edge = f.minX
                index -= 1
            }
            guard let union else {
                report?(.zero)
                return
            }
            let local = convert(union, from: nil)
            let h = GlassToolbarMetrics.height
            let lead = GlassToolbarMetrics.groupLeadingPad, trail = GlassToolbarMetrics.groupTrailingPad
            let r = CGRect(x: (local.minX - lead).rounded(), y: (local.midY - h / 2).rounded(), width: (local.width + lead + trail).rounded(), height: h)
            report?(r)
        }
    }
}
