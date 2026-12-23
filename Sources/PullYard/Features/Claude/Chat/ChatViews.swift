import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ChatView: View {
    /// Shortcuts stay off while the Agents section is hidden (kept alive behind another one).
    private var gate = SectionGate()
    @Environment(AppModel.self) private var app
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    /// Height of the floating glass tab/control panel above this view (0 without glass).
    @Environment(\.glassChromeInsets) private var chromeInsets
    let tab: ClaudeTab
    let chat: ChatSession
    /// Height of the floating composer stack, including its bottom margin.
    @State private var composerHeight: CGFloat = 0
    @State private var follow = ChatFollow()
    @State private var search = ChatSearchState()
    @State private var tableController = ChatTableController()

    private var searchMatches: [String] { search.open ? search.matches(in: chat.items) : [] }

    private var currentMatch: String? {
        let found = searchMatches
        return found.isEmpty ? nil : found[min(search.index, found.count - 1)]
    }

    private var webTranscript: Bool { !ScrollProbe.experiment("tablechat") && !ScrollProbe.experiment("swiftuichat") }

    /// Liquid Glass layout: the web transcript runs the full height and scrolls under the
    /// floating top panel and the floating composer capsule.
    private var floatingChrome: Bool { webTranscript && GlassChrome.isActive(reduceTransparency: reduceTransparency) }

    private var insetTop: CGFloat { chromeInsets.top }
    private var insetBottom: CGFloat { floatingChrome && !chat.locked ? composerHeight : 0 }

    var body: some View {
        VStack(spacing: 0) {
            if webTranscript {
                webTranscriptView
            } else if !ScrollProbe.experiment("swiftuichat") {
                tableTranscriptView
            } else {
                swiftUITranscriptView
            }
            if !floatingChrome, !chat.locked {
                if chat.sleeping && !chat.running {
                    sleepingStrip
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .background(Color.syText.opacity(0.03))
                        .overlay(alignment: .top) { Rectangle().fill(Color.syLine).frame(height: 1) }
                }
                ChatComposer(tab: tab, chat: chat)
            }
        }
        .overlay(alignment: .bottom) { floatingComposer }
        .background(chatBackground)
        .overlay { ChatDropOverlay(active: chat.dropTargeted) }
        .task(id: tab.id) { tab.loadPendingHistory() }
        .background {
            if !gate.hidden {
                Button("") { search.open = true }.keyboardShortcut("f", modifiers: [.command]).hidden()
            }
        }
        .onDrop(of: ChatDropDelegate.types, delegate: ChatDropDelegate(chat: chat))
    }

    // Split out of `body` so the type checker handles each piece separately (CI timed out on
    // the single expression).

    private var chatBackground: Color {
        floatingChrome ? Color.clear : (Theme.isBrand || colorScheme == .dark ? Color.syPanel : Color(nsColor: .textBackgroundColor).opacity(0.35))
    }

    @ViewBuilder
    private var floatingComposer: some View {
        if floatingChrome, !chat.locked {
            // One continuous glass capsule: the sleeping / permission / to-do strips are its
            // top sections (see ChatComposer.layout). The measured height below covers the
            // whole stack, so the transcript's bottom inset clears all of it.
        // One continuous glass capsule: the sleeping / permission / to-do strips are its
        // top sections (see ChatComposer.layout). The measured height below covers the
        // whole stack, so the transcript's bottom inset clears all of it.
        ChatComposer(tab: tab, chat: chat, floating: true)
        // Inset so the column's bottom corners stay concentric with the composer.
        .padding(.horizontal, GlassChrome.composerInset)
        .padding(.bottom, GlassChrome.composerInset)
        .onGeometryChange(for: CGFloat.self) { $0.size.height.rounded() } action: { composerHeight = $0 }
        }
    }

    @ViewBuilder
    private var webTranscriptView: some View {
        // Transcript as an HTML page in WKWebView (see Web/WebChatCore.swift).
        WebChatView(tab: tab, chat: chat, highlight: currentMatch, controller: tableController)
            // Mockup: nothing of the transcript shows in the 10 pt gutter above the
            // floating top panel or the 14 pt one below the composer. Covered by two
            // static opaque bands; a clip/mask over a WKWebView would force an extra
            // compositing pass on every scroll frame.
            .overlay(alignment: .top) {
                if floatingChrome { GutterBand(top: true).frame(height: GlassChrome.chatTopRadius) }
            }
            .overlay(alignment: .bottom) {
                if floatingChrome { GutterBand(top: false).frame(height: GlassChrome.chatBottomRadius) }
            }
            .background {
                // The native WorkingIndicator / PermissionCard shortcuts, kept for the web
                // transcript so they work while the composer has focus.
                if chat.busy {
                    Button("") { chat.interrupt() }.keyboardShortcut(.escape, modifiers: []).hidden()
                }
                if let p = chat.pendingPermissions.first(where: { !$0.resolved }), p.toolName != "AskUserQuestion", p.toolName != "ExitPlanMode" {
                    Button("") { chat.respond(p, allow: true) }.keyboardShortcut(.return, modifiers: [.command]).hidden()
                }
            }
            .overlay(alignment: .topTrailing) {
                if search.open {
                    ChatSearchBar(state: $search, matches: searchMatches) { id in tableController.scroll(to: id) }
                        .padding(.top, insetTop)
                        .transition(.opacity)
                }
            }
            .overlay(alignment: .bottom) {
                ChatTableJumpToLatest(controller: tableController, chat: chat)
                    .padding(.bottom, insetBottom)
            }
            // Pushed to the page through the controller, so a resize never re-runs
            // WebChatView's body (which re-serializes the transcript).
            .onAppear { tableController.setInsets(top: insetTop, bottom: insetBottom) }
            .onChange(of: insetTop) { tableController.setInsets(top: insetTop, bottom: insetBottom) }
            .onChange(of: insetBottom) { tableController.setInsets(top: insetTop, bottom: insetBottom) }
    }

    @ViewBuilder
    private var tableTranscriptView: some View {
        // AppKit table: scrolls on AppKit's concurrent scrolling thread (see ChatTableList).
        let entries = chat.displayItems
        ChatTableList(tab: tab, chat: chat, entries: entries, starts: Self.turnStarts(entries), highlight: currentMatch, controller: tableController)
            .overlay(alignment: .topTrailing) {
                if search.open {
                    ChatSearchBar(state: $search, matches: searchMatches) { id in tableController.scroll(to: id) }
                        .transition(.opacity)
                }
            }
            .overlay(alignment: .bottom) {
                ChatTableJumpToLatest(controller: tableController, chat: chat)
            }
    }

    @ViewBuilder
    private var swiftUITranscriptView: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if chat.items.isEmpty {
                        ChatWelcome(chat: chat, folder: tab.folder)
                    }
                    let entries = chat.displayItems
                    let starts = Self.turnStarts(entries)
                    ForEach(entries) { entry in
                        let start = starts.contains(entry.id)
                        Group {
                            switch entry {
                            case .item(let item):
                                ChatItemView(item: item, chat: chat, folder: tab.folder)
                            case .tools(let id, let steps):
                                ToolGroupView(id: id, steps: steps, chat: chat, folder: tab.folder)
                            }
                        }
                        .padding(.top, start ? 28 : 0)
                        .overlay(alignment: .topLeading) {
                            if start { AgentTurnMark() }
                        }
                        .background {
                            if currentMatch == entry.id {
                                RoundedRectangle(cornerRadius: 10).fill(Color.syAccent.opacity(0.12)).padding(-8)
                            }
                        }
                        .id(entry.id)
                        .transition(.rise)
                    }
                    if let url = chat.createdPR {
                        CreatedPRCard(url: url)
                            .id("created-pr")
                            .transition(.pop)
                    }
                    if chat.busy {
                        WorkingIndicator(chat: chat)
                            .transition(.opacity)
                    }
                    if chat.budgetPaused {
                        BudgetPausedBanner(chat: chat)
                            .transition(.pop)
                    }
                    if let e = chat.lastError {
                        ErrorBanner(text: e, retry: { app.claude.restart(tab) }, reconnect: { app.claude.reconnect(tab) })
                            .transition(.pop)
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .scrollTargetLayout()
                .padding(.horizontal, 28)
                .padding(.vertical, 20)
                .modifier(UnpinnedAnimation(follow: follow, value: chat.busy))
                .animation(Motion.smooth, value: chat.lastError)
                .frame(maxWidth: 920)
                .frame(maxWidth: .infinity)
                .background(ChatScrollObserver(follow: follow))
            }
            .modifier(VisibleTopTracker(follow: follow))
            .background {
                GeometryReader { g in
                    Color.clear.preference(key: ChatViewportKey.self, value: g.size.height)
                }
            }
            .modifier(InitialBottomAnchor())
            .onPreferenceChange(ChatViewportKey.self) { follow.viewportHeight = $0 }
            .onChange(of: chat.items.count) {
                if case .user? = chat.items.last {
                    jumpToBottom(proxy)
                } else {
                    scrollDown(proxy)
                }
            }
            .onChange(of: chat.busy) { scrollDown(proxy) }
            .onChange(of: chat.expandedTools) { follow.holdUntil = Date().addingTimeInterval(0.6) }
            .onChange(of: chat.lastError) { scrollDown(proxy) }
            .onChange(of: chat.pendingCount) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { scrollDown(proxy) }
            }
            .onChange(of: follow.resizeTick) { keepPosition(proxy) }
            .onAppear { jumpToBottom(proxy) }
            .onChange(of: tab.id) { jumpToBottom(proxy) }
            .overlay(alignment: .topTrailing) {
                if search.open {
                    ChatSearchBar(state: $search, matches: searchMatches) { id in
                        follow.stick = false
                        withAnimation(Motion.quick) { proxy.scrollTo(id, anchor: .center) }
                    }
                    .transition(.opacity)
                }
            }
            .overlay(alignment: .bottom) {
                JumpToLatestOverlay(follow: follow, chat: chat, proxy: proxy)
            }
        }
    }


    private var sleepingStrip: some View { ChatSleepingStrip(chat: chat) }

    static func turnStarts(_ entries: [ChatDisplayItem]) -> Set<String> {
        var out: Set<String> = []
        var afterUser = false
        for entry in entries {
            switch entry {
            case .item(.user):
                afterUser = true
            case .item(.notice):
                continue
            default:
                if afterUser { out.insert(entry.id) }
                afterUser = false
            }
        }
        return out
    }

    private func jumpToBottom(_ proxy: ScrollViewProxy) {
        follow.stick = true
        proxy.scrollTo("bottom", anchor: .bottom)
        for delay in [0.05, 0.2, 0.5, 1.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                guard follow.stick else { return }
                proxy.scrollTo("bottom", anchor: .bottom)
            }
        }
    }

    private func keepPosition(_ proxy: ScrollViewProxy) {
        guard !follow.stick, let id = follow.keptTopID else { return }
        let started = Date()
        proxy.scrollTo(id, anchor: .top)
        for delay in [0.05, 0.15, 0.3, 0.5, 0.7] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                guard !follow.stick, follow.lastUserScroll < started else { return }
                proxy.scrollTo(id, anchor: .top)
            }
        }
    }

    private func scrollDown(_ proxy: ScrollViewProxy) {
        guard follow.stick else { return }
        proxy.scrollTo("bottom", anchor: .bottom)
    }
}

