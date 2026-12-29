import SwiftUI

struct RootView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.openWindow) private var openWindow
    @State private var splashHold = true

    var body: some View {
        Group {
            if splashHold || app.phase == .checking {
                SplashView()
                    .transition(.opacity)
                    .onTapGesture { splashHold = false }
            } else if app.phase == .loggedOut {
                LoginView().transition(.rise)
            } else if app.phase == .locked, let account = app.lockedAccount {
                UnlockView(account: account) { app.unlocked(account) }.transition(.rise)
            } else {
                MainView().transition(.opacity)
            }
        }
        .modifier(NoScrollEdgeEffect())
        .animation(Motion.smooth, value: app.phase)
        .sheet(item: Binding(get: { app.unlockRequest }, set: { app.unlockRequest = $0 })) { account in
            UnlockView(account: account, sheet: true) { app.unlocked(account) }
                .environment(app)
        }
        .animation(Motion.smooth, value: splashHold)
        .task {
            try? await Task.sleep(nanoseconds: UInt64(SplashLogo.hold * 1_000_000_000))
            splashHold = false
        }
        .task { await Updater.shared.checkOnLaunch() }
        .onChange(of: Updater.shared.presentRequest) { openWindow(id: "update") }
        .environment(\.locale, .app)
    }
}

struct ThemedRoot<Content: View>: View {
    @AppStorage(Theme.styleKey) private var style = ThemeStyle.pullyard.rawValue
    @AppStorage(Theme.appearanceKey) private var appearance = AppearanceMode.auto.rawValue
    @AppStorage(Theme.colorModeKey) private var colorMode = ColorMode.graphite.rawValue
    @AppStorage(Theme.glassKey) private var glass = GlassLevel.off.rawValue
    @AppStorage(Theme.customEnabledKey) private var customEnabled = false
    @AppStorage(Theme.customBackdropKey) private var customBackdrop = ""
    @AppStorage(Theme.customAccentKey) private var customAccent = ""
    @ViewBuilder let content: Content

    var body: some View {
        let current = ThemeStyle(rawValue: style) ?? .pullyard
        let mode = ColorMode(rawValue: colorMode) ?? .graphite
        let _ = Theme.style = current
        let _ = Theme.colorMode = mode
        let level = GlassLevel(rawValue: glass) ?? .off
        let _ = Theme.glass = level
        let _ = Theme.loadCustomColours(enabled: customEnabled, backdrop: customBackdrop, accent: customAccent)
        content
            .font(.syBody)
            .tint(Color.syAccent)
            .id("\(current.rawValue).\(mode.rawValue).\(level.rawValue).\(customEnabled).\(customBackdrop).\(customAccent)")
            .onAppear {
                Theme.applyAppearance()
                TextZoom.shared.installEqualsShortcut()
            }
            .onChange(of: style) { Theme.applyAppearance() }
            .onChange(of: colorMode) { Theme.applyAppearance() }
            .onChange(of: glass) { Theme.applyAppearance() }
            .onChange(of: appearance) { Theme.applyAppearance() }
    }
}

struct MainView: View {
    @Environment(AppModel.self) private var app
    @AppStorage(SplitAppShell.flagKey) private var nativeSplit = false

    var body: some View {
        @Bindable var app = app
        Group {
            if nativeSplit {
                SplitAppShell()
            } else {
                AppShell()
            }
        }
            .modifier(WindowGlassBackground())
            .modifier(BrandToolbar())
            .overlay {
                if app.showOnboarding {
                    OnboardingView { app.finishOnboarding() }
                        .transition(.opacity)
                }
            }
            .toolbar(app.showOnboarding ? .hidden : .automatic, for: .windowToolbar)
            .task {
                guard !Demo.isOn, !UserDefaults.standard.bool(forKey: AppModel.onboardingKey) else { return }
                try? await Task.sleep(nanoseconds: 400_000_000)
                withAnimation(Motion.smooth) { app.showOnboarding = true }
            }
            .sheet(isPresented: $app.showOpenLink) { OpenLinkSheet() }
            .sheet(isPresented: $app.showQuickOpen) { AgentQuickOpen().environment(app) }
            .overlay {
                if !app.showOnboarding, let notes = WhatsNew.shared.pending {
                    WhatsNewPanel(release: notes) { WhatsNew.shared.pending = nil }
                        .id(notes.id)
                }
            }
            .task { await WhatsNew.shared.checkOnLaunch() }
            .confirmationDialog(
                "Close “\(app.claude.pendingClose?.title ?? "")”?",
                isPresented: Binding(get: { app.claude.pendingClose != nil }, set: { if !$0 { app.claude.pendingClose = nil } }),
                presenting: app.claude.pendingClose
            ) { tab in
                Button("Stop and close", role: .destructive) { app.claude.close(tab) }
                Button("Cancel", role: .cancel) {}
            } message: { tab in
                Text(tab.state == .waiting ? "The agent is waiting for your answer. Closing stops the session." : "The agent is still working. Closing stops it mid-task; you can resume the session later from history.")
            }
            .overlay(alignment: .bottom) {
                VStack(spacing: 8) {
                    ToastBanner()
                    RateLimitBanner()
                    SyncErrorBanner()
                    ClipboardBanner()
                }
                .animation(Motion.smooth, value: app.clipboardRoute)
                .animation(Motion.fade, value: app.rateLimitedUntil)
                .animation(Motion.fade, value: app.syncError)
            }
            .overlay(alignment: .bottomTrailing) { FixTourOverlay().animation(Motion.smooth, value: FixTour.shared.active) }
            .overlay { CommandPaletteOverlay() }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                app.checkClipboard()
                app.didBecomeActive()
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeOcclusionStateNotification)) { _ in
                app.windowVisibilityChanged()
            }
            .onAppear { app.checkClipboard() }
    }
}

struct AppShell: View {
    @Environment(AppModel.self) private var app
    @AppStorage("agents.sidebarHidden") private var hidden = false
    @AppStorage("shell.listWidth") private var listWidth: Double = 360
    @AppStorage("shell.sidebarWidth") private var sidebarStored: Double = 220
    // Glass chrome keeps its own column widths (the approved mockup's 224 / 300 grid), so turning
    // glass off restores exactly the widths the opaque layout had.
    @AppStorage("shell.glass.listWidth") private var glassListWidth: Double = Double(AppShell.glassListWidth)
    @AppStorage("shell.glass.sidebarWidth") private var glassSidebarStored: Double = Double(AppShell.glassSidebarWidth)
    @State private var windowWidth: CGFloat = 0
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    static let sidebarWidth: CGFloat = 220
    /// Glass layout (docs/ux-overhaul/mockups/liquid-glass/agents.html): the sidebar panel is
    /// 224 wide inside a 12 pt outer margin, the sessions column 300.
    static let glassSidebarWidth: CGFloat = 224
    static let glassListWidth: CGFloat = 300

