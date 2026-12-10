import AppKit
import SwiftUI

/// Drop-in replacement for SwiftUI's `ScrollView` that scrolls on AppKit's concurrent
/// (responsive) scrolling thread.
///
/// SwiftUI's `ScrollView` on macOS always scrolls on the main thread
/// (`NSScrollingBehaviorSingleThreadedVBL`), so any main-thread frame over 8.3 ms drops a frame on
/// a 120 Hz display. An `NSScrollView` whose document is a plain flipped `NSView` qualifies for
/// concurrent scrolling: the gesture moves already-drawn content on a separate thread, the way a
/// browser compositor does. The content is hosted in one `NSHostingView` inside that document.
///
/// Differences from `ScrollView`: content is laid out in full (lazy stacks inside behave like
/// regular stacks, so use `ChatTableList`-style tables for very long lists), and
/// `ScrollViewReader`/scroll-position modifiers don't reach it. Use `PYScrollProxy` for
/// programmatic scrolling.
///
/// The content gets its own SwiftUI graph, so environment values are forwarded explicitly (the
/// ones this app's views read). Add to `PYScrollEnvironment` when a view inside needs another.
struct PYScrollView<Content: View>: View {
    var axes: Axis.Set = .vertical
    var showsIndicators = true
    var proxy: PYScrollProxy?
    let content: Content

    @Environment(AppModel.self) private var app: AppModel?
    @Environment(\.font) private var font
    @Environment(\.locale) private var locale
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.openURL) private var openURL
    @Environment(\.detailKey) private var detailKey
    @Environment(\.inEdgePanel) private var inEdgePanel
    @Environment(\.liveFront) private var liveFront
    @Environment(\.sidebarCompact) private var sidebarCompact
    @Environment(\.sidebarGroupKeys) private var sidebarGroupKeys

    init(_ axes: Axis.Set = .vertical, showsIndicators: Bool = true, proxy: PYScrollProxy? = nil, @ViewBuilder content: () -> Content) {
        self.axes = axes
        self.showsIndicators = showsIndicators
        self.proxy = proxy
        self.content = content()
    }

    var body: some View {
        let env = PYScrollEnvironment(app: app, font: font, locale: locale, colorScheme: colorScheme, isEnabled: isEnabled,
                                      openURL: openURL, detailKey: detailKey, inEdgePanel: inEdgePanel, liveFront: liveFront,
                                      sidebarCompact: sidebarCompact, sidebarGroupKeys: sidebarGroupKeys)
        PYScrollRepresentable(axes: axes, showsIndicators: showsIndicators, proxy: proxy, content: content, env: env)
    }
}

/// Programmatic scrolling for `PYScrollView` (the counterpart of `ScrollViewProxy`). Mark target
/// views with `.pyScrollID(_:in:)`.
@MainActor
final class PYScrollProxy {
    fileprivate weak var scrollView: NSScrollView?
    fileprivate var frames: [AnyHashable: CGRect] = [:]

    enum Anchor { case top, center, bottom, nearest }

    func scrollTo(_ id: AnyHashable, anchor: Anchor = .nearest, animated: Bool = true) {
        guard let scroll = scrollView, let doc = scroll.documentView, let rect = frames[id] else { return }
        let clip = scroll.contentView
        let h = clip.bounds.height
        var y: CGFloat
        switch anchor {
        case .top: y = rect.minY
        case .center: y = rect.midY - h / 2
        case .bottom: y = rect.maxY - h
        case .nearest:
            if rect.minY < clip.bounds.minY { y = rect.minY - 8 }
            else if rect.maxY > clip.bounds.maxY { y = rect.maxY - h + 8 }
            else { return }
        }
        y = min(max(0, doc.frame.height - h), max(0, y))
        move(to: NSPoint(x: clip.bounds.minX, y: y), animated: animated)
    }

    func scrollToTop(animated: Bool = true) {
        guard let scroll = scrollView else { return }
        move(to: NSPoint(x: scroll.contentView.bounds.minX, y: 0), animated: animated)
    }

    func scrollToBottom(animated: Bool = true) {
        guard let scroll = scrollView, let doc = scroll.documentView else { return }
        move(to: NSPoint(x: scroll.contentView.bounds.minX, y: max(0, doc.frame.height - scroll.contentView.bounds.height)), animated: animated)
    }