/// The view's rect minus fixed top and bottom bands.
private struct GutterBand: View {
    /// Top band rounds its top corners, bottom band its bottom ones, matching the content layer.
    let top: Bool
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        let t = GlassChrome.chatTopRadius, b = GlassChrome.chatBottomRadius
        UnevenRoundedRectangle(
            topLeadingRadius: top ? t : 0, bottomLeadingRadius: top ? 0 : b,
            bottomTrailingRadius: top ? 0 : b, topTrailingRadius: top ? t : 0,
            style: .continuous
        )
        .fill(GlassChrome.contentColor(dark: scheme == .dark))
        .allowsHitTesting(false)
    }
}

private struct ChromeGutterClip: Shape {
    var top: CGFloat
    var bottom: CGFloat

    func path(in rect: CGRect) -> Path {
        Path(CGRect(x: rect.minX, y: rect.minY + top, width: rect.width, height: max(0, rect.height - top - bottom)))
    }
}

private struct UnpinnedAnimation<V: Equatable>: ViewModifier {
    let follow: ChatFollow
    let value: V

    func body(content: Content) -> some View {
        content.animation(follow.stick ? nil : Motion.fade, value: value)
    }
}

private struct JumpToLatestOverlay: View {
    let follow: ChatFollow
    let chat: ChatSession
    let proxy: ScrollViewProxy
    @State private var awayCount: Int?

    var body: some View {
        ZStack {
            if !follow.stick, !chat.items.isEmpty {
                JumpToLatestButton(newCount: max(0, chat.items.count - (awayCount ?? chat.items.count))) {
                    follow.stick = true
                    withAnimation(Motion.reduced ? nil : Motion.curve(0.55)) { proxy.scrollTo("bottom", anchor: .bottom) }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
                        guard follow.stick else { return }
                        proxy.scrollTo("bottom", anchor: .bottom)
                    }
                }
                .padding(.bottom, 16)
                .transition(Motion.reduced ? .opacity : .asymmetric(
                    insertion: .opacity.combined(with: .scale(scale: 0.6)).combined(with: .offset(y: 14)),
                    removal: .opacity.combined(with: .scale(scale: 0.85)).combined(with: .offset(y: 10))
                ))
            }
        }
        .animation(Motion.reduced ? nil : Motion.curve(0.42), value: follow.stick)
        .onChange(of: follow.stick) { _, stick in awayCount = stick ? nil : chat.items.count }
    }
}

struct VisibleTopTracker: ViewModifier {
    let follow: ChatFollow

    func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            content.onScrollTargetVisibilityChange(idType: String.self, threshold: 0.01) { ids in
                follow.topID = ids.first
                if !follow.resizing { follow.keptTopID = ids.first }
            }
        } else {
            content
        }
    }
}

@Observable
final class ChatFollow {
    var stick = true
    @ObservationIgnored var lastUserScroll = Date.distantPast
    @ObservationIgnored var topID: String?
    @ObservationIgnored var keptTopID: String?
    var resizeTick = 0
    @ObservationIgnored var resizing = false
    @ObservationIgnored var holdUntil = Date.distantPast
    @ObservationIgnored var viewportHeight: CGFloat = 0
}

struct ChatScrollObserver: NSViewRepresentable {
    let follow: ChatFollow

    func makeNSView(context: Context) -> ObserverView {
        let v = ObserverView()
        v.follow = follow
        return v
    }

    func updateNSView(_ view: ObserverView, context: Context) {
        view.follow = follow
    }

    final class ObserverView: NSView {
        weak var follow: ChatFollow?
        private var monitor: Any?
        private weak var scroll: NSScrollView?
        private var observers: [NSObjectProtocol] = []
        private var lastWidth: CGFloat = 0
        private var lastOriginY: CGFloat = 0
        private var lastDocHeight: CGFloat = 0
        private var lastClipHeight: CGFloat = 0
        private var restoreUntil = Date.distantPast

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            detach()
            guard window != nil else { return }
            DispatchQueue.main.async { [weak self] in self?.attach() }
        }

        deinit {
            if let monitor { NSEvent.removeMonitor(monitor) }
            observers.forEach(NotificationCenter.default.removeObserver)
        }