    /// Once per install: earlier builds stored a wider glass sidebar (e.g. 244 from a drag or an
    /// older default). Snap it back to the mockup's 224 the first time this build runs; the user
    /// can still drag it wider afterwards.
    private static let glassSidebarReset: Void = {
        let key = "shell.glass.sidebarWidth.reset224"
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: key) else { return }
        defaults.set(Double(glassSidebarWidth), forKey: "shell.glass.sidebarWidth")
        defaults.set(true, forKey: key)
    }()

    init() { _ = Self.glassSidebarReset }

    private var glass: Bool { GlassChrome.isActive(reduceTransparency: reduceTransparency) }
    private var showsList: Bool { !(app.section == .overview && app.forge == nil) && app.section != .jira }
    private var storedSidebar: Binding<Double> { glass ? $glassSidebarStored : $sidebarStored }
    private var storedList: Binding<Double> { glass ? $glassListWidth : $listWidth }
    private var plan: ShellLayout {
        ShellLayout.resolve(.init(
            window: windowWidth,
            sidebar: CGFloat(storedSidebar.wrappedValue),
            list: CGFloat(storedList.wrappedValue),
            showsList: showsList,
            hidden: hidden,
            glass: glass,
            inspector: app.section == .claude && app.claude.showInspector && app.claude.selectedTab != nil
        ))
    }

    var body: some View {
        // With glass, the columns float as separate panels inside a gutter on the leading,
        // trailing and bottom window edges (the toolbar row is the top margin). On the Agents
        // screen the sessions list sits bare on the backdrop, flush against the sidebar panel and
        // the chat column, as in the mockup: its own content padding is the only gap there.
        let glass = self.glass
        let plan = self.plan
        let compact = plan.compact
        let listShown = showsList && !plan.listCollapsed
        // The list column never gets a panel: in every section it sits bare on the backdrop,
        // flush between the sidebar panel and the content layer, like the Agents sessions list.
        HStack(spacing: 0) {
            if !hidden {
                HStack(spacing: 0) {
                    SidebarView(compact: compact)
                        .frame(width: plan.sidebar)
                        .pyGlassPanel(fallback: .sidebar)
                    if compact {
                        if glass {
                            Color.clear.frame(width: plan.sideGap)
                        } else {
                            Rectangle().fill(Color.syLine).frame(width: 1)
                        }
                    } else {
                        ColumnResizeHandle(width: Binding(get: { Double(plan.sidebar) }, set: { storedSidebar.wrappedValue = $0 }), range: Double(ShellLayout.sidebarRange.lowerBound)...Double(plan.sidebarLimit), edge: .leading, reset: Double(glass ? Self.glassSidebarWidth : Self.sidebarWidth), gap: glass ? plan.sideGap : nil)
                    }
                    // The list column stays mounted (collapsed to zero width) on sections without
                    // a list (Jira, Overview), so its kept-alive Agents sessions list survives
                    // and switching back is instant. Padding goes inside the fixed width.
                    ContentColumn()
                        .modifier(ListColumnSurface(bare: true, padded: app.section != .claude))
                        .frame(width: plan.list)
                        .frame(maxHeight: .infinity)
                        .opacity(listShown ? 1 : 0)
                        .allowsHitTesting(listShown)
                        .accessibilityHidden(!listShown)
                        .clipped()
                    if listShown {
                        ColumnResizeHandle(width: Binding(get: { Double(plan.list) }, set: { storedList.wrappedValue = $0 }), range: Double(ShellLayout.listRange.lowerBound)...Double(plan.listLimit), edge: .leading, reset: Double(compact ? ShellLayout.compactListMax : (glass ? Self.glassListWidth : 360)), gap: glass ? plan.listGap : nil)
                    }
                }
                .frame(width: plan.columns)
            }
            DetailColumn()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(glass ? EdgeInsets(top: 0, leading: GlassChrome.gutter, bottom: GlassChrome.gutter, trailing: GlassChrome.gutter) : EdgeInsets())
        .modifier(GlassToolbarSearchHost(enabled: glass))
        .environment(\.glassShellToolbar, glass)
        .background {
            if glass { ToolbarGroupBackdrop().ignoresSafeArea() }
        }
        .background {
            GeometryReader { geo in
                Color.clear
                    .onAppear { windowWidth = geo.size.width }
                    .onChange(of: geo.size.width) { _, w in windowWidth = w }
            }
        }
        .animation(Motion.smooth, value: compact)
        .edgeReveal(.leading, enabled: hidden || plan.listCollapsed, width: showsList ? Self.sidebarWidth + 1 + CGFloat(listWidth) : Self.sidebarWidth) {
            EdgePanelContent(sidebarWidth: Self.sidebarWidth)
            .environment(app)
            .font(.syBody)
            .tint(Color.syAccent)
            .environment(\.locale, .app)
        }
        .toolbar(id: "main") {
            NoSharedCustomizableToolbarBackground(hidden: glass, content: ToolbarItem(id: "sidebar", placement: .navigation) {
                SidebarToggleButton(hidden: $hidden, glass: glass)
            })
        }
    }
}

struct SplitAppShell: View {
    static let flagKey = "shell.nativeSplitView"
    @Environment(AppModel.self) private var app
    @AppStorage("agents.sidebarHidden") private var hidden = false
    @State private var visibility: NavigationSplitViewVisibility = .all

    private var showsList: Bool { !(app.section == .overview && app.forge == nil) && app.section != .jira }

    var body: some View {
        Group {
            if showsList {
                NavigationSplitView(columnVisibility: $visibility) {
                    sidebar
                } content: {
                    ContentColumn()
                        .pyGlassPanel(fallback: .list)
                        .modifier(GlassGutter(edges: [.top, .bottom, .leading]))
                        .navigationSplitViewColumnWidth(min: 280, ideal: 360, max: 560)
                } detail: {
                    DetailColumn()
                        .modifier(GlassGutter(edges: .all))
                }
            } else {
                NavigationSplitView(columnVisibility: $visibility) {
                    sidebar
                } detail: {
                    DetailColumn()
                        .modifier(GlassGutter(edges: .all))
                }
            }
        }
        .navigationSplitViewStyle(.balanced)
        .onAppear { visibility = hidden ? .detailOnly : .all }
        .onChange(of: visibility) { _, v in hidden = v == .detailOnly }
        .onChange(of: hidden) { _, h in
            let next: NavigationSplitViewVisibility = h ? .detailOnly : .all
            if visibility != next { withAnimation(Motion.smooth) { visibility = next } }
        }
        .edgeReveal(.leading, enabled: hidden, width: showsList ? AppShell.sidebarWidth + 1 + 360 : AppShell.sidebarWidth) {
            EdgePanelContent(sidebarWidth: AppShell.sidebarWidth)
                .environment(app)
                .font(.syBody)
                .tint(Color.syAccent)
                .environment(\.locale, .app)
        }
    }

    private var sidebar: some View {
        SidebarView(compact: false)
            .modifier(SplitSidebarSurface())
            .navigationSplitViewColumnWidth(min: 180, ideal: AppShell.sidebarWidth, max: 320)
    }
}

/// Native split view: on macOS 26 the system already floats the sidebar as a glass panel, so
/// with glass on it only gets a faint theme tint; with glass off it keeps its previous look.
private struct SplitSidebarSurface: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        if GlassChrome.isActive(reduceTransparency: reduceTransparency) {
            content.scrollContentBackground(.hidden).background(Theme.isBrand ? Color.sySidebar.opacity(0.35) : Color.clear)
        } else if GlassSupport.isAvailable, !reduceTransparency, Theme.isBrand {
            content.scrollContentBackground(.hidden).background(Color.sySidebar.opacity(0.35))
        } else {
            content.surface(.sidebar)
        }
    }
}

/// Insets a column from the window edges by the glass gutter; no-op when glass is off.
private struct GlassGutter: ViewModifier {
    let edges: Edge.Set
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        if GlassChrome.isActive(reduceTransparency: reduceTransparency) {
            content.padding(edges, GlassChrome.gutter)
        } else {
            content
        }
    }
}

struct DetailColumn: View {
    @Environment(AppModel.self) private var app
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    /// Agents and Jira are built once and then kept mounted (hidden) while other sections are
    /// shown: rebuilding them — the sessions, the web chat, the whole board — on every click is
    /// what made switching sections lag. Everything else is still built on demand.
    @State private var keptClaude = false
    @State private var keptJira = false
    @State private var keptRest = false

    private var isClaude: Bool { app.section == .claude }
    private var isJira: Bool { app.section == .jira }

    var body: some View {
        ZStack {
            if keptClaude || isClaude {
                claudeWorkspace.keepAlive(section: .claude)
            }
            if keptJira || isJira {
                JiraBoardView()
                    .surface(.panel)
                    .modifier(DetailContentLayer())
                    .keepAlive(section: .jira)
            }
            if keptRest || (!isClaude && !isJira) {
                columns.modifier(DetailContentLayer())
                    .keepAlive(group: .rest)
            }
        }
        .onChange(of: app.section, initial: true) { old, _ in
            if isClaude { keptClaude = true }
            if isJira { keptJira = true }
            if !isClaude && !isJira { keptRest = true }
            // A hidden section keeps its views; drop keyboard focus so typing can't land in a
            // hidden text field (e.g. the agents composer).
            if old != app.section, old == .claude || old == .jira {
                NSApp.keyWindow?.makeFirstResponder(nil)
            }
        }
    }

    @ViewBuilder
    private var claudeWorkspace: some View {
        if GlassChrome.isActive(reduceTransparency: reduceTransparency) {
            // Under glass the agents workspace lays out its own content layer (chat) and its
            // floating glass inspector, so the column itself stays transparent here.
            ClaudeWorkspaceView()
        } else {
            ClaudeWorkspaceView()
                .surface(.panel)
                .modifier(DetailContentLayer())
        }
    }