    private func move(to point: NSPoint, animated: Bool) {
        guard let scroll = scrollView else { return }
        let clip = scroll.contentView
        if animated && !Motion.reduced {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.3
                ctx.allowsImplicitAnimation = true
                clip.animator().setBoundsOrigin(point)
            } completionHandler: { scroll.reflectScrolledClipView(clip) }
        } else {
            clip.setBoundsOrigin(point)
            scroll.reflectScrolledClipView(clip)
        }
    }
}

private struct PYScrollFramesKey: PreferenceKey {
    static let defaultValue: [AnyHashable: CGRect] = [:]
    static func reduce(value: inout [AnyHashable: CGRect], nextValue: () -> [AnyHashable: CGRect]) {
        value.merge(nextValue()) { $1 }
    }
}

extension View {
    /// Registers this view as a `PYScrollProxy.scrollTo` target inside a `PYScrollView`.
    func pyScrollID(_ id: some Hashable) -> some View {
        background {
            GeometryReader { g in
                Color.clear.preference(key: PYScrollFramesKey.self, value: [AnyHashable(id): g.frame(in: .named(PYScrollSpace.name))])
            }
        }
    }
}

private enum PYScrollSpace { static let name = "py.scroll.content" }

struct PYScrollEnvironment {
    let app: AppModel?
    let font: Font?
    let locale: Locale
    let colorScheme: ColorScheme
    let isEnabled: Bool
    let openURL: OpenURLAction
    let detailKey: String?
    let inEdgePanel: Bool
    let liveFront: Bool
    let sidebarCompact: Bool
    let sidebarGroupKeys: [String]
}

@MainActor @Observable
private final class PYScrollViewport {
    var size: CGSize = .zero
}

private struct PYScrollRoot<Content: View>: View {
    let content: Content
    let axes: Axis.Set
    let env: PYScrollEnvironment
    let viewport: PYScrollViewport
    let report: (CGSize) -> Void
    let frames: ([AnyHashable: CGRect]) -> Void

    var body: some View {
        let size = viewport.size
        let vertical = axes.contains(.vertical)
        let horizontal = axes.contains(.horizontal)
        content
            .frame(width: horizontal ? nil : max(0, size.width), height: vertical ? nil : max(0, size.height), alignment: .topLeading)
            .fixedSize(horizontal: horizontal, vertical: vertical)
            .onGeometryChange(for: CGSize.self) { $0.size } action: { report($0) }
            .frame(minWidth: size.width, minHeight: size.height, alignment: .topLeading)
            .coordinateSpace(.named(PYScrollSpace.name))
            .onPreferenceChange(PYScrollFramesKey.self) { frames($0) }
            .environment(env.app)
            .font(env.font ?? .syBody)
            .tint(Color.syAccent)
            .environment(\.locale, env.locale)
            .environment(\.colorScheme, env.colorScheme)
            .environment(\.openURL, env.openURL)
            .environment(\.detailKey, env.detailKey)
            .environment(\.inEdgePanel, env.inEdgePanel)
            .environment(\.liveFront, env.liveFront)
            .environment(\.sidebarCompact, env.sidebarCompact)
            .environment(\.sidebarGroupKeys, env.sidebarGroupKeys)
            .disabled(!env.isEnabled)
    }
}

private final class PYFlippedDocument: NSView {
    override var isFlipped: Bool { true }

    /// Prepare content well beyond the visible area so fast flicks scroll through drawn content.
    override func prepareContent(in rect: NSRect) {
        let clip = enclosingScrollView?.contentView.bounds.size ?? rect.size
        super.prepareContent(in: rect.insetBy(dx: -clip.width * 2, dy: -clip.height * 2).intersection(bounds))
    }
}

/// Scroll view that hands gestures on an axis it can't scroll to the enclosing scroll view, so a
/// vertical list nested in a horizontal one (Jira board columns) still lets the board scroll
/// sideways when the pointer is over the list. The axis is decided once per gesture from the first
/// event with movement and kept through momentum.
final class PYNSScrollView: NSScrollView {
    var axes: Axis.Set = .vertical
    private var forward = false
    private var decided = true
    private var pendingBegan: NSEvent?

    override class var isCompatibleWithResponsiveScrolling: Bool { true }