        private func detach() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            scroll = nil
        }

        private func attach() {
            guard monitor == nil, let s = enclosingScrollView else { return }
            scroll = s
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                self?.handle(event)
                return event
            }
            lastWidth = s.contentView.bounds.width
            let clip = s.contentView
            clip.postsBoundsChangedNotifications = true
            clip.postsFrameChangedNotifications = true
            s.documentView?.postsFrameChangedNotifications = true
            let center = NotificationCenter.default
            observers.append(center.addObserver(forName: NSView.boundsDidChangeNotification, object: clip, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.layoutChanged() }
            })
            observers.append(center.addObserver(forName: NSView.frameDidChangeNotification, object: clip, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.layoutChanged(resized: true) }
            })
            if let doc = s.documentView {
                observers.append(center.addObserver(forName: NSView.frameDidChangeNotification, object: doc, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.layoutChanged(resized: true) }
                })
            }
        }

        private func layoutChanged(resized: Bool = false) {
            guard let s = scroll, let doc = s.documentView, let follow else { return }
            let clip = s.contentView
            let width = clip.bounds.width
            if abs(width - lastWidth) > 0.5 {
                lastWidth = width
                restoreUntil = Date().addingTimeInterval(0.8)
                if !follow.resizing {
                    follow.resizing = true
                    follow.resizeTick += 1
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.85) { [weak self] in
                    guard let self, self.restoreUntil < Date() else { return }
                    self.follow?.resizing = false
                }
            }
            trackManualScroll(clip: clip, doc: doc, follow: follow)
            guard follow.stick, Date() > follow.holdUntil, resized || restoreUntil > Date() else { return }
            let y = max(0, doc.frame.height - clip.bounds.height)
            guard abs(clip.bounds.origin.y - y) > 0.5 else { return }
            clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: y))
            s.reflectScrolledClipView(clip)
        }

        private func trackManualScroll(clip: NSClipView, doc: NSView, follow: ChatFollow) {
            let originY = clip.bounds.origin.y
            let docHeight = doc.frame.height
            let clipHeight = clip.bounds.height
            defer {
                lastOriginY = originY
                lastDocHeight = docHeight
                lastClipHeight = clipHeight
            }
            guard restoreUntil < Date(),
                  abs(docHeight - lastDocHeight) < 0.5,
                  abs(clipHeight - lastClipHeight) < 0.5,
                  let type = NSApp.currentEvent?.type,
                  [.leftMouseDown, .leftMouseDragged, .keyDown, .scrollWheel].contains(type) else { return }
            let distance = docHeight - clip.bounds.maxY
            if follow.stick, originY < lastOriginY - 0.5, distance > 48 {
                follow.lastUserScroll = Date()
                follow.stick = false
            } else if !follow.stick, originY > lastOriginY + 0.5, distance < 24 {
                follow.stick = true
            }
        }

        private var distanceToBottom: CGFloat {
            guard let s = scroll, let doc = s.documentView else { return 0 }
            let clip = s.contentView
            return doc.frame.height - clip.bounds.maxY
        }

        private func handle(_ event: NSEvent) {
            guard let s = scroll, let window = s.window, event.window === window else { return }
            let point = s.convert(event.locationInWindow, from: nil)
            guard s.bounds.contains(point) else { return }
            follow?.lastUserScroll = Date()
            if event.scrollingDeltaY > 0 {
                if innerScrollCanScrollUp(at: event, outer: s) { return }
                let scrollable = (s.documentView?.frame.height ?? 0) > s.contentView.bounds.height + 1
                if scrollable, follow?.stick == true { follow?.stick = false }
                return
            }
            guard event.scrollingDeltaY < 0 || event.phase == .ended || event.momentumPhase == .ended else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, let follow = self.follow else { return }
                if !follow.stick, self.distanceToBottom < 24 { follow.stick = true }
            }
        }

        private func innerScrollCanScrollUp(at event: NSEvent, outer: NSScrollView) -> Bool {
            guard let root = event.window?.contentView,
                  let inner = root.hitTest(event.locationInWindow)?.enclosingScrollView,
                  inner !== outer,
                  let doc = inner.documentView else { return false }
            let clip = inner.contentView.bounds
            return doc.frame.height > clip.height + 1 && clip.minY > 0.5
        }
    }
}

struct JumpToLatestButton: View {
    var newCount = 0
    let action: () -> Void
    @State private var hover = false
    @State private var pressed = false
    @State private var start = Date()
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var glass: Bool { GlassChrome.isActive(reduceTransparency: reduceTransparency) }

    var body: some View {
        Button(action: action) {
            if glass { glassLabel } else { plainLabel }
        }
        .buttonStyle(PressReporter(pressed: $pressed))
        .onScrollSafeHover { h in withAnimation(Motion.curve(0.3)) { hover = h } }
        .animation(Motion.curve(0.3), value: newCount)
        .help(newCount > 0 ? "\(newCount) new — jump to the latest message" : "Jump to the latest message")
    }

    /// Glass: a 36 pt frosted circle with a plain down arrow, like the other floating chrome.
    private var glassLabel: some View {
        Image(systemName: "arrow.down")
            .font(.sy(size: 13, weight: .medium))
            .foregroundStyle(hover ? Color.syText : Color.syMuted)
            .frame(width: 36, height: 36)
            .contentShape(Circle())
            .pyGlass(in: Circle())
            .overlay(alignment: .topTrailing) { badge }
            .scaleEffect(pressed ? 0.97 : 1)
    }

    @ViewBuilder
    private var badge: some View {
        if newCount > 0 {
            Text(newCount > 99 ? "99+" : "\(newCount)")
                .font(.system(size: 10, weight: .semibold).monospacedDigit())
                .foregroundStyle(Color.syOnAccent)
                .padding(.horizontal, 5)
                .frame(minWidth: 18, minHeight: 18)
                .background(Capsule().fill(Color.syAccentFill))
                .offset(x: 6, y: -4)
                .transition(.scale.combined(with: .opacity))
                .id(newCount)
        }
    }

    private var plainLabel: some View {
            ZStack {
                Circle()
                    .fill(Color.syRaised)
                    .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
                let animate = !Motion.reduced && hover
                TimelineView(.animation(paused: !animate)) { context in
                    let t = context.date.timeIntervalSince(start)
                    ZStack {
                        DiveLogo(time: animate ? t : nil)
                            .clipShape(Circle())
                        Circle()
                            .strokeBorder(hover ? Color.syLineStrong : Color.syLine, lineWidth: 1)
                    }
                }
            }
            .frame(width: 44, height: 44)
            .overlay(alignment: .topTrailing) {
                if newCount > 0 {
                    Text(newCount > 99 ? "99+" : "\(newCount)")
                        .font(.system(size: 10, weight: .semibold).monospacedDigit())
                        .foregroundStyle(Color.syOnAccent)
                        .padding(.horizontal, 5)
                        .frame(minWidth: 18, minHeight: 18)
                        .background(Capsule().fill(Color.syAccentFill))
                        .overlay(Capsule().strokeBorder(Color.syPanel, lineWidth: 2))
                        .offset(x: 6, y: -4)
                        .transition(.scale.combined(with: .opacity))
                        .id(newCount)
                }
            }
            .scaleEffect(pressed ? 0.97 : 1)
    }
}

private struct PressReporter: ButtonStyle {
    @Binding var pressed: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .onChange(of: configuration.isPressed) { _, p in
                withAnimation(Motion.curve(0.22)) { pressed = p }
            }
    }
}

private struct DiveLogo: View {
    let time: Double?
    private static let cycle = 2.6

    var body: some View {
        let (y, opacity, bob) = state
        ShipLineMark(size: 30)
            .offset(y: y + bob)
            .opacity(opacity)
            .frame(width: 44, height: 44)
    }

    private var state: (CGFloat, Double, CGFloat) {
        guard let time else { return (0, 1, 0) }
        let t = time.truncatingRemainder(dividingBy: Self.cycle)
        func easeOut(_ x: Double) -> Double { 1 - pow(1 - x, 4) }
        func easeIn(_ x: Double) -> Double { pow(x, 2.6) }
        func smooth(_ x: Double) -> Double { 0.5 - 0.5 * cos(.pi * min(max(x, 0), 1)) }
        switch t {
        case ..<0.7:
            let p = easeOut(t / 0.7)
            return (CGFloat(-34 * (1 - p)), smooth(t / 0.45), 0)
        case ..<1.9:
            let local = (t - 0.7) / 1.2
            let envelope = sin(.pi * local)
            return (0, 1, CGFloat(sin(local * .pi * 2) * 1.4 * envelope))
        case ..<2.45:
            let p = easeIn((t - 1.9) / 0.55)
            return (CGFloat(34 * p), 1 - smooth((t - 2.05) / 0.4), 0)
        default:
            return (34, 0, 0)
        }
    }
}

struct ChatViewportKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