    @ViewBuilder
    private var columns: some View {
        Group {
            if app.section == .overview, app.forge == nil {
                OverviewView()
            } else if app.forge != nil {
                ForgeDetailColumn()
                    .surface(.panel)
            } else {
                NavigationStack(path: Binding(get: { ownsDetail ? app.detailPath : [] }, set: { app.detailPath = $0 })) {
                    WindowRootFrame(minWidth: 320, minHeight: 240) {
                        if let root = app.detailRoot, ownsDetail {
                            RouteView(route: root).id(root).transition(.routeSwap)
                        } else if let line = placeholderLine {
                            QuietDetailPlaceholder(line: line)
                        } else {
                            Color.clear
                        }
                    }
                    .navigationDestination(for: Route.self) { route in
                        WindowRootFrame(minWidth: 320, minHeight: 240) { RouteView(route: route) }
                    }
                }
                .surface(.panel)
            }
        }
    }

    private var ownsDetail: Bool {
        app.section != .notifications || app.detailSection == .notifications
    }

    private var placeholderLine: String? {
        switch app.section {
        case .notifications?: return "Select a notification to open it here."
        case .repos?: return "Select a repository to browse its code."
        default: return nil
        }
    }
}

/// Under glass the detail column is the content layer: an opaque panel with rounded corners
/// floating on the translucent window, not glass itself, so text stays fully legible.
private struct DetailContentLayer: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        if GlassChrome.isActive(reduceTransparency: reduceTransparency) {
            content.modifier(GlassContentLayer(clip: true))
        } else {
            content
        }
    }
}

struct DetachedRouteWindow: View {
    let route: Route
    @Environment(AppModel.self) private var app
    @State private var path: [Route] = []

    var body: some View {
        Group {
            if app.phase == .loggedIn {
                NavigationStack(path: $path) {
                    WindowRootFrame(minWidth: 320, minHeight: 240) { RouteView(route: route, detached: true) }
                        .navigationDestination(for: Route.self) { next in
                            WindowRootFrame(minWidth: 320, minHeight: 240) { RouteView(route: next, detached: true) }
                        }
                }
            } else {
                PYEmptyState(title: "PullYard is locked", message: "Open the main window to sign in or unlock.")
            }
        }
        .surface(.panel)
        .frame(minWidth: 720, minHeight: 520)
    }
}

struct OpenInNewWindowCommand: View {
    let app: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Open in New Window") { if let route = app.frontRoute { openWindow(value: route) } }
            .keyboardShortcut(AppCommand.newWindow)
            .disabled(app.frontRoute == nil || app.section == .claude || app.phase != .loggedIn)
    }
}

struct SidebarToggleButton: View {
    @Binding var hidden: Bool
    /// Glass chrome: the toggle sits in its own 36 pt frosted capsule (see GlassToolbar.swift).
    var glass = false

    var body: some View {
        Group {
            if glass {
                GlassToolbarIconButton(systemImage: "sidebar.left", label: hidden ? "Show sidebar" : "Hide sidebar",
                                       help: hidden ? "Show sidebar (⌃⌘S)" : "Hide sidebar (⌃⌘S)") {
                    withAnimation(Motion.smooth) { hidden.toggle() }
                }
                // The capsule isn't a Button (no macOS hover bezel), so ⌃⌘S lives on a hidden one.
                .background {
                    Button("") { withAnimation(Motion.smooth) { hidden.toggle() } }
                        .keyboardShortcut(AppCommand.toggleSidebar)
                        .hidden()
                }
            } else {
                Button { withAnimation(Motion.smooth) { hidden.toggle() } } label: {
                    Label(hidden ? "Show sidebar" : "Hide sidebar", systemImage: "sidebar.left")
                }
            }
        }
        .keyboardShortcut(AppCommand.toggleSidebar)
        .help(hidden ? "Show sidebar (⌃⌘S)" : "Hide sidebar (⌃⌘S)")
    }
}

struct ColumnResizeHandle: View {
    @Binding var width: Double
    let range: ClosedRange<Double>
    let edge: HorizontalEdge
    var reset: Double?
    /// When set, the handle is an empty gap of this width (the gutter between floating glass
    /// panels) instead of a 1 pt hairline; the grip covers the whole gap.
    var gap: CGFloat?
    @State private var start: Double?
    @State private var cursorPushed = false

    var body: some View {
        Rectangle()
            .fill(gap == nil ? Color.syLine : Color.clear)
            .frame(width: gap ?? 1)
            .overlay {
                Color.clear
                    .frame(width: max(8, gap ?? 0))
                    .contentShape(Rectangle())
                    .onHover { inside in
                        if inside, !cursorPushed {
                            NSCursor.resizeLeftRight.push()
                            cursorPushed = true
                        } else if !inside, cursorPushed {
                            NSCursor.pop()
                            cursorPushed = false
                        }
                    }
                    .onDisappear {
                        if cursorPushed { NSCursor.pop() }
                        cursorPushed = false
                    }
                    .gesture(
                        DragGesture(minimumDistance: 1, coordinateSpace: .global)
                            .onChanged { g in
                                let base = start ?? width
                                start = base
                                width = min(range.upperBound, max(range.lowerBound, base + (edge == .leading ? g.translation.width : -g.translation.width)))
                            }
                            .onEnded { _ in start = nil }
                    )
                    .simultaneousGesture(
                        TapGesture(count: 2).onEnded {
                            guard let reset else { return }
                            withAnimation(Motion.smooth) { width = min(range.upperBound, max(range.lowerBound, reset)) }
                        }
                    )
            }
    }
}

struct RouteView: View {
    let route: Route
    var detached = false
    @Environment(AppModel.self) private var app

    var body: some View {
        Group {
            switch route {
            case .pr(let ref): PRDetailView(ref: ref)
            case .issue(let ref): IssueDetailView(ref: ref)
            case .repo(let repo): RepoDetailView(repo: repo)
            case .project(let p): ProjectBoardView(project: p)
            case .commit(let repo, let sha): CommitDetailView(repo: repo, sha: sha)
            }
        }
        .environment(\.liveFront, detached || app.frontRoute == route)
        .environment(\.detailKey, "\(route)")
    }
}