    override func scrollWheel(with event: NSEvent) {
        guard axes != [.horizontal, .vertical], let outer = superview?.enclosingScrollView else {
            return super.scrollWheel(with: event)
        }
        if event.phase.contains(.began) || (event.phase.isEmpty && event.momentumPhase.isEmpty) {
            decided = false
            forward = false
        }
        if !decided {
            let dx = abs(event.scrollingDeltaX), dy = abs(event.scrollingDeltaY)
            guard dx > 0 || dy > 0 else {
                if event.phase.contains(.began) { pendingBegan = event; return }
                return super.scrollWheel(with: event)
            }
            decided = true
            forward = dx > dy ? !axes.contains(.horizontal) : !axes.contains(.vertical)
            if let began = pendingBegan {
                pendingBegan = nil
                if forward { outer.scrollWheel(with: began) } else { super.scrollWheel(with: began) }
            }
        }
        if forward { outer.scrollWheel(with: event) } else { super.scrollWheel(with: event) }
    }
}

private struct PYScrollRepresentable<Content: View>: NSViewRepresentable {
    let axes: Axis.Set
    let showsIndicators: Bool
    let proxy: PYScrollProxy?
    let content: Content
    let env: PYScrollEnvironment

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = PYNSScrollView()
        scroll.axes = axes
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.autohidesScrollers = true
        scroll.horizontalScrollElasticity = axes.contains(.horizontal) ? .automatic : .none
        scroll.verticalScrollElasticity = axes.contains(.vertical) ? .automatic : .none
        let doc = PYFlippedDocument()
        let host = NSHostingView(rootView: AnyView(EmptyView()))
        host.sizingOptions = []
        host.sceneBridgingOptions = []
        doc.addSubview(host)
        scroll.documentView = doc
        context.coordinator.attach(scroll: scroll, doc: doc, host: host)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let c = context.coordinator
        c.axes = axes
        (scroll as? PYNSScrollView)?.axes = axes
        scroll.hasVerticalScroller = showsIndicators && axes.contains(.vertical)
        scroll.hasHorizontalScroller = showsIndicators && axes.contains(.horizontal)
        proxy?.scrollView = scroll
        c.proxy = proxy
        c.host?.rootView = AnyView(PYScrollRoot(content: content, axes: axes, env: env, viewport: c.viewport,
                                                report: { [weak c] in c?.contentSized($0) },
                                                frames: { [weak c] in c?.proxy?.frames = $0 }))
        c.syncViewport()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        // Fill what the parent offers, like ScrollView; with no proposal (sheets, popovers,
        // `.fixedSize`) hug the measured content instead.
        let content = context.coordinator.measuredSize
        return CGSize(width: proposal.width ?? content.width, height: proposal.height ?? content.height)
    }

    @MainActor
    final class Coordinator: NSObject {
        var axes: Axis.Set = .vertical
        weak var proxy: PYScrollProxy?
        let viewport = PYScrollViewport()
        private weak var scroll: NSScrollView?
        private weak var doc: NSView?
        private(set) weak var host: NSHostingView<AnyView>?
        private var contentSize: CGSize = .zero
        var measuredSize: CGSize { contentSize }

        func attach(scroll: NSScrollView, doc: NSView, host: NSHostingView<AnyView>) {
            self.scroll = scroll
            self.doc = doc
            self.host = host
            scroll.contentView.postsFrameChangedNotifications = true
            NotificationCenter.default.addObserver(self, selector: #selector(clipResized), name: NSView.frameDidChangeNotification, object: scroll.contentView)
        }

        @objc private func clipResized() { syncViewport() }

        func syncViewport() {
            guard let scroll else { return }
            let size = scroll.contentView.bounds.size
            if viewport.size != size { viewport.size = size }
            layoutDocument()
        }

        func contentSized(_ size: CGSize) {
            guard abs(size.width - contentSize.width) > 0.5 || abs(size.height - contentSize.height) > 0.5 else { return }
            contentSize = size
            layoutDocument()
            scroll?.invalidateIntrinsicContentSize()
        }

        private func layoutDocument() {
            guard let scroll, let doc, let host else { return }
            let clip = scroll.contentView.bounds.size
            let width = axes.contains(.horizontal) ? max(contentSize.width, clip.width) : clip.width
            let height = axes.contains(.vertical) ? max(contentSize.height, clip.height) : clip.height
            let frame = NSRect(x: 0, y: 0, width: width, height: height)
            if doc.frame != frame { doc.frame = frame }
            if host.frame != frame { host.frame = frame }
        }
    }
}