struct InitialBottomAnchor: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 15, *) {
            content.defaultScrollAnchor(.bottom, for: .initialOffset)
        } else {
            content
        }
    }
}

struct ChatWelcome: View {
    let chat: ChatSession
    let folder: String
    @Environment(AppModel.self) private var app

    private var tab: ClaudeTab? { app.claude.tabs.first { $0.chat === chat } }

    private var recent: [ClaudeSessionInfo] {
        let root = ClaudeSessionParser.projectRoot(for: folder)
        let sid = chat.sessionId ?? ""
        return app.claude.projects.first { $0.path == root }?.sessions.filter { $0.id != sid && !AgentSessionPrefs.shared.isArchived($0) }.prefix(3).map { $0 } ?? []
    }

    private struct Suggestion: Hashable {
        let icon: String
        let title: String
        let prompt: String
    }

    private var suggestions: [Suggestion] {
        var out: [Suggestion] = []
        let git = tab?.git
        if let git, !git.changes.isEmpty {
            out.append(Suggestion(icon: "eye", title: "Review my uncommitted changes", prompt: "Review my uncommitted changes (git diff HEAD). Point out bugs, risky parts and missing tests."))
            if let branch = git.branch, branch != "HEAD", let remote = git.remote {
                out.append(Suggestion(icon: "arrow.triangle.pull", title: "Open a \(remote.noun)", prompt: AgentShip.openPRPrompt(branch: branch, defaultBranch: nil, hasChanges: true, ahead: git.ahead, remote: remote)))
            }
        }
        if let tab, let pr = app.claude.pullRequest(for: tab) {
            out.append(Suggestion(icon: "text.bubble", title: "Address review on #\(pr.number)", prompt: "Read the review comments on pull request #\(pr.number) (\(pr.url)) with gh, fix what is valid and reply to what is not."))
        }
        out.append(Suggestion(icon: "map", title: "Explain the project structure", prompt: "Explain the project structure: main modules, how they connect, and where to start reading."))
        out.append(Suggestion(icon: "ladybug", title: "Find bugs in recent changes", prompt: "Look at the last few commits and find likely bugs or regressions."))
        out.append(Suggestion(icon: "checkmark.seal", title: "Write tests for changed code", prompt: "Write tests for the code changed on this branch, following the existing test style."))
        return Array(out.prefix(4))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(alignment: .center, spacing: 16) {
                DrawnLogoMark(key: "chat-welcome-\(folder)", size: 64)
                VStack(alignment: .leading, spacing: 6) {
                    Text((ProjectRoot.of(folder) as NSString).lastPathComponent)
                        .font(.sy(size: 24, weight: .semibold))
                        .foregroundStyle(Color.syText)
                    HStack(spacing: 6) {
                        if let git = tab?.git, let branch = git.branch {
                            StatusChip(text: branch, icon: "arrow.triangle.branch", color: .syMuted)
                            if !git.changes.isEmpty {
                                StatusChip(text: "\(git.changes.count) changed", icon: "pencil", color: .syAmberInk)
                            }
                            if git.ahead > 0 {
                                StatusChip(text: "\(git.ahead) unpushed", icon: "arrow.up", color: .syCoralInk)
                            }
                        } else {
                            Text(folder).font(.syCaption).foregroundStyle(Color.syMuted).lineLimit(1).truncationMode(.head)
                        }
                    }
                }
            }
            Text("Describe a task. The agent reads the code, proposes changes and asks before acting.")
                .font(.syCallout)
                .foregroundStyle(Color.syMuted)
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                ForEach(suggestions, id: \.self) { s in
                    WelcomeSuggestionButton(icon: s.icon, title: s.title) { chat.send(s.prompt) }
                }
            }
            if !recent.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Recent in this project")
                        .font(.sy(size: 10, weight: .semibold))
                        .foregroundStyle(Color.syMuted)
                        .padding(.bottom, 2)
                    ForEach(recent) { s in
                        Button {
                            app.claude.resume(s)
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "clock.arrow.circlepath").foregroundStyle(Color.syDim)
                                Text(AgentSessionPrefs.shared.title(s)).foregroundStyle(Color.syText).lineLimit(1)
                                Spacer(minLength: 8)
                                Text(Fmt.rel(s.modified)).font(.syCaption).foregroundStyle(Color.syDim)
                                Image(systemName: "arrow.right").font(.syIcon(9)).foregroundStyle(Color.syDim)
                            }
                            .font(.syCallout)
                            .padding(.vertical, 5)
                            .padding(.horizontal, 6)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(PYPress())
                        .hoverHighlight(radius: 7)
                    }
                }
            }
            HStack(spacing: 14) {
                hint("/", "commands")
                hint("@", "files")
                hint("⇧↩", "new line")
                hint("⌘V", "screenshot")
                hint("⇧⌘K", "switch session")
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            ZStack {
                RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color.syRaised)
                if Theme.isBrand {
                    BrandAurora()
                        .opacity(0.6)
                        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                }
            }
        }
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Color.syLine))
        .shadow(color: .black.opacity(0.05), radius: 16, y: 6)
    }

    private func hint(_ key: String, _ label: String) -> some View {
        HStack(spacing: 5) {
            Keycap(key: key)
            Text(label).font(.syCaption).foregroundStyle(Color.syMuted)
        }
    }
}

struct WelcomeSuggestionButton: View {
    let icon: String
    let title: String
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.syCallout)
                    .foregroundStyle(Color.syMuted)
                    .frame(width: 18)
                Text(title).foregroundStyle(Color.syText).lineLimit(2).multilineTextAlignment(.leading)
                Spacer(minLength: 0)
            }
            .font(.syCallout)
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 12).fill(Color.syPanel.opacity(hover ? 1 : 0.8)))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(hover ? Color.syLineStrong : Color.syLine))
                        .contentShape(Rectangle())
        }
        .buttonStyle(PressScale())
        .onScrollSafeHover { h in withAnimation(Motion.fade) { hover = h } }
    }
}

struct WorkingIndicator: View {
    let chat: ChatSession

    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                PYLoader(size: 16, label: "Working", fadeIn: false)
                    .frame(width: 18, height: 18)
                DwellText(text: chat.status ?? (chat.pendingCount > 0 ? "Waiting for you" : "Working…"))
                    .foregroundStyle(Color.syText)
                    .lineLimit(1)
                if let start = chat.turnStartedAt {
                    TimelineView(.periodic(from: .now, by: 1)) { ctx in
                        Text(Self.elapsed(ctx.date.timeIntervalSince(start)))
                            .font(.syCaption.monospacedDigit())
                            .foregroundStyle(Color.syMuted)
                    }
                }
            }
            .padding(.leading, 10)
            .padding(.trailing, 14)
            .frame(height: 32)
            .background(Capsule().fill(Color.syAgentAccent.opacity(0.08)))
            .overlay(Capsule().strokeBorder(Color.syAgentAccent.opacity(0.2)))
            Spacer()
            Button("Stop") { chat.interrupt() }
                .controlSize(.small)
                .keyboardShortcut(.escape, modifiers: [])
                .help("Stop the agent (Esc)")
        }
        .font(.syCallout)
    }
}

extension WorkingIndicator {
    static func elapsed(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds))
        return s < 60 ? "\(s)s" : "\(s / 60)m \(s % 60)s"
    }
}

struct ErrorBanner: View {
    let text: String
    let retry: () -> Void
    var reconnect: (() -> Void)?
    @State private var waiting = false