struct SidebarView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var layout = SidebarLayout.shared
    @State private var renameText = ""
    var compact = false

    private var glass: Bool { GlassChrome.isActive(reduceTransparency: reduceTransparency) }

    var body: some View {
        sidebarBody
        .sheet(isPresented: Binding(get: { layout.customizing }, set: { layout.customizing = $0 })) {
            SidebarCustomizeSheet(groups: customizeGroups)
                .equatable()
        }
        .alert("Rename \u{201C}\(layout.renaming?.title ?? "")\u{201D}", isPresented: Binding(
            get: { layout.renaming != nil },
            set: { if !$0 { layout.renaming = nil } }
        )) {
            TextField("Name", text: $renameText)
            Button("Rename") {
                if let item = layout.renaming {
                    layout.rename(item.section, to: renameText, default: item.title)
                }
                layout.renaming = nil
            }
            .keyboardShortcut(.defaultAction)
            Button("Cancel", role: .cancel) { layout.renaming = nil }
        } message: {
            Text("Leave empty to use the original name.")
        }
        .onChange(of: layout.renaming?.id) { _, _ in
            if let item = layout.renaming {
                renameText = layout.title(for: item.section, default: item.title)
            }
        }
    }

    /// With glass chrome the footer sits below the list instead of floating over it: the glass
    /// panel has no opaque strip to hide rows scrolling underneath, and the footer stays clear.
    @ViewBuilder
    private var sidebarBody: some View {
        if glass {
            VStack(spacing: 0) {
                list
                footer
            }
            .environment(\.sidebarGlass, true)
        } else {
            list.safeAreaInset(edge: .bottom) { footer }
        }
    }

    private var list: some View {
        // Clicks go through the list's own selection, not a tap gesture on each row: a gesture
        // takes the mouse-down, and then the list can only start a reorder drag from the row's edge.
        List(selection: Binding(get: { app.section }, set: { if let s = $0 { app.section = s } })) {
            SidebarGroup("") {
                SidebarItemList(group: "top", items: topItems)
            }
            if !layout.isHidden(Self.focusKey) {
                SidebarGroup("") {
                    FocusSidebarRow()
                        .contextMenu {
                            Button("Hide \u{201C}Focus\u{201D}") { withAnimation(Motion.smooth) { layout.setHidden(Self.focusKey, true) } }
                            Divider()
                            Button("Customize Sidebar\u{2026}") { layout.customizing = true }
                        }
                }
            }
            let keys = layout.arrangedGroups(groupKeys).filter { !layout.isGroupHidden($0) && !layout.visible(items(for: $0), group: $0).isEmpty }
            ForEach(keys, id: \.self) { key in
                group(key)
            }
            .environment(\.sidebarGroupKeys, keys)
        }
        .listStyle(.sidebar)
        .background(SidebarHighlightOff())
        // Re-applied on every update: rebuilt sidebars (theme switch, section change) would
        // otherwise get AppKit's square row highlight back on top of the rounded pill.
        .background(ListColumnHighlightOff())
        .environment(\.sidebarCompact, compact)
        .environment(\.sidebarCollapsedTitles, glass ? collapsedTitles : [])
        .task(id: "\(RepoFocus.shared.query(app.cacheAccount))|\(app.cacheAccount ?? "")") { await app.refreshFocusCounts() }
    }

    /// Sections the user collapsed (read straight from the same defaults `SidebarGroup` uses).
    private var collapsedTitles: [String] {
        groupKeys.compactMap { key in
            let title = title(for: key)
            let stored = UserDefaults.standard.object(forKey: "sidebar.expanded.\(title)") as? Bool
            return (stored ?? (key != "issues")) ? nil : title
        }
    }

    private var footerFill: AnyShapeStyle {
        !glass && (Theme.isBrand || colorScheme == .dark) ? AnyShapeStyle(Color.sySidebar) : AnyShapeStyle(.clear)
    }

    private var footer: some View {
        VStack(spacing: 0) {
            let showsPulse = !compact && app.forge == nil
            let version = Updater.shared.availableVersion
            if showsPulse || version != nil {
                VStack(spacing: 0) {
                    if showsPulse {
                        SidebarPulseCard()
                    }
                    if let version {
                        UpdateAvailableRow(version: version, compact: compact)
                    }
                }
                .padding(.top, glass ? 0 : 8)
                .background(footerFill)
                .overlay(alignment: .top) { if !glass { Rectangle().fill(Color.syLine).frame(height: 1) } }
            }
            userFooter
        }
    }

    private var topItems: [SidebarItem] {
        var out: [SidebarItem] = []
        if app.forge == nil {
            out.append(SidebarItem(section: .overview, title: "Overview", icon: "square.grid.2x2.fill", color: .syAccent))
            out.append(SidebarItem(section: .notifications, title: "Notifications", icon: "bell.fill", color: .syAmber, count: app.unreadCount))
        } else if let inbox = app.forgeCaps.inboxTitle {
            out.append(SidebarItem(section: .notifications, title: inbox, icon: "bell.fill", color: .syAmber, count: app.unreadCount))
        }
        out.append(SidebarItem(section: .claude, title: "Agents", icon: "terminal.fill", color: .syCoral, count: app.claude.attentionCount > 0 ? app.claude.attentionCount : app.claude.tabs.filter(\.running).count))
        if jiraOnTop {
            out.append(SidebarItem(section: .jira, title: "Jira board", icon: "rectangle.split.3x1.fill", color: .sySky))
        }
        return out
    }

    private var jiraOnTop: Bool { JiraConnections.shared.isConfigured }

    private func prCount(_ f: PRFilter) -> Int {
        f == .reviewRequested ? app.sidebarReviewCount : (f == .mine ? app.sidebarMineCount : 0)
    }

    private var groupKeys: [String] {
        var keys = ["prs"]
        if app.forge == nil || !app.forgeCaps.issueFilters.isEmpty { keys.append("issues") }
        if app.forge == nil || app.forgeCaps.repositories { keys.append("code") }
        if !jiraOnTop { keys.append("jira") }
        return keys
    }

    static let focusKey = "focus"

    private var prTitle: String { app.forge != nil ? app.provider.requestsTitle : "Pull requests" }

    private func title(for key: String) -> String {
        switch key {
        case "prs": return prTitle
        case "issues": return "Issues"
        case "code": return "Code"
        case "jira": return "Jira"
        default: return key
        }
    }

    private func items(for key: String) -> [SidebarItem] {
        switch key {
        case "prs":
            return prItems(prTitle)
        case "issues":
            return (app.forge != nil ? app.forgeCaps.issueFilters : IssueFilter.allCases).map {
                SidebarItem(section: .issues($0), title: $0.title, icon: $0.tileIcon, color: $0.tint, group: "Issues")
            }
        case "code":
            return codeItems
        case "jira":
            return [SidebarItem(section: .jira, title: "Board", icon: "rectangle.split.3x1.fill", color: .sySky, group: "Jira")]
        default:
            return []
        }
    }

    @ViewBuilder
    private func group(_ key: String) -> some View {
        SidebarGroup(title(for: key), key: key, collapsible: true, expandedByDefault: key != "issues") {
            SidebarItemList(group: key, items: items(for: key))
        }
    }

    private var customizeGroups: [SidebarCustomizeSheet.Group] {
        func rows(_ items: [SidebarItem]) -> [SidebarCustomizeSheet.Row] {
            items.map { .init(id: $0.id, title: layout.title(for: $0.section, default: $0.title), icon: $0.icon) }
        }
        let top = SidebarCustomizeSheet.Group(key: "top", title: "General", hideable: false, rows: rows(layout.arranged(topItems, group: "top")))
        let focus = SidebarCustomizeSheet.Group(key: Self.focusKey, title: "Focus", hideable: false, rows: [.init(id: Self.focusKey, title: "Repository focus", icon: "scope")])
        return [top, focus] + layout.arrangedGroups(groupKeys).map {
            SidebarCustomizeSheet.Group(key: $0, title: title(for: $0), hideable: true, rows: rows(layout.arranged(items(for: $0), group: $0)))
        }
    }

    private func prItems(_ title: String) -> [SidebarItem] {
        if app.forge != nil {
            let caps = app.forgeCaps
            return caps.pullFilters.map {
                SidebarItem(section: .prs($0), title: $0.title, icon: $0.tileIcon, color: $0.tint, count: prCount($0), group: title)
            }
        }
        return PRFilter.allCases.map {
            SidebarItem(section: .prs($0), title: $0.title, icon: $0.tileIcon, color: $0.tint, count: prCount($0), group: title)
        } + [
            SidebarItem(section: .allPRs, title: "All PRs", icon: "rectangle.stack.fill", color: .sySky, group: title),
            SidebarItem(section: .stacks, title: "Stacks", icon: "square.stack.3d.up.fill", color: .syIndigo, group: title),
        ]
    }

    private var codeItems: [SidebarItem] {
        if app.forge != nil {
            return [SidebarItem(section: .repos, title: app.provider.repositoriesTitle, icon: "book.closed.fill", color: .syTeal, group: "Code")]
        }
        return [
            SidebarItem(section: .repos, title: "Repositories", icon: "book.closed.fill", color: .syTeal, group: "Code"),
            SidebarItem(section: .projects, title: "Projects", icon: "rectangle.split.3x1.fill", color: .syIndigo, group: "Code"),
        ]
    }

    @ViewBuilder
    private var userFooter: some View {
        if app.user != nil || app.account != nil {
            if glass, !compact {
                // agents.html `.me`: full-width half-point hairline, padding 10 12 10 14.
                AccountSwitcherFooter(glass: true)
                    .padding(EdgeInsets(top: 10, leading: 14, bottom: 10, trailing: 12))
                    .overlay(alignment: .top) { Rectangle().fill(GlassSidebar.line(dark: colorScheme == .dark)).frame(height: 0.5) }
            } else {
                AccountSwitcherFooter(compact: compact)
                    .padding(compact ? Space.m : 10)
                    .background(footerFill)
                    .overlay(alignment: .top) { if Theme.isBrand { Rectangle().fill(Color.syLine).frame(height: 1) } }
            }
        }
    }
}

struct UpdateAvailableRow: View {
    let version: String
    var compact = false

    var body: some View {
        Button { Updater.shared.present() } label: {
            HStack(spacing: 8) {
                Image(systemName: "arrow.down.circle.fill").foregroundStyle(Color.sySky)
                if !compact {
                    Text("Update to \(version)").foregroundStyle(Color.syText)
                    Spacer()
                    Image(systemName: "chevron.right").font(.syCaption2.weight(.semibold)).foregroundStyle(Color.syDim)
                }
            }
            .font(.syCallout.weight(.medium))
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.sySky.opacity(0.12)))
            .contentShape(Rectangle())
        }
        .buttonStyle(PYPress())
        .padding(.horizontal, 8)
        .padding(.bottom, 8)
        .help("Update to PullYard \(version)")
        .accessibilityLabel("Update to PullYard \(version)")
    }
}

struct SidebarGroup<Content: View>: View {
    let title: Text
    let rawTitle: String
    let collapsible: Bool
    let key: String?
    @ViewBuilder let content: Content
    @AppStorage private var expanded: Bool
    @Environment(\.sidebarGroupKeys) private var groupKeys

