import AppKit
import SwiftUI

/// Hosts `content` in its own `NSHostingView`, i.e. its own SwiftUI view graph.
///
/// Scrolling a SwiftUI `ScrollView` that lives in the window's single big graph makes
/// every scroll frame walk the whole window: the display list of the sidebar, tabs and
/// inspector, every hover region, and the window's drag-region pass. That fits a 60 Hz
/// frame but not a 120 Hz one. Inside an island a scroll frame only touches the
/// island's graph, the way an AppKit table view only touches its own rows. In the
/// `ChatScrollPerfTests` shell benchmark this takes the median scroll frame from ~16 ms
/// to ~1.6 ms.
///
/// Only the environment values the app's views read are carried across. Forwarding the
/// whole `EnvironmentValues` also carries the parent graph's internals and brings the
/// per-frame cost straight back.
///
/// Keep anything that talks to the scroll view (`ScrollViewReader`, scroll modifiers,
/// `@FocusState` for focusable rows) inside the island together with the `ScrollView`.
struct ScrollIsland<Content: View>: View {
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
    let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        IslandHost(root: IslandRoot(
            content: content,
            app: app,
            font: font,
            locale: locale,
            colorScheme: colorScheme,
            isEnabled: isEnabled,
            openURL: openURL,
            detailKey: detailKey,
            inEdgePanel: inEdgePanel,
            liveFront: liveFront,
            sidebarCompact: sidebarCompact,
            sidebarGroupKeys: sidebarGroupKeys
        ))
    }
}

extension View {
    /// Moves this scrolling view into its own view graph. See `ScrollIsland`.
    func scrollIsland() -> some View {
        ScrollIsland { self }
    }
}

struct IslandRoot<Content: View>: View {
    let content: Content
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

    var body: some View {
        content
            .environment(app)
            .font(font ?? .syBody)
            .tint(Color.syAccent)
            .environment(\.locale, locale)
            .environment(\.colorScheme, colorScheme)
            .environment(\.openURL, openURL)
            .environment(\.detailKey, detailKey)
            .environment(\.inEdgePanel, inEdgePanel)
            .environment(\.liveFront, liveFront)
            .environment(\.sidebarCompact, sidebarCompact)
            .environment(\.sidebarGroupKeys, sidebarGroupKeys)
            .disabled(!isEnabled)
    }
}

private struct IslandHost<Content: View>: NSViewRepresentable {
    let root: Content

    func makeNSView(context: Context) -> IslandView<Content> {
        IslandView(rootView: root)
    }

    func updateNSView(_ view: IslandView<Content>, context: Context) {
        view.host.rootView = root
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: IslandView<Content>, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 0, height: proposal.height ?? 0)
    }
}

final class IslandView<Content: View>: NSView {
    let host: NSHostingView<Content>

    init(rootView: Content) {
        host = NSHostingView(rootView: rootView)
        super.init(frame: .zero)
        host.sizingOptions = []
        host.sceneBridgingOptions = []
        host.autoresizingMask = [.width, .height]
        host.frame = bounds
        addSubview(host)
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        if host.frame != bounds { host.frame = bounds }
    }
}