    private var looksLikeAuth: Bool { ChatSession.isAuthError(text) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if looksLikeAuth {
                Label("Claude sign-in expired", systemImage: "person.crop.circle.badge.exclamationmark")
                    .font(.syBody.weight(.semibold))
                    .foregroundStyle(Color.syAmber)
                Text(waiting ? "Finish signing in in Terminal. The session picks up where it stopped." : "Sign in again and the session resumes where it stopped.")
                    .font(.syCallout)
                    .foregroundStyle(Color.syMuted)
                Text(text).font(.syCaption).foregroundStyle(Color.syDim).textSelection(.enabled).lineLimit(3)
            } else {
                Label(text, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Color.syAmber).textSelection(.enabled)
            }
            HStack {
                if looksLikeAuth {
                    Button {
                        waiting = true
                        ClaudeAccountStore.shared.reauthenticate {
                            waiting = false
                            (reconnect ?? retry)()
                        }
                    } label: {
                        HStack(spacing: 6) {
                            if waiting { WakeLoader() }
                            Text(waiting ? "Waiting for sign-in…" : "Sign in again")
                        }
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                    .tint(.syAgentFill)
                    .disabled(waiting)
                }
                Button("Restart session", action: reconnect ?? retry).controlSize(.small)
            }
        }
        .padding(12)
        .padding(.leading, 3)
        .background(Color.syRaised)
        .overlay(alignment: .leading) { Rectangle().fill(Color.syAmber).frame(width: 3) }
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}

struct ChatItemView: View {
    let item: ChatItem
    let chat: ChatSession
    let folder: String

    @Environment(AppModel.self) private var app

    private var canEdit: Bool { !chat.busy && chat.sessionId?.isEmpty == false }

    private func edit(id: String, text: String, replacement: String, fork: Bool = false) {
        guard canEdit,
              let tab = app.claude.tabs.first(where: { $0.chat === chat }),
              let index = chat.items.firstIndex(where: { if case .user(let uid, _, _) = $0 { return uid == id } else { return false } }) else {
            if !fork { chat.draftRequest = replacement }
            return
        }
        let later = chat.items[(index + 1)...].filter {
            if case .user(_, let t, _) = $0 { return t == text }
            return false
        }.count
        let images: [ChatImage]
        if case .user(_, _, let attached) = chat.items[index] { images = attached } else { images = [] }
        let touchedFiles = chat.items[(index + 1)...].contains {
            if case .tool(let call) = $0 { return ["Edit", "Write", "MultiEdit", "NotebookEdit"].contains(call.name) }
            return false
        }
        app.claude.rewind(tab, to: text, occurrenceFromEnd: later, replacement: replacement, images: images, filesChanged: touchedFiles, keepOriginal: fork)
    }

    var body: some View {
        switch item {
        case .user(let id, let text, let images):
            UserBubble(
                text: text,
                images: images,
                folder: folder,
                queued: chat.queuedIDs.contains(id),
                onCancelQueued: {
                    guard let prompt = chat.cancelQueued(id), chat.draftText.isEmpty else { return }
                    let split = ChatFileMention.split(prompt, folder: folder)
                    chat.draftText = split.text
                    for url in split.files where !chat.draftFiles.contains(url) { chat.draftFiles.append(url) }
                },
                onSendNow: { chat.sendNow(id) },
                onEdit: canEdit ? { edit(id: id, text: text, replacement: $0) } : nil,
                onFork: canEdit ? { edit(id: id, text: text, replacement: text, fork: true) } : nil
            )
        case .text(let t):
            AssistantText(text: t)
        case .thinking(let t):
            ThinkingView(text: t)
        case .tool(let call):
            ToolCallView(call: call, chat: chat, folder: folder)
        case .notice(_, let text, let isError):
            if text == "Interrupted" {
                HStack(spacing: 5) {
                    Image(systemName: "stop.circle")
                    Text("Interrupted")
                }
                .font(.syCaption)
                .foregroundStyle(Color.syMuted)
                .padding(.horizontal, 9)
                .padding(.vertical, 3)
                .background(Capsule().fill(Color.syText.opacity(0.06)))
                .frame(maxWidth: .infinity, alignment: .trailing)
            } else {
                HStack(spacing: 6) {
                    Rectangle().fill(Color.syLine).frame(height: 1)
                    Text(text).font(.syCaption).foregroundStyle(isError ? Color.syRed : Color.syMuted)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .layoutPriority(1)
                    Rectangle().fill(Color.syLine).frame(height: 1)
                }
            }
        }
    }
}

struct UserBubble: View {
    let text: String
    let images: [ChatImage]
    var folder = ""
    var queued = false
    var onCancelQueued: (() -> Void)?
    var onSendNow: (() -> Void)?
    var onEdit: ((String) -> Void)?
    var onFork: (() -> Void)?
    @State private var expanded = false
    @State private var hover = false
    @State private var editing = false
    @State private var draft = ""
    @FocusState private var editorFocused: Bool

    private var canSend: Bool {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed != text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            if editing {
                editor
                    .transition(.asymmetric(insertion: .opacity, removal: .identity))
            } else {
                bubble
                    .opacity(queued ? 0.6 : 1)
                    .transition(.asymmetric(insertion: .opacity, removal: .identity))
                if queued {
                    HStack(spacing: 6) {
                        Label("Queued — sends when Claude finishes", systemImage: "clock")
                            .font(.syCaption)
                            .foregroundStyle(Color.syMuted)
                        if let onSendNow {
                            Button("Send now", action: onSendNow)
                                .buttonStyle(.link)
                                .font(.syCaption.weight(.semibold))
                                .help("Hand this to Claude at its next step, without stopping the current turn")
                        }
                        Button("Cancel") { onCancelQueued?() }
                            .buttonStyle(.link)
                            .font(.syCaption)
                            .help("Remove from the queue and put the text back in the composer")
                    }
                } else {
                    MessageActions(visible: hover && !text.isEmpty) {
                        MessageActionButton(icon: "doc.on.doc", help: "Copy") { copyToPasteboard(text, announce: false) }
                        if onEdit != nil {
                            MessageActionButton(icon: "arrow.clockwise", help: "Retry from this message") { onEdit?(text) }
                            MessageActionButton(icon: "pencil", help: "Edit message") { beginEditing() }
                        }
                        if let onFork {
                            MessageActionButton(icon: "arrow.triangle.branch", help: "Fork into a new session from this message") { onFork() }
                        }
                    }
                }
            }
        }
        .animation(Motion.quick, value: editing)
        .contentShape(Rectangle())
        .modifier(LingeringHover(hover: $hover))
    }

    private var bubble: some View {
        let split = ChatFileMention.split(text, folder: folder)
        let shown = split.text
        return HStack {
            Spacer(minLength: 80)
            VStack(alignment: .leading, spacing: 8) {
                if !images.isEmpty {
                    FlowLayout(spacing: 6, lineSpacing: 6) {
                        ForEach(Array(images.enumerated()), id: \.element.id) { index, img in
                            if let ns = img.image {
                                BubbleImage(image: ns) { ChatPreviewItem.open(images.map(ChatPreviewItem.init(image:)), at: index) }
                            }
                        }
                    }
                }
                if !split.files.isEmpty {
                    FlowLayout(spacing: 6, lineSpacing: 6) {
                        ForEach(Array(split.files.enumerated()), id: \.offset) { index, url in
                            ChatFileChip(url: url, onOpen: { ChatQuickLook.shared.show(split.files, at: index) })
                        }
                    }
                }
                if !shown.isEmpty {
                    Text(shown)
                        .foregroundStyle(Color.syText)
                        .textSelection(.enabled)
                        .lineLimit(expanded ? nil : 12)
                        .fixedSize(horizontal: false, vertical: true)
                    if shown.split(separator: "\n").count > 12 {
                        Button(expanded ? "Collapse" : "Show all") { withAnimation(Motion.quick) { expanded.toggle() } }
                            .buttonStyle(.link)
                            .font(.syCaption)
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(
                UnevenRoundedRectangle(topLeadingRadius: 18, bottomLeadingRadius: 18, bottomTrailingRadius: 6, topTrailingRadius: 18, style: .continuous)
                    .fill(Color.syRaised)
            )
            .overlay(
                UnevenRoundedRectangle(topLeadingRadius: 18, bottomLeadingRadius: 18, bottomTrailingRadius: 6, topTrailingRadius: 18, style: .continuous)
                    .strokeBorder(Color.syLine)
            )
        }
    }

    private var editor: some View {
        VStack(alignment: .trailing, spacing: 8) {
            TextField("", text: $draft, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.syBody)
                .lineLimit(1...14)
                .focused($editorFocused)
                .onSubmit { send() }
                .onExitCommand { cancelEditing() }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color.syRaised))
                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.syAgentAccent.opacity(editorFocused ? 0.7 : 0.35), lineWidth: 1.5))
            HStack(spacing: 8) {
                Button("Cancel") { cancelEditing() }
                Button("Send") { send() }
                    .buttonStyle(.borderedProminent)
                    .tint(.syAgentFill)
                    .disabled(!canSend)
                    .help("Send the edited message. Later messages are replaced; the original stays in the session history.")
            }
            .controlSize(.regular)
        }
        .padding(.leading, 60)
    }

    private func beginEditing() {
        draft = text
        editing = true
        DispatchQueue.main.async {
            editorFocused = true
            DispatchQueue.main.async { NSApp.sendAction(#selector(NSResponder.moveToEndOfDocument(_:)), to: nil, from: nil) }
        }
    }

    private func cancelEditing() {
        editing = false
        editorFocused = false
    }

    private func send() {
        guard canSend, let onEdit else { return }
        let replacement = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        editing = false
        onEdit(replacement)
    }
}

struct LingeringHover: ViewModifier {
    @Binding var hover: Bool
    @State private var hide: DispatchWorkItem?

    func body(content: Content) -> some View {
        content.onScrollSafeHover { inside in
            hide?.cancel()
            if inside {
                withAnimation(Motion.fade) { hover = true }
            } else {
                let item = DispatchWorkItem { withAnimation(Motion.fade) { hover = false } }
                hide = item
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: item)
            }
        }
    }
}