    init(_ title: String, key: String? = nil, collapsible: Bool = false, expandedByDefault: Bool = true, @ViewBuilder content: () -> Content) {
        self.title = Text(title)
        self.rawTitle = title
        self.key = key
        self.collapsible = collapsible
        self.content = content()
        _expanded = AppStorage(wrappedValue: expandedByDefault, "sidebar.expanded.\(title)")
    }

    @Environment(\.sidebarCompact) private var compact
    @Environment(\.sidebarGlass) private var glass

    private var railLabel: String {
        let raw = rawTitle.lowercased()
        if raw.contains("pull") || raw.contains("merge") { return "PR" }
        if raw.contains("issue") { return "ISS" }
        if raw.contains("inbox") { return "INBOX" }
        if raw.contains("code") { return "CODE" }
        return String(rawTitle.uppercased().prefix(4))
    }

    var body: some View {
        if glass, collapsible, !compact {
            // The glass sidebar has no disclosure rows: a collapsed section is hidden rather
            // than left as a lone header (rows' menu: "Show Collapsed Sections").
            if expanded {
                Section {
                    content
                } header: {
                    header
                }
            }
        } else if collapsible, !compact {
            Section(isExpanded: $expanded) {
                content
            } header: {
                header
            }
        } else {
            Section {
                content
            } header: {
                header
            }
        }
    }

    @ViewBuilder
    private var header: some View {
        if rawTitle.isEmpty {
            EmptyView()
        } else if compact {
            Text(railLabel)
                .font(.sy(size: 9, weight: .semibold))
                .tracking(0.4)
                .foregroundStyle(Color.syMuted)
                .frame(maxWidth: .infinity)
                .accessibilityHidden(true)
        } else {
            // Glass (agents.html `.navsec`): 11.5 pt semibold, dim, text lined up with the row icons.
            let label = title
                .font(glass ? .sy(size: 11.5, weight: .semibold) : .sySubheadline.weight(.medium))
                .foregroundStyle(Color.syDim)
                .padding(.top, glass ? 4 : 6)
                .padding(.leading, glass ? GlassSidebar.headerIndent : 0)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            if let key {
                label
                    .draggable(SidebarDrag.section(key).payload) {
                        title.font(.sySubheadline.weight(.semibold)).padding(6)
                    }
                    .sidebarDropTarget(group: key, keys: groupKeys, row: nil)
                    .contextMenu {
                        if collapsible {
                            Button(expanded ? "Collapse \u{201C}\(rawTitle)\u{201D}" : "Expand \u{201C}\(rawTitle)\u{201D}") {
                                withAnimation(Motion.smooth) { expanded.toggle() }
                            }
                        }
                        Button("Hide \u{201C}\(rawTitle)\u{201D} Section") {
                            withAnimation(Motion.smooth) { SidebarLayout.shared.setGroupHidden(key, true) }
                        }
                        Divider()
                        Button("Customize Sidebar\u{2026}") { SidebarLayout.shared.customizing = true }
                    }
                    .help("Drag to reorder sections")
            } else {
                label
            }
        }
    }
}

extension View {
    /// Accepts sidebar drags: a row from the same group lands at `row`, a section lands where `group` is.
    func sidebarDropTarget(group: String, keys: [String], row: (id: String, visible: [SidebarItem])?) -> some View {
        modifier(SidebarDropTarget(group: group, keys: keys, row: row))
    }
}

private struct SidebarDropTarget: ViewModifier {
    let group: String
    let keys: [String]
    let row: (id: String, visible: [SidebarItem])?
    @State private var targeted = false

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .top) {
                if targeted {
                    Capsule().fill(Color.syAccent).frame(height: 2).offset(y: -2).allowsHitTesting(false)
                }
            }
            .dropDestination(for: String.self) { payloads, _ in
                guard let drag = payloads.first.flatMap(SidebarDrag.init(payload:)) else { return false }
                let layout = SidebarLayout.shared
                var done = false
                withAnimation(Motion.smooth) {
                    switch drag {
                    case .row(let from, let id):
                        if from == group, let row { done = layout.drop(item: id, onto: row.id, group: group, visible: row.visible) }
                    case .section(let key):
                        done = layout.drop(group: key, onto: group, visible: keys)
                    }
                }
                return done
            } isTargeted: { targeted = $0 }
    }
}

private struct SidebarCompactKey: EnvironmentKey {
    static let defaultValue = false
}

private struct SidebarGroupKeysKey: EnvironmentKey {
    static let defaultValue: [String] = []
}

extension EnvironmentValues {
    /// The sidebar draws the glass mockup's rows (agents.html `.nav`): 31 pt rows, a 10 pt
    /// continuous selection pill 8 pt in from the panel, 15 pt icons.
    @Entry var sidebarGlass = false
    /// Titles of collapsed sidebar sections. Under glass a collapsed section is hidden entirely
    /// (no empty header), and the rows' menu offers to show them again.
    @Entry var sidebarCollapsedTitles: [String] = []
}

/// The glass sidebar's shared metrics and fills, from agents.html (`.nav`, `.nav.on`, `--sel`).
enum GlassSidebar {
    static let rowHeight: CGFloat = 31
    static let rowRadius: CGFloat = 10
    static let iconSide: CGFloat = 15
    /// A sidebar List cell already sits 16 pt in from the panel edge; rows pull out by 8 so
    /// the pill lands 8 pt from the panel, as in the mockup.
    static let cellOutset: CGFloat = 8
    static let headerIndent: CGFloat = 4.5

    /// One selection colour app-wide: see `GlassChrome.selectionFill` / `GlassSelection`.
    static func selection(dark: Bool) -> Color { GlassChrome.selectionFill(dark: dark) }

    static func hover(dark: Bool) -> Color { GlassChrome.hoverFill(dark: dark) }

    /// The user's accent colour as drawn in the given appearance, fixed in sRGB.
    static func systemAccent(dark: Bool) -> Color {
        var resolved = NSColor.controlAccentColor
        (NSAppearance(named: dark ? .darkAqua : .aqua) ?? NSAppearance.currentDrawing()).performAsCurrentDrawingAppearance {
            resolved = NSColor.controlAccentColor.usingColorSpace(.sRGB) ?? NSColor.controlAccentColor
        }
        return Color(nsColor: resolved)
    }
    static func rimTop(dark: Bool) -> Color { .white.opacity(dark ? 0.22 : 0.9) }
    static func line(dark: Bool) -> Color { (dark ? Color.white : Color.black).opacity(dark ? 0.08 : 0.09) }

    /// Icon colour: System style uses the accent on every row, the colour-coded themes
    /// (Classic, Signals) their section colours, everything else the muted text colour.
    static func icon(section: SidebarSection, item: Color) -> Color {
        if !Theme.isBrand { return .syAccent }
        if Theme.isSignals { return SidebarSignal.color(section) }
        if Theme.isClassic { return item }
        return .syMuted
    }
}

/// The selection pill: a soft fill with the glass's half-point top highlight.
struct GlassSidebarPill: View {
    var selected = true
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let dark = scheme == .dark
        let shape = RoundedRectangle(cornerRadius: GlassSidebar.rowRadius, style: .continuous)
        if selected {
            GlassSelection(shape: shape, cached: false)
        } else {
            shape.fill(GlassSidebar.hover(dark: dark))
        }
    }
}

extension EnvironmentValues {
    var sidebarCompact: Bool {
        get { self[SidebarCompactKey.self] }
        set { self[SidebarCompactKey.self] = newValue }
    }

    var sidebarGroupKeys: [String] {
        get { self[SidebarGroupKeysKey.self] }
        set { self[SidebarGroupKeysKey.self] = newValue }
    }
}

/// The rows of one sidebar group, in the user's order, with drag-to-reorder and a rename menu.
struct SidebarItemList: View {
    let group: String
    let items: [SidebarItem]
    @State private var layout = SidebarLayout.shared
    @Environment(\.sidebarGroupKeys) private var groupKeys
    @Environment(\.sidebarCollapsedTitles) private var collapsedTitles

    var body: some View {
        let visible = layout.visible(items, group: group)
        ForEach(visible) { item in
            SidebarRow(section: item.section, title: layout.title(for: item.section, default: item.title), icon: item.icon, color: item.color, count: item.count, group: item.group)
                .contextMenu {
                    Button("Rename\u{2026}") { layout.renaming = item }
                    if layout.hasCustomName(item.section) {
                        Button("Restore \u{201C}\(item.title)\u{201D}") { layout.resetName(item.section) }
                    }
                    Button("Hide \u{201C}\(layout.title(for: item.section, default: item.title))\u{201D}") {
                        withAnimation(Motion.smooth) { layout.setHidden(item.id, true) }
                    }
                    Divider()
                    if !collapsedTitles.isEmpty {
                        Button("Show Collapsed Sections") {
                            withAnimation(Motion.smooth) {
                                for title in collapsedTitles { UserDefaults.standard.set(true, forKey: "sidebar.expanded.\(title)") }
                            }
                        }
                    }
                    Button("Customize Sidebar\u{2026}") { layout.customizing = true }
                    if layout.isCustomised {
                        Button("Reset Sidebar") { withAnimation(Motion.fade) { layout.resetAll() } }
                    }
                }
        }
        // The list's own drag-to-reorder: `.draggable` on a row inside a sidebar List never starts a drag.
        .onMove { from, to in
            withAnimation(Motion.smooth) { layout.move(in: group, visible: visible, from: from, to: to) }
        }
    }
}

struct SidebarRow: View {
    @Environment(AppModel.self) private var app
    @Environment(\.sidebarCompact) private var compact
    @Environment(\.sidebarGlass) private var sidebarGlass
    @Environment(\.colorScheme) private var scheme
    let section: SidebarSection
    let title: String
    let icon: String
    let color: Color
    var count = 0
    var group: String?
    @State private var hovering = false

    private var spoken: String { group.map { "\($0): \(title)" } ?? title }

    private var glass: Bool { sidebarGlass && !compact }

    private func iconColor(_ selected: Bool) -> Color {
        if glass {
            // System style: the accent resolved for the SwiftUI scheme (#0A84FF dark), not the
            // light variant the sidebar table's own appearance hands back.
            if !Theme.isBrand { return GlassSidebar.systemAccent(dark: scheme == .dark) }
            return GlassSidebar.icon(section: section, item: color)
        }
        if Theme.isTide { return selected ? .syAccent : .syAccent.opacity(0.85) }
        if Theme.isSignals { return SidebarSignal.color(section) }
        if Theme.isClassic { return color }
        return selected ? .syText : .syMuted
    }

    /// Agents swaps its terminal icon for a rocking sailboat while any agent is working.
    @ViewBuilder
    private func icon(_ selected: Bool) -> some View {
        if section == .claude, app.claude.tabs.contains(where: { $0.state == .working }) {
            AgentShipIcon(color: iconColor(selected))
                .frame(width: glass ? GlassSidebar.iconSide : nil, height: glass ? GlassSidebar.iconSide : nil)
        } else {
            // Glass: Agents uses the mockup's sailboat glyph.
            SidebarIcon(systemImage: glass && section == .claude ? "sailboat" : icon, color: iconColor(selected), side: glass ? GlassSidebar.iconSide : nil)
        }
    }

    private var countText: String {
        section == .notifications && count >= GitHubAPI.notificationPageSize ? "\(GitHubAPI.notificationPageSize)+" : "\(count)"
    }

    /// agents.html `.nav`: 31 pt row, 0 10 padding, 10 pt gap, 13 pt regular text (selection
    /// does not bold it), 11.5 pt dim count; the pill sits 8 pt in from the panel edges.
    private func glassRow(_ selected: Bool) -> some View {
        HStack(spacing: 10) {
            icon(selected)
            Text(title)
                .font(.syBody)
                .foregroundStyle(Color.syText)
                .lineLimit(1)
            Spacer(minLength: 4)
            if count > 0 {
                Text(countText)
                    .countTransition(count)
                    .font(.sy(size: 11.5).monospacedDigit())
                    .foregroundStyle(Color.syDim)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: GlassSidebar.rowHeight)
        .background {
            if selected {
                GlassSidebarPill()
            } else if hovering {
                GlassSidebarPill(selected: false)
            }
        }
        .contentShape(Rectangle())
        .padding(.horizontal, -GlassSidebar.cellOutset)
    }

    var body: some View {
        let selected = app.section == section || (section == .prs(.mine) && app.section == .myPRsByRepo)
        Group {
            if glass {
                glassRow(selected)
            } else {
                classicRow(selected)
            }
        }
        // Selected through the sidebar List's selection (see SidebarView), so the whole row can be dragged to reorder.
        .tag(section)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { app.section = section }
        .onScrollSafeHover { hovering = $0 }
        .animation(Motion.fade, value: selected)
        .listRowInsets(glass ? EdgeInsets() : EdgeInsets(top: 1, leading: 6, bottom: 1, trailing: 6))
        .help(count > 0 ? "\(spoken) (\(count))" : spoken)
        .accessibilityLabel(spoken)
        .accessibilityValue(count > 0 ? "\(count)" : "")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func classicRow(_ selected: Bool) -> some View {
        Group {
                if compact {
                    icon(selected)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, Space.xs)
                        .overlay(alignment: .topTrailing) {
                            if count > 0 {
                                Text(count > 99 ? "99+" : "\(count)")
                                    .countTransition(count)
                                    .font(.syCaption2.monospacedDigit().weight(.semibold))
                                    .foregroundStyle(Color.syOnAccent)
                                    .lineLimit(1)
                                    .fixedSize()
                                    .padding(.horizontal, 4)
                                    .background(Capsule().fill(Color.syAccentFill))
                                    .offset(x: 2, y: -3)
                            }
                        }
                } else {
                    HStack(spacing: 8) {
                        icon(selected)
                        Text(title)
                            .font(.syBody)
                            .foregroundStyle(selected ? Color.syText : Color.syText.opacity(0.86))
                            .fontWeight(selected ? .medium : .regular)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        if count > 0 {
                            Text(countText)
                                .countTransition(count)
                                .font(.syCaption.monospacedDigit())
                                .foregroundStyle(Color.syDim)
                        }
                    }
                    .padding(.leading, Space.m)
                    .padding(.trailing, Space.m)
                    .padding(.vertical, 5)
                }
            }
            .background {
                let shape = RoundedRectangle(cornerRadius: Radius.m + 1, style: .continuous)
                if selected {
                    shape.fill(Color.sySelected)
                } else if hovering {
                    shape.fill(Color.syHover)
                }
            }
            .contentShape(Rectangle())
    }
}

enum SidebarSignal {
    static func color(_ section: SidebarSection) -> Color {
        switch section {
        case .overview, .prs(.mine), .myPRsByRepo, .issues(.mine): return .syAccent
        case .notifications, .prs(.reviewRequested), .prs(.assigned), .issues(.assigned): return .syAmber
        case .prs(.mentioned), .issues(.mentioned): return .syViolet
        case .prs(.reviewed): return .syGreen
        case .claude: return .syCoral
        case .jira, .projects, .stacks: return .syIndigo
        case .allPRs, .repos: return .syTeal
        }
    }
}

struct SidebarIcon: View {
    let systemImage: String
    let color: Color
    /// Frame side; the glass sidebar uses the mockup's 15 pt icon box.
    var side: CGFloat? = nil

    var body: some View {
        let side = self.side ?? TextZoom.shared.size(21)
        Image(systemName: systemImage.hasSuffix(".fill") ? String(systemImage.dropLast(5)) : systemImage)
            .font(.syIcon(13, weight: .regular))
            .foregroundStyle(color)
            .frame(width: side, height: side)
            .accessibilityHidden(true)
    }
}

struct BrandToolbar: ViewModifier {
    static let glassKey = "ui.glassToolbar"
    @AppStorage(BrandToolbar.glassKey) private var glass = false
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        if GlassChrome.isActive(reduceTransparency: reduceTransparency) {
            // The translucent window backdrop runs up under the title bar; an opaque bar
            // would cut it off. Toolbar items get PullYard's own capsules (GlassToolbar.swift).
            content.toolbarBackground(.hidden, for: .windowToolbar)
        } else if Theme.isBrand, !(glass && GlassSupport.isAvailable) {
            content.toolbarBackground(Color.syBar, for: .windowToolbar)
        } else {
            content
        }
    }
}

extension PRFilter {
    var tint: Color {
        switch self {
        case .reviewRequested: return .sySky
        case .mine: return .syViolet
        case .assigned: return .syTeal
        case .mentioned: return .syIndigo
        case .reviewed: return .syGreen
        }
    }

    var tileIcon: String {
        switch self {
        case .reviewRequested: return "eye.fill"
        case .mine: return "person.fill"
        case .assigned: return "person.badge.clock.fill"
        case .mentioned: return "at"
        case .reviewed: return "checkmark.bubble.fill"
        }
    }
}

extension IssueFilter {
    var tint: Color {
        switch self {
        case .assigned: return .syTeal
        case .mine: return .syGreen
        case .mentioned: return .syIndigo
        }
    }

    var tileIcon: String {
        switch self {
        case .assigned: return "person.badge.clock.fill"
        case .mine: return "smallcircle.filled.circle"
        case .mentioned: return "at"
        }
    }
}