struct MessageActions<Content: View>: View {
    let visible: Bool
    @ViewBuilder let content: Content

    var body: some View {
        HStack(spacing: 2) { content }
            .opacity(visible ? 1 : 0)
            .offset(y: visible || Motion.reduced ? 0 : -3)
            .frame(height: 20)
    }
}

private struct BubbleImage: View {
    let image: NSImage
    let onOpen: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: onOpen) {
            Image(nsImage: image).resizable().scaledToFill().frame(width: 64, height: 64)
                .clipShape(RoundedRectangle(cornerRadius: Radius.m))
                .overlay(RoundedRectangle(cornerRadius: Radius.m).strokeBorder(Color.syLineStrong.opacity(hover ? 1 : 0)))
                .contentShape(Rectangle())
        }
        .buttonStyle(PYPress())
        .onScrollSafeHover { hover = $0 }
        .animation(Motion.quick, value: hover)
        .help("Open preview")
        .accessibilityLabel("Open attached image")
    }
}

struct MessageActionButton: View {
    let icon: String
    let help: String
    let action: () -> Void
    @State private var done = false
    @State private var hover = false

    var body: some View {
        Button {
            action()
            withAnimation(Motion.quick) { done = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { withAnimation(Motion.fade) { done = false } }
        } label: {
            Image(systemName: done && icon == "doc.on.doc" ? "checkmark" : icon)
                .font(.syCaption)
                .foregroundStyle(hover ? Color.syText : Color.syMuted)
                .frame(width: 22, height: 20)
                .background(RoundedRectangle(cornerRadius: 5).fill(Color.syText.opacity(hover ? 0.08 : 0)))
                .contentShape(Rectangle())
        }
        .buttonStyle(PYPress())
        .onScrollSafeHover { hover = $0 }
        .help(help)
        .accessibilityLabel(help)
    }
}

struct AssistantText: View {
    let text: ChatText
    @State private var hover = false

    var body: some View {
        if !text.text.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                MarkdownView(text: text.text, streaming: !text.finalized)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if text.finalized {
                    MessageActions(visible: hover) {
                        MessageActionButton(icon: "doc.on.doc", help: "Copy") { copyToPasteboard(text.text, announce: false) }
                    }
                }
            }
            .contentShape(Rectangle())
            .modifier(LingeringHover(hover: $hover))
        }
    }
}

struct ThinkingView: View {
    let text: ChatText
    @State private var open = false

    var body: some View {
        if !text.text.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Button { ChatExpand.toggle { open.toggle() } } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "chevron.right").font(.syCaption2).rotationEffect(.degrees(open ? 90 : 0))
                        Image(systemName: "brain").foregroundStyle(Color.syViolet.opacity(0.8))
                        if text.finalized {
                            Text("Thinking")
                        } else {
                            ShimmerLabel(text: "Thinking…")
                        }
                    }
                    .font(.syCaption)
                    .foregroundStyle(Color.syMuted)
                }
                .buttonStyle(PYPress())
                .accessibilityValue(open ? "Expanded" : "Collapsed")
                if open {
                    Text(text.text).font(.syCallout).foregroundStyle(Color.syMuted).textSelection(.enabled).padding(.leading, 18)
                        .transition(.reveal)
                }
            }
        }
    }
}

enum ToolPresentation {
    static func icon(_ name: String) -> String {
        switch name {
        case "Read": return "doc.text"
        case "Edit", "MultiEdit": return "pencil"
        case "Write": return "square.and.pencil"
        case "Bash": return "terminal"
        case "Grep": return "magnifyingglass"
        case "Glob": return "folder.badge.questionmark"
        case "WebFetch": return "globe"
        case "WebSearch": return "magnifyingglass.circle"
        case "Task", "Agent": return "person.2"
        case "TodoWrite": return "checklist"
        case "AskUserQuestion": return "questionmark.bubble"
        case "ExitPlanMode": return "list.bullet.clipboard"
        case "NotebookEdit": return "book"
        case "Skill": return "wand.and.stars"
        default: return name.hasPrefix("mcp__") ? "puzzlepiece.extension" : "wrench.and.screwdriver"
        }
    }

    static func title(_ call: ChatToolCall) -> String {
        if call.name.hasPrefix("mcp__") {
            let parts = call.name.split(separator: "_").filter { !$0.isEmpty }
            return parts.last.map(String.init) ?? call.name
        }
        return call.name
    }

    static func diffStat(_ call: ChatToolCall) -> DiffStat? {
        if let patch = call.structured?["structuredPatch"] as? [[String: Any]], !patch.isEmpty {
            let lines = patch.flatMap { $0["lines"] as? [String] ?? [] }
            return DiffStat(additions: lines.filter { $0.hasPrefix("+") }.count, deletions: lines.filter { $0.hasPrefix("-") }.count)
        }
        if call.name == "Write", let content = call.string("content") {
            return DiffStat(additions: content.split(separator: "\n", omittingEmptySubsequences: false).count, deletions: 0)
        }
        return nil
    }

    static func relative(_ path: String, _ folder: String) -> String {
        path.hasPrefix(folder + "/") ? String(path.dropFirst(folder.count + 1)) : path.replacingOccurrences(of: FileManager.default.homeDirectoryForCurrentUser.path, with: "~")
    }

    static func summary(_ call: ChatToolCall, folder: String) -> String {
        let i = call.input
        switch call.name {
        case "Read", "Edit", "MultiEdit", "Write", "NotebookEdit":
            return relative(i["file_path"] as? String ?? i["notebook_path"] as? String ?? "", folder)
        case "Bash": return i["description"] as? String ?? i["command"] as? String ?? ""
        case "Grep": return "\"\(i["pattern"] as? String ?? "")\"" + ((i["path"] as? String).map { " · " + relative($0, folder) } ?? "")
        case "Glob": return i["pattern"] as? String ?? ""
        case "WebFetch": return i["url"] as? String ?? ""
        case "WebSearch": return i["query"] as? String ?? ""
        case "Task", "Agent": return i["description"] as? String ?? ""
        case "Skill": return i["skill"] as? String ?? ""
        default:
            if let s = i.values.first(where: { $0 is String }) as? String { return String(s.prefix(120)) }
            return call.partialInput.isEmpty ? "" : "…"
        }
    }
}

struct ToolCallView: View {
    let call: ChatToolCall
    let chat: ChatSession
    let folder: String
    @State private var open: Bool?

    private var defaultOpen: Bool {
        if call.permission?.resolved == false { return true }
        switch call.name {
        case "Edit", "MultiEdit", "Write", "ExitPlanMode", "TodoWrite": return true
        default: return false
        }
    }

    var body: some View {
        let isOpen = open ?? defaultOpen
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Button { ChatExpand.toggle { open = !isOpen } } label: {
                    HStack(spacing: 8) {
                        statusIcon
                        Image(systemName: ToolPresentation.icon(call.name)).foregroundStyle(Color.syMuted).frame(width: 16)
                        Text(ToolPresentation.title(call)).fontWeight(.semibold).foregroundStyle(Color.syText)
                        Text(ToolPresentation.summary(call, folder: folder))
                            .foregroundStyle(Color.syText.opacity(0.72))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 4)
                        if let stat = ToolPresentation.diffStat(call) { stat }
                        Image(systemName: "chevron.down").font(.syCaption2).foregroundStyle(Color.syDim).rotationEffect(.degrees(isOpen ? 180 : 0))
                    }
                    .font(.syCallout)
                    .padding(.leading, 10)
                    .padding(.trailing, ToolStopButton.shows(call) ? 0 : 10)
                    .padding(.vertical, 7)
                    .contentShape(Rectangle())
                }
                .buttonStyle(PYPress())
                .accessibilityValue(isOpen ? "Expanded" : "Collapsed")
                if ToolStopButton.shows(call) {
                    ToolStopButton(call: call, chat: chat)
                        .padding(.trailing, 8)
                }
            }
            if isOpen {
                VStack(spacing: 0) {
                    Rectangle().fill(Color.syLine).frame(height: 1)
                    ToolDetails(call: call, folder: folder)
                        .padding(10)
                }
                .transition(.reveal)
            }
            if let p = call.permission, !p.resolved {
                PermissionCard(request: p, chat: chat, folder: folder)
                    .padding(10)
                    .transition(.pop)
            }
        }
        .clipped()
        .animation(Motion.smooth, value: call.permission?.resolved)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.syRaised))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(borderColor, lineWidth: call.permission?.resolved == false ? 1.5 : 1))
    }

    private var borderColor: Color {
        if call.permission?.resolved == false { return .clear }
        switch call.status {
        case .error: return Color.syRed.opacity(0.5)
        case .denied: return Color.syAmber.opacity(0.5)
        default: return .clear
        }
    }

    @ViewBuilder
    private var statusIcon: some View {
        switch call.status {
        case .running:
            if call.permission?.resolved == false {
                Image(systemName: "hand.raised.fill").foregroundStyle(Color.syAmber).accessibilityLabel("Waiting for permission")
            } else {
                WakeLoader()
            }
        case .done: Image(systemName: "checkmark").foregroundStyle(Color.syDim).accessibilityLabel("Done")
        case .error: Image(systemName: "xmark.circle.fill").foregroundStyle(Color.syRed).accessibilityLabel("Failed")
        case .denied: Image(systemName: "nosign").foregroundStyle(Color.syAmber).accessibilityLabel("Denied")
        }
    }

}

struct ToolDetails: View {
    let call: ChatToolCall
    let folder: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            switch call.name {
            case "Edit", "MultiEdit", "Write":
                if let path = call.string("file_path") {
                    HStack {
                        Text(ToolPresentation.relative(path, folder)).font(.syCaption.monospaced()).foregroundStyle(Color.syMuted)
                        Spacer()
                        Button("Open") { NSWorkspace.shared.open(URL(fileURLWithPath: path)) }
                            .buttonStyle(.link).font(.syCaption)
                    }
                }
                InlineDiff(lines: diffLines)
            case "Bash":
                if let cmd = call.string("command") {
                    MonoOutputText(text: "$ " + cmd, size: 12, maxHeight: 180)
                }
                outputView(bashOutput)
            case "TodoWrite":
                TodoListView(todos: call.input["todos"] as? [[String: Any]] ?? [])
            case "ExitPlanMode":
                MarkdownView(text: call.string("plan") ?? "")
            case "AskUserQuestion":
                // While the question card is open it already shows each question above its options.
                let asking = call.permission.map { !$0.resolved } ?? false
                ForEach(Array((asking ? [] : call.input["questions"] as? [[String: Any]] ?? []).enumerated()), id: \.offset) { _, q in
                    Text(q["question"] as? String ?? "").font(.syCallout.weight(.medium))
                }
                if let r = call.resultText { Text(r).font(.syCallout).foregroundStyle(Color.syMuted).textSelection(.enabled) }
            case "Read":
                if let content = (call.structured?["file"] as? [String: Any])?["content"] as? String {
                    outputView(content)
                } else {
                    outputView(call.resultText)
                }
            default:
                if !call.input.isEmpty, let data = try? JSONSerialization.data(withJSONObject: call.input, options: [.prettyPrinted, .sortedKeys]) {
                    outputView(String(decoding: data, as: UTF8.self), title: "Input")
                }
                outputView(call.resultText, title: "Result")
            }
        }
    }

    var bashOutput: String? {
        if let s = call.structured {
            let out = (s["stdout"] as? String ?? "") + ((s["stderr"] as? String).flatMap { $0.isEmpty ? nil : "\n" + $0 } ?? "")
            return out.isEmpty ? call.resultText : out
        }
        return call.resultText
    }

    @ViewBuilder
    private func outputView(_ text: String?, title: String? = nil) -> some View {
        if let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                if let title { Text(title).font(.syCaption.weight(.semibold)).foregroundStyle(Color.syMuted) }
                MonoOutputText(text: text, color: .syMuted, maxHeight: 260)
            }
        }
    }

    var diffLines: [DiffLine] {
        if let patch = call.structured?["structuredPatch"] as? [[String: Any]], !patch.isEmpty {
            var out: [DiffLine] = []
            var idx = 0
            for hunk in patch {
                var old = hunk["oldStart"] as? Int ?? 1, new = hunk["newStart"] as? Int ?? 1
                for l in hunk["lines"] as? [String] ?? [] {
                    let body = String(l.dropFirst())
                    switch l.first {
                    case "+": out.append(DiffLine(id: idx, kind: .add, text: body, oldLine: nil, newLine: new)); new += 1
                    case "-": out.append(DiffLine(id: idx, kind: .del, text: body, oldLine: old, newLine: nil)); old += 1
                    default: out.append(DiffLine(id: idx, kind: .context, text: body, oldLine: old, newLine: new)); old += 1; new += 1
                    }
                    idx += 1
                }
            }
            return out
        }
        var out: [DiffLine] = []
        var idx = 0
        if call.name == "Write" {
            for (n, l) in (call.string("content") ?? "").components(separatedBy: "\n").enumerated() {
                out.append(DiffLine(id: idx, kind: .add, text: l, oldLine: nil, newLine: n + 1)); idx += 1
            }
            return out
        }
        let edits: [[String: Any]] = call.name == "MultiEdit" ? (call.input["edits"] as? [[String: Any]] ?? []) : [call.input]
        for e in edits {
            for l in (e["old_string"] as? String ?? "").components(separatedBy: "\n") {
                out.append(DiffLine(id: idx, kind: .del, text: l, oldLine: nil, newLine: nil)); idx += 1
            }
            for l in (e["new_string"] as? String ?? "").components(separatedBy: "\n") {
                out.append(DiffLine(id: idx, kind: .add, text: l, oldLine: nil, newLine: nil)); idx += 1
            }
        }
        return out
    }
}

struct InlineDiff: View {
    let lines: [DiffLine]
    @State private var showAll = false

    var body: some View {
        let shown = showAll ? lines : Array(lines.prefix(60))
        VStack(alignment: .leading, spacing: 0) {
            ForEach(shown) { DiffLineView(line: $0).equatable() }
            if lines.count > 60 && !showAll {
                Button("Show \(lines.count - 60) more lines") { withAnimation(Motion.quick) { showAll = true } }
                    .buttonStyle(.link).font(.syCaption).padding(6)
            }
        }
        .background(Color.sySunken)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.syLine))
    }
}

struct TodoListView: View {
    let todos: [[String: Any]]

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(todos.enumerated()), id: \.offset) { _, todo in
                let status = todo["status"] as? String ?? "pending"
                HStack(spacing: 8) {
                    Image(systemName: status == "completed" ? "checkmark.circle.fill" : status == "in_progress" ? "circle.dotted.circle" : "circle")
                        .foregroundStyle(status == "completed" ? Color.syMuted : status == "in_progress" ? Color.syText : Color.syDim)
                        .accessibilityLabel(status == "completed" ? "Completed" : status == "in_progress" ? "In progress" : "Pending")
                    Text(todo["content"] as? String ?? todo["subject"] as? String ?? "")
                        .strikethrough(status == "completed")
                        .foregroundStyle(status == "completed" ? Color.syMuted : Color.syText)
                }
                .font(.syCallout)
            }
        }
    }
}