struct ContentColumn: View {
    @Environment(AppModel.self) private var app
    /// The Agents sessions list is built once and kept mounted (hidden) while other lists are
    /// shown, so coming back to Agents doesn't rebuild hundreds of session rows.
    @State private var keptAgents = false
    @State private var keptLists = false
    /// The list shown by the kept-alive list layer: the current section, or the last non-Agents
    /// one while Agents is on screen, so the hidden layer doesn't switch (and rebuild).
    @State private var listSection: SidebarSection?

    var body: some View {
        let isAgents = app.section == .claude
        ZStack {
            if keptAgents || isAgents {
                ClaudeProjectsColumn().keepAlive(section: .claude)
            }
            if keptLists || !isAgents {
                Group {
                    if app.forge != nil {
                        forgeContent
                    } else {
                        gitHubContent
                    }
                }
                .keepAlive(group: .rest)
            }
        }
        .onChange(of: app.section, initial: true) {
            if app.section == .claude { keptAgents = true } else { keptLists = true; listSection = app.section }
        }
    }

    private var shown: SidebarSection? { listSection ?? app.section }

    @ViewBuilder
    private var forgeContent: some View {
        let account = app.account?.id ?? ""
        switch shown {
        case .prs(let f) where app.forgeSupports(shown):
            ForgeListView(kind: .pulls(f)).id("forge-pr-\(f.rawValue)-\(account)")
        case .myPRsByRepo where app.forgeSupports(shown):
            ForgeListView(kind: .pullsByProject).id("forge-pr-grouped-\(account)")
        case .issues(let f) where app.forgeSupports(shown):
            ForgeListView(kind: .issues(f)).id("forge-issue-\(f.rawValue)-\(account)")
        case .notifications where app.forgeSupports(shown):
            ForgeInboxView().id("forge-inbox-\(account)")
        case .repos where app.forgeSupports(shown):
            ForgeReposView().id("forge-repos-\(account)")
        case .claude:
            ClaudeProjectsColumn()
        default:
            ForgeUnavailableView()
        }
    }

    @ViewBuilder
    private var gitHubContent: some View {
        switch shown {
        case .notifications:
            NotificationsView()
        case .prs(let f):
            SearchListView(title: f.title, kind: "pr", baseQuery: f.query).id("pr-\(f.rawValue)")
        case .myPRsByRepo:
            SearchListView(title: PRFilter.mine.title, kind: "pr", baseQuery: PRFilter.mine.query, grouped: true).id("pr-mine-by-repo")
        case .allPRs:
            AllPRsView()
        case .stacks:
            StacksListView()
        case .issues(let f):
            SearchListView(title: "Issues: \(f.title)", kind: "issue", baseQuery: f.query).id("issue-\(f.rawValue)")
        case .repos:
            ReposView()
        case .projects:
            ProjectsListView()
        case .claude:
            ClaudeProjectsColumn()
        case .overview, .jira:
            Color.clear
        case nil:
            Text("Select a section").foregroundStyle(Color.syMuted)
        }
    }
}

struct OpenLinkSheet: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var invalid = false

    var body: some View {
        SheetFrame(title: "Open by link") {
            if app.forge != nil {
                Label("Opening links works with GitHub accounts. \(app.provider.title) \(app.provider.requestTitle)s open from the lists in the sidebar.", systemImage: "info.circle")
                    .font(.syCallout)
                    .foregroundStyle(Color.syMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            TextField("https://github.com/org/repo/pull/123 or org/repo#123", text: $text)
                .glassSheetTextField()
                .onSubmit(open)
                .disabled(app.forge != nil)
                .accessibilityLabel("Link")
            if invalid {
                Label("Couldn’t recognize the link. Paste a GitHub pull request, issue, commit or repository URL.", systemImage: "exclamationmark.triangle.fill")
                    .font(.syCaption)
                    .foregroundStyle(Color.syRed)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Open", action: open).glassSheetPrimary().keyboardShortcut(.defaultAction).disabled(app.forge != nil)
            }
            .glassSheetPills()
        }
        .onAppear {
            if let s = NSPasteboard.general.string(forType: .string), GitHubURL.parse(s) != nil { text = s }
        }
    }

    private func open() {
        guard app.forge == nil else { return }
        guard let r = GitHubURL.parse(text) else {
            invalid = true
            return
        }
        app.open(r)
        dismiss()
    }
}

struct RateLimitBanner: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        if let until = app.rateLimitedUntil {
            HStack(spacing: 6) {
                Image(systemName: "hourglass").foregroundStyle(Color.syAmber)
                Text("\(app.provider.title) rate limit reached. Updates resume at \(until.formatted(date: .omitted, time: .shortened)).")
                    .foregroundStyle(Color.syMuted)
                    .lineLimit(1)
            }
            .font(.syCaption)
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .pyGlassCapsule(outline: false)
            .overlay(Capsule().stroke(Color(nsColor: .separatorColor)))
            .padding(.bottom, app.clipboardRoute == nil ? 16 : 0)
            .allowsHitTesting(false)
            .transition(.opacity)
        }
    }
}

struct SyncErrorBanner: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        if let error = app.syncError, app.rateLimitedUntil == nil {
            HStack(spacing: 6) {
                Image(systemName: "wifi.exclamationmark").foregroundStyle(Color.syAmber)
                Text(RefreshFailure(error, rateLimitedUntil: nil).banner(service: app.provider.title, updated: app.lastBadgeRefresh)).foregroundStyle(Color.syMuted).lineLimit(1)
                Button("Retry") { Task { await app.refreshBadges() } }
                    .buttonStyle(.borderless)
                    .foregroundStyle(Color.sySky)
            }
            .font(.syCaption)
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .pyGlassCapsule(outline: false)
            .overlay(Capsule().stroke(Color(nsColor: .separatorColor)))
            .padding(.bottom, app.clipboardRoute == nil ? 16 : 0)
            .help(RefreshText.withCode(error))
            .transition(.opacity)
        }
    }
}