struct PermissionCard: View {
    let request: PermissionRequest
    let chat: ChatSession
    let folder: String
    @State private var feedback = ""
    @State private var answers: [String: String] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch request.toolName {
            case "AskUserQuestion":
                questionView
            case "ExitPlanMode":
                Text("Claude has a plan. Start implementing?").font(.syCallout.weight(.semibold))
                HStack {
                    Button("Yes, auto-accept edits") {
                        chat.respond(request, allow: true)
                        chat.setPermissionMode("acceptEdits")
                    }
                    .buttonStyle(.borderedProminent)
                    Button("Yes, ask before edits") {
                        chat.respond(request, allow: true)
                        chat.setPermissionMode("default")
                    }
                    Spacer()
                }
                denyRow(placeholder: "What to change in the plan…")
            default:
                HStack(spacing: 10) {
                    Image(systemName: "hand.raised.fill")
                        .font(.syIcon(12))
                        .foregroundStyle(Color.syAmberInk)
                        .frame(width: 28, height: 28)
                        .background(Circle().fill(Color.syAmber.opacity(0.18)))

                    VStack(alignment: .leading, spacing: 2) {
                        Text(question).font(.syCallout.weight(.semibold)).foregroundStyle(Color.syText)
                        if let d = request.description, !d.isEmpty {
                            Text(d).font(.syCaption).foregroundStyle(Color.syMuted).lineLimit(3)
                        }
                    }
                }
                if let command = request.input["command"] as? String, !command.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        Text(command)
                            .font(.sy(size: 12, design: .monospaced))
                            .foregroundStyle(Color.syText)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: true, vertical: true)
                            .padding(10)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.sySunken))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.syLine))
                }
                if let path = request.blockedPath ?? (request.input["file_path"] as? String) {
                    Label(ToolPresentation.relative(path, folder), systemImage: "doc.text")
                        .font(.syCaption.monospaced())
                        .foregroundStyle(Color.syMuted)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                HStack(spacing: 8) {
                    Button { chat.respond(request, allow: true) } label: {
                        HStack(spacing: 6) {
                            Text("Allow")
                            Text("⌘↩").font(.syCaption.monospaced()).opacity(0.75)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Color.syGreenFill)
                    .keyboardShortcut(chat.pendingPermissions.first(where: { !$0.resolved })?.id == request.id ? KeyboardShortcut(.return, modifiers: [.command]) : nil)
                    ForEach(Array(request.suggestions.enumerated()), id: \.offset) { _, s in
                        Button { chat.respond(request, allow: true, always: s) } label: {
                            Text("Always allow " + s.label).lineLimit(1)
                        }
                        .help("Allow, and don’t ask again for " + s.label)
                    }
                    Spacer(minLength: 0)
                }
                .controlSize(.regular)
                denyRow(placeholder: "No — tell Claude what to do instead…")
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.syRaised))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.syAmber.opacity(0.55), lineWidth: 1.5))
    }

    private var question: String {
        switch request.toolName {
        case "Bash": return "Claude wants to run a command"
        case "Edit", "MultiEdit": return "Claude wants to edit a file"
        case "Write": return "Claude wants to write a file"
        case "WebFetch": return "Claude wants to fetch a URL"
        default: return "Claude wants to use \(request.toolName)"
        }
    }

    private func denyRow(placeholder: String) -> some View {
        HStack {
            TextField(placeholder, text: $feedback)
                .textFieldStyle(.roundedBorder)
                .onSubmit { chat.respond(request, allow: false, message: feedback) }
            Button("Deny") { chat.respond(request, allow: false, message: feedback) }
        }
    }

    @ViewBuilder
    private var questionView: some View {
        let questions = request.input["questions"] as? [[String: Any]] ?? []
        ForEach(Array(questions.enumerated()), id: \.offset) { _, q in
            let text = q["question"] as? String ?? ""
            let options = q["options"] as? [[String: Any]] ?? []
            VStack(alignment: .leading, spacing: 6) {
                Text(text).font(.syCallout.weight(.semibold))
                let multi = q["multiSelect"] as? Bool == true
                let labels = options.compactMap { $0["label"] as? String }
                ForEach(Array(options.enumerated()), id: \.offset) { _, o in
                    let label = o["label"] as? String ?? ""
                    let picked = QuestionAnswer.contains(answers[text], label: label, multi: multi)
                    Button {
                        answers[text] = QuestionAnswer.toggled(answers[text], label: label, multi: multi, labels: labels)
                    } label: {
                        HStack(alignment: .top) {
                            Image(systemName: multi ? (picked ? "checkmark.square.fill" : "square") : (picked ? "largecircle.fill.circle" : "circle"))
                                .foregroundStyle(picked ? Color.syAccent : Color.syDim)
                                .accessibilityLabel(picked ? "Selected" : "Not selected")
                            VStack(alignment: .leading, spacing: 1) {
                                Text(label)
                                if let d = o["description"] as? String { Text(d).font(.syCaption).foregroundStyle(Color.syMuted) }
                            }
                            Spacer()
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(PYPress())
                }
                TextField("Other…", text: Binding(get: { QuestionAnswer.other(answers[text], labels: labels, multi: multi) }, set: { answers[text] = QuestionAnswer.settingOther(answers[text], other: $0, labels: labels, multi: multi) }))
                    .textFieldStyle(.roundedBorder)
            }
        }
        HStack {
            Button("Submit") {
                var input = request.input
                input["answers"] = answers
                chat.respond(request, allow: true, updatedInput: input)
            }
            .buttonStyle(.borderedProminent)
            .disabled(questions.contains { (answers[$0["question"] as? String ?? ""] ?? "").isEmpty })
            Button("Skip") { chat.respond(request, allow: false, message: "The user skipped the question") }
        }
    }
}

enum QuestionAnswer {
    static let separator = ", "

    static func parts(_ answer: String?, labels: [String]) -> (picked: [String], other: String) {
        guard var rest = answer, !rest.isEmpty else { return ([], "") }
        var picked: [String] = []
        for label in labels {
            if rest == label {
                picked.append(label)
                rest = ""
            } else if rest.hasPrefix(label + separator) {
                picked.append(label)
                rest = String(rest.dropFirst(label.count + separator.count))
            }
        }
        return (picked, rest)
    }

    static func contains(_ answer: String?, label: String, multi: Bool) -> Bool {
        multi ? parts(answer, labels: [label]).picked.contains(label) || (answer ?? "").components(separatedBy: separator).contains(label) : answer == label
    }

    static func toggled(_ answer: String?, label: String, multi: Bool, labels: [String]) -> String {
        guard multi else { return label }
        let current = parts(answer, labels: labels)
        var picked = current.picked
        if let i = picked.firstIndex(of: label) { picked.remove(at: i) } else { picked.append(label) }
        let ordered = labels.filter { picked.contains($0) }
        return (ordered + (current.other.isEmpty ? [] : [current.other])).joined(separator: separator)
    }

    static func other(_ answer: String?, labels: [String], multi: Bool) -> String {
        if multi { return parts(answer, labels: labels).other }
        return labels.contains(answer ?? "") ? "" : (answer ?? "")
    }

    static func settingOther(_ answer: String?, other: String, labels: [String], multi: Bool) -> String {
        guard multi else { return other }
        let picked = parts(answer, labels: labels).picked
        return (picked + (other.isEmpty ? [] : [other])).joined(separator: separator)
    }
}

struct ShimmerLabel: View {
    let text: String

    var body: some View {
        Text(text)
            .foregroundStyle(Color.syMuted)
    }
}

struct AgentTurnMark: View {
    var body: some View {
        HStack(spacing: 6) {
            PullYardLogoMark(progress: 1, size: 20)
            Text("Agent")
                .font(.sy(size: 11, weight: .semibold))
                .foregroundStyle(Color.syMuted)
        }
        .padding(.bottom, 2)
        .accessibilityHidden(true)
    }
}