struct ClipboardBanner: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        if let route = app.clipboardRoute {
            HStack(spacing: 10) {
                Image(systemName: "doc.on.clipboard")
                Text("In clipboard: \(title(route))").lineLimit(1)
                Button("Open") {
                    app.open(route)
                    app.clipboardRoute = nil
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                Button {
                    app.clipboardRoute = nil
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.borderless)
                .help("Dismiss")
                .accessibilityLabel("Dismiss")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .pyGlassCapsule(outline: false)
            .overlay(Capsule().stroke(Color(nsColor: .separatorColor)))
            .shadow(radius: 8, y: 2)
            .padding(.bottom, 16)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    private func title(_ r: Route) -> String {
        switch r {
        case .pr(let ref): return "PR \(ref.title)"
        case .issue(let ref): return "Issue \(ref.title)"
        default: return ""
        }
    }
}

struct SidebarPulseCard: View {
    @Environment(AppModel.self) private var app
    @Environment(\.sidebarGlass) private var glass
    @Environment(\.colorScheme) private var scheme
    @State private var hovering = false

    var body: some View {
        let waiting = app.reviewRequestCount
        let attention = app.claude.attentionCount
        let summary = app.myPRSummary
        let failing = summary.failing
        let ready = summary.ready
        let prefix = app.provider.numberPrefix
        let sailed = Harbor.shared.sailedToday
        Button { app.section = .overview } label: {
            VStack(alignment: .leading, spacing: glass ? 0 : 7) {
                HStack(spacing: glass ? 7 : 8) {
                    if glass {
                        Image(systemName: "sailboat")
                            .font(.syIcon(13, weight: .regular))
                            .foregroundStyle(Color.syText)
                            .accessibilityHidden(true)
                    } else {
                        ShipLineMark(size: 22)
                    }
                    Text("Today")
                        .font(.sy(size: 14, weight: glass ? .bold : .semibold))
                        .foregroundStyle(Color.syText)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.syIcon(9))
                        .foregroundStyle(Color.syDim)
                        .opacity(hovering ? 1 : 0)
                }
                .padding(.bottom, glass ? 6 : 0)
                if waiting > 0 {
                    pulseLine(icon: "eye.fill", tint: .sySky, text: plural(waiting, "review waits", "reviews wait") + " for you")
                }
                if let first = failing.first {
                    pulseLine(icon: "xmark.circle.fill", tint: .syRed, text: failing.count == 1 ? "\(prefix)\(first.number) has failing checks" : "\(failing.count) with failing checks")
                }
                if let first = ready.first {
                    pulseLine(icon: "arrow.triangle.merge", tint: .syGreen, text: ready.count == 1 ? "\(prefix)\(first.number) is ready to merge" : "\(ready.count) ready to merge")
                }
                if let line = app.claude.statusLine {
                    if attention > 0 {
                        pulseLine(icon: "hand.raised.fill", tint: .syCoral, text: line, ink: .syCoralInk)
                    } else {
                        pulseLine(icon: "terminal.fill", tint: .syCoral, text: line)
                    }
                }
                if app.unreadCount > 0 {
                    pulseLine(icon: "bell.fill", tint: .syAmber, text: plural(app.unreadCount, "unread notification", "unread notifications"))
                }
                if waiting == 0, failing.isEmpty, ready.isEmpty, app.claude.statusLine == nil, app.unreadCount == 0 {
                    pulseLine(icon: "checkmark", tint: .syDim, text: "Nothing needs you right now")
                }
                if sailed > 0 {
                    HStack(spacing: glass ? 7 : 6) {
                        ShipLineMark(size: glass ? 12 : 14, color: .sySky, lineWidth: 1.2)
                            .frame(width: glass ? 12 : 14)
                        Text("\(sailed) sailed today")
                            .font(glass ? .sy(size: 11.5) : .syCaption)
                            .foregroundStyle(Color.syMuted)
                            .lineLimit(1)
                            .countTransition(sailed)
                    }
                    .frame(height: glass ? Self.glassLineHeight : nil)
                    .padding(.vertical, glass ? 2 : 0)
                    .transition(.opacity)
                }
            }
            .padding(.horizontal, glass ? 11 : 12)
            .padding(.vertical, glass ? 10 : 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background { cardBackground }
            .contentShape(Rectangle())
        }
        .buttonStyle(PYPress())
        .onScrollSafeHover { h in withAnimation(.easeOut(duration: Motion.Dur.fast)) { hovering = h } }
        .padding(.horizontal, 8)
        .padding(.bottom, 8)
        .help("Open Overview (⌥⌘0)")
        .accessibilityLabel("Today: open Overview")
    }

    /// Glass (agents.html `.today`): translucent black over the panel with a half-point light
    /// ring, radius 14. Opaque: the raised card it always had.
    @ViewBuilder
    private var cardBackground: some View {
        if glass {
            let dark = scheme == .dark
            let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
            shape.fill(dark ? Color.black.opacity(0.22) : Color.syText.opacity(0.045))
                .overlay { if hovering { shape.fill(Color.syHover) } }
                .overlay { shape.strokeBorder(GlassSidebar.line(dark: dark), lineWidth: 0.5) }
        } else {
            let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
            shape.fill(Color.syRaised)
                .overlay { if hovering { shape.fill(Color.syHover) } }
                .overlay(shape.strokeBorder(Color.syLine))
        }
    }

    private static let glassLineHeight: CGFloat = 11.5 * 1.45

    private func pulseLine(icon: String, tint: Color, text: String, ink: Color = .syMuted) -> some View {
        HStack(spacing: glass ? 7 : 6) {
            Image(systemName: icon)
                .font(.syIcon(glass ? 9 : 10))
                .foregroundStyle(tint)
                .frame(width: glass ? 12 : 14)
            Text(text)
                .font(glass ? .sy(size: 11.5) : .syCaption)
                .foregroundStyle(ink)
                .lineLimit(1)
                .contentTransition(Motion.reduced ? .identity : .numericText())
                .animation(Motion.count, value: text)
        }
        // Mockup `.today .l`: 11.5 pt at line-height 1.45 plus 2 pt padding = 20.7 pt pitch.
        .frame(height: glass ? Self.glassLineHeight : nil)
        .padding(.vertical, glass ? 2 : 0)
        .transition(.opacity)
    }
}

private struct EdgePanelContent: View {
    let sidebarWidth: CGFloat
    @Environment(AppModel.self) private var app

    var body: some View {
        HStack(spacing: 0) {
            SidebarView()
                .frame(width: sidebarWidth)
                .surface(.sidebar)
            if !(app.section == .overview && app.forge == nil) {
                Rectangle().fill(Color.syLine).frame(width: 1)
                ContentColumn()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .surface(.list)
            }
        }
    }
}

/// Turns off the sidebar table's own selection highlight; rows draw their own.
private struct SidebarHighlightOff: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let v = Probe()
        return v
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        (nsView as? Probe)?.apply()
    }

    private final class Probe: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            apply()
            DispatchQueue.main.async { [weak self] in self?.apply() }
        }

        func apply() {
            guard let root = window?.contentView ?? superview else { return }
            for table in Self.tables(in: root) where table.style == .sourceList || table.enclosingScrollView?.frame.width ?? 0 < 420 {
                table.selectionHighlightStyle = .none
            }
        }

        private static func tables(in view: NSView) -> [NSTableView] {
            var out: [NSTableView] = []
            if let t = view as? NSTableView { out.append(t) }
            for sub in view.subviews { out += tables(in: sub) }
            return out
        }
    }
}

/// Under Liquid Glass the main window itself turns translucent: a behind-window vibrancy
/// view lets the desktop show through softly, and the theme's window colour on top keeps the
/// palette (denser for Regular, lighter for Clear). The floating panels then sit on this.
/// Off, unsupported or with Reduce Transparency the window keeps its opaque background.
private struct WindowGlassBackground: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        if GlassChrome.isActive(reduceTransparency: reduceTransparency) {
            content.background {
                ZStack {
                    // Clear lets a little of the desktop through; Regular is the theme backdrop alone.
                    if Theme.glass == .clear { BehindWindowVibrancy() }
                    ThemeBackdrop(reportsFrame: true).opacity(Theme.glass == .clear ? 0.82 : 1)
                }
                .ignoresSafeArea()
                .allowsHitTesting(false)
            }
        } else {
            content
        }
    }
}

/// The native behind-window material (what Finder and Mail use for their translucent chrome).
/// It is composited by the window server, so it costs nothing per scroll frame.
private struct BehindWindowVibrancy: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .underWindowBackground
        view.blendingMode = .behindWindow
        view.state = .followsWindowActiveState
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

/// macOS 26 gives every scroll view next to the toolbar a soft "scroll edge effect" (a blurred,
/// faded edge) that the system re-renders on every scroll frame. On a 120 Hz display that work
/// shows up as micro-stutter in every list, with the app's main thread idle. Our bars are opaque,
/// so the effect adds nothing visible worth that cost.
private struct NoScrollEdgeEffect: ViewModifier {
    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *), !ScrollProbe.experiment("edge") {
            content.scrollEdgeEffectHidden(true, for: .all)
        } else {
            content
        }
        #else
        content
        #endif
    }
}

/// The list column's surface under glass. On the Agents screen the sessions list sits straight on
/// the window backdrop with no panel (as in the approved mockup); elsewhere it is a glass panel.
private struct ListColumnSurface: ViewModifier {
    let bare: Bool
    /// Adds the 10pt side padding the Agents sessions column draws itself.
    var padded = false
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        if bare, GlassChrome.isActive(reduceTransparency: reduceTransparency) {
            content.scrollContentBackground(.hidden).padding(.horizontal, padded ? 10 : 0)
                // Rows draw the app-wide GlassSelection; AppKit's own blue highlight must not.
                .background(ListColumnHighlightOff())
        } else {
            content.pyGlassPanel(fallback: .list)
        }
    }
}

/// Turns off AppKit's selection highlight for the tables inside the list column (glass only),
/// so the rows' own `GlassSelection` is the one selection look. Re-applied on every SwiftUI
/// update and shortly after, because section switches create new tables.
private struct ListColumnHighlightOff: NSViewRepresentable {
    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ nsView: Probe, context: Context) { nsView.schedule() }

    final class Probe: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            schedule()
        }

        func schedule() {
            apply()
            for delay in [0.05, 0.3, 1.0] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.apply() }
            }
        }

        private func apply() {
            guard let root = window?.contentView else { return }
            let mine = convert(bounds, to: nil)
            for table in Self.tables(in: root) where table.selectionHighlightStyle != .none {
                guard let scroll = table.enclosingScrollView else { continue }
                let frame = scroll.convert(scroll.bounds, to: nil)
                let overlap = frame.intersection(mine)
                if !overlap.isNull, overlap.width >= frame.width * 0.8 {
                    table.selectionHighlightStyle = .none
                }
            }
        }

        private static func tables(in view: NSView) -> [NSTableView] {
            var out: [NSTableView] = []
            if let t = view as? NSTableView { out.append(t) }
            for sub in view.subviews { out += tables(in: sub) }
            return out
        }
    }
}

