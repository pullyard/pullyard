import AppKit
import SwiftUI

struct ClaudeTerminalHost: NSViewRepresentable {
    let tab: ClaudeTab
    var zoom = TextZoom.shared.scale

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        attach(to: container)
        return container
    }

    func updateNSView(_ container: NSView, context: Context) {
        if tab.terminal.superview !== container {
            container.subviews.forEach { $0.removeFromSuperview() }
            attach(to: container)
        }
        let size = TextZoom.shared.size(12.5)
        if tab.terminal.font.pointSize != size {
            tab.terminal.font = .monospacedSystemFont(ofSize: size, weight: .regular)
        }
    }

    private func attach(to container: NSView) {
        let term = tab.terminal
        term.removeFromSuperview()
        term.applyAppearance()
        term.frame = container.bounds
        term.autoresizingMask = [.width, .height]
        container.addSubview(term)
        DispatchQueue.main.async { term.window?.makeFirstResponder(term) }
    }
}

struct ClaudeProjectsColumn: View {
    @Environment(AppModel.self) private var app
    @State private var query = ""
    @State private var expanded: Set<String> = []
    @State private var collapsedParents: Set<String> = []
    @State private var showArchived = false
    @State private var pickerFor: ClaudeProfile?
    @State private var envDraft: AgentEnvironmentDraft?
    @State private var dropTarget: String?
    @AppStorage("agents.openCollapsed") private var openCollapsed = false
    @AppStorage("agents.headerActions") private var headerActionsRaw = ""
    private var prefs: AgentSessionPrefs { AgentSessionPrefs.shared }
    @State private var ready = false
    @State private var cursor: String?
    @FocusState private var listFocused: Bool
    @State private var scrollProxy = PYScrollProxy()
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var ws: ClaudeWorkspace { app.claude }
    /// Glass chrome (mockup `.agents` column): rows inset 10 from the column edge, pill selection.
    private var glass: Bool { GlassChrome.isActive(reduceTransparency: reduceTransparency) }

    private var agentsSubtitle: String {
        let attention = ws.attentionCount
        if attention > 0 { return "\(attention) waiting for you" }
        let running = ws.tabs.filter(\.running).count
        if running > 0 { return "\(running) running" }
        return ws.tabs.isEmpty ? "" : plural(ws.tabs.count, "open session", "open sessions")
    }

    private struct NavTarget {
        let key: String
        let open: () -> Void
    }

    private struct SidebarGroup: Identifiable {
        let id: String
        let title: String
        var project: ClaudeProject?
        var profile: ClaudeProfile?
        let sessions: [ClaudeSessionInfo]
        var count: Int
        var headerless = false
    }

    private func listed(_ sessions: [ClaudeSessionInfo], limit: Int = 40) -> [ClaudeSessionInfo] {
        Array(sessions.filter { (showArchived || !prefs.isArchived($0)) && !prefs.isPinned($0.id) }.prefix(query.isEmpty ? limit : 200))
    }

    private func nodes(_ group: SidebarGroup) -> [SessionTree.Node] {
        SessionTree.build(group.sessions, detached: prefs.detached)
    }

    private var groups: [SidebarGroup] {
        let projects = filtered
        switch prefs.grouping {
        case .folder:
            return prefs.ordered(projects).map { p in
                SidebarGroup(id: p.id, title: p.name, project: p, sessions: listed(p.sessions), count: p.sessions.count)
            }
        case .account:
            let all = projects.flatMap(\.sessions).sorted { $0.modified > $1.modified }
            return ClaudeProfiles.shared.visible.compactMap { profile in
                let mine = all.filter { ($0.profileID ?? ClaudeProfiles.defaultID) == profile.id }
                guard !mine.isEmpty else { return nil }
                return SidebarGroup(id: "account:" + profile.id, title: profile.label, profile: profile, sessions: listed(mine, limit: 60), count: mine.count)
            }
        case .none:
            let all = projects.flatMap(\.sessions).sorted { $0.modified > $1.modified }
            return [SidebarGroup(id: "all", title: "", sessions: listed(all, limit: 80), count: all.count, headerless: true)]
        }
    }

    private func isOpen(_ g: SidebarGroup) -> Bool {
        g.headerless || expanded.contains(g.id) || !query.isEmpty
    }

    private var pinnedSessions: [ClaudeSessionInfo] {
        query.isEmpty
            ? prefs.pinned.compactMap { ws.sessionsByID[$0] }
            : prefs.pinned.compactMap { id in filtered.lazy.flatMap(\.sessions).first { $0.id == id } }
    }

    private var navTargets: [NavTarget] {
        var out = (openCollapsed ? [] : ws.listedTabs).map { tab in NavTarget(key: "tab:\(tab.id.uuidString)") { ws.selectedTabID = tab.id } }
        out += pinnedSessions.map { s in NavTarget(key: s.id) { ws.resume(s) } }
        for group in groups where isOpen(group) {
            for node in nodes(group) {
                let s = node.session
                out.append(NavTarget(key: s.id) { ws.resume(s) })
                guard !collapsedParents.contains(node.id) else { continue }
                out += node.children.map { child in NavTarget(key: child.id) { ws.resume(child) } }
            }
        }
        return out
    }

    private func moveCursor(_ delta: Int) {
        let keys = navTargets.map(\.key)
        guard !keys.isEmpty else { return }
        let start = cursor.flatMap { keys.firstIndex(of: $0) } ?? ws.selectedTabID.flatMap { keys.firstIndex(of: "tab:\($0.uuidString)") }
        let next = start.map { min(max($0 + delta, 0), keys.count - 1) } ?? (delta > 0 ? 0 : keys.count - 1)
        cursor = keys[next]
    }

    private func openCursor() -> Bool {
        guard let target = navTargets.first(where: { $0.key == cursor }) else { return false }
        target.open()
        return true
    }

    private func shortcut(_ key: Character) -> Bool {
        guard let cursor, let s = ws.sessionsByID[cursor] else { return false }
        switch key {
        case "p": withAnimation(Motion.smooth) { prefs.togglePin(s.id) }
        case "u": toggleUnread(s)
        case "r": rename(s)
        case "f": ws.resume(s, fork: true)
        case "a": PipelineCenter.shared.askArchive(s)
        case "d": ws.trash(s)
        default: return false
        }
        return true
    }

    private var accountScoped: [ClaudeProject] {
        guard ws.accountFilter != nil, ClaudeProfiles.shared.hasSeveral else { return ws.projects }
        return ws.projects.compactMap { p in
            let s = ws.visibleSessions(p.sessions)
            return s.isEmpty ? nil : ClaudeProject(id: p.id, path: p.path, sessions: s)
        }
    }

    private var filtered: [ClaudeProject] {
        guard !query.isEmpty else { return accountScoped }
        return accountScoped.compactMap { p in
            if p.name.localizedCaseInsensitiveContains(query) { return p }
            let s = p.sessions.filter { prefs.title($0).localizedCaseInsensitiveContains(query) || ($0.branch ?? "").localizedCaseInsensitiveContains(query) }
            return s.isEmpty ? nil : ClaudeProject(id: p.id, path: p.path, sessions: s)
        }
    }

    private var pickerProfile: ClaudeProfile {
        ClaudeProfiles.shared.profile(id: ws.accountFilter) ?? ClaudeProfiles.shared.active
    }

    var body: some View {
        VStack(spacing: 0) {
            pinnedHeader
                .padding(.horizontal, 6)
                .padding(.top, 6)
                .padding(.bottom, 2)
            VStack(alignment: .leading, spacing: 0) {
                if ready, ClaudeAccountStore.shared.isLoggedIn || ClaudeProfiles.shared.hasSeveral {
                    PipelineSidebarSection(center: .shared, glass: glass)
                }
                openSection
                projectsHeader
            }
            .padding(.horizontal, 6)
            PYScrollView(proxy: scrollProxy) {
                VStack(alignment: .leading, spacing: 0) {
                    listContent
                }
                .padding(.horizontal, 6)
                .padding(.bottom, 6)
            }
            .onChange(of: cursor) { _, key in
                if let key { scrollProxy.scrollTo(key) }
            }
            .onChange(of: ws.selectedTabID) { _, id in
                guard let id, let tab = ws.tabs.first(where: { $0.id == id }) else { return }
                reveal(tab)
            }
        }
        .focusable()
        .focused($listFocused)
        .focusEffectDisabled()
        .onKeyPress(.downArrow) { moveCursor(1); return .handled }
        .onKeyPress(.upArrow) { moveCursor(-1); return .handled }
        .onKeyPress(.return) { openCursor() ? .handled : .ignored }
        .onKeyPress(characters: CharacterSet(charactersIn: "purfad")) { press in
            guard press.modifiers.subtracting(.capsLock).isEmpty, let key = press.characters.first else { return .ignored }
            return shortcut(key) ? .handled : .ignored
        }
        .claudeSurface(.list)
        .overlay { if ws.loadingProjects && ws.projects.isEmpty { SkeletonRows(avatar: false) } }
        .liveRefresh(updated: ws.projectsUpdated, refreshing: ws.loadingProjects) { await ws.reloadProjects() }
        .toolbarSearch(text: $query, prompt: "Search sessions")
        .modifier(SectionWindowTitle(title: "Agents", subtitle: agentsSubtitle))
        .panelToolbar {
            ToolbarItemGroup {
                if FixTour.isAvailable {
                    Button { FixTour.shared.start(app: app) } label: { Label("Fixes demo", systemImage: "checkmark.seal") }
                        .help("Walk through the recent chat fixes with mock data")
                }
                GlassToolbarAction("Open project", systemImage: "folder.badge.plus") { pickerFor = pickerProfile }
                    .disabled(!ClaudeAccountStore.shared.isLoggedIn && !ClaudeProfiles.shared.hasSeveral)
                    .help("New session in a project…")
            }
        }
        .pipelineArchiveDialog(.shared, place: .sessions)
        .sheet(item: $pickerFor) { AgentProjectPicker(profile: $0).environment(app) }
        .sheet(item: $envDraft) { d in AgentEnvironmentSheet(editing: d.editing, draftName: d.name, draftFolders: d.folders) }
        .onAppear {
            ws.sessionRows.ingest(cascadeIDs, mode: .cascade)
            ready = true
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await ClaudeAccountStore.shared.refresh() }
        }
        .task {
            ws.restoreOpenTabs()
            await ClaudeAccountStore.shared.refresh()
            await ws.reloadProjects(force: false)
            if expanded.isEmpty, let first = groups.first { expanded.insert(first.id) }
        }
        .onChange(of: app.refreshTick) { Task { await ws.reloadProjects(force: false) } }
        .onChange(of: prefs.grouping) { _, _ in
            if let first = groups.first { expanded.insert(first.id) }
        }
    }

    /// Account switcher and New session stay put while the history scrolls.
    @ViewBuilder
    private var pinnedHeader: some View {
        VStack(alignment: .leading, spacing: 0) {
            switch ClaudeAccountStore.shared.status {
            case .loggedIn(let info):
                AgentAccountSwitcher(info: info) { pickerFor = $0 }
                    .padding(.horizontal, 4)
                    .padding(.top, 2)
            case .loggedOut:
                Label("Not signed in to Claude — sign in on the right", systemImage: "person.crop.circle.badge.exclamationmark")
                    .font(.syCallout)
                    .foregroundStyle(Color.syAmber)
                    .padding(8)
                if ClaudeProfiles.shared.visible.count > 1 {
                    AgentAccountSwitcher(info: nil) { pickerFor = $0 }.padding(.horizontal, 4)
                }
            case .notInstalled:
                Label("Claude Code isn’t installed. See the right side.", systemImage: "exclamationmark.triangle")
                    .font(.syCallout)
                    .foregroundStyle(Color.syAmber)
                    .padding(8)
            default:
                if ClaudeProfiles.shared.hasSeveral {
                    AgentAccountSwitcher(info: nil) { pickerFor = $0 }.padding(.horizontal, 4)
                }
            }
            if ClaudeProfiles.shared.hasSeveral {
                AgentAccountTabs()
                    .padding(.horizontal, 4)
                    .padding(.top, 4)
            }
            if ClaudeAccountStore.shared.isLoggedIn || ClaudeProfiles.shared.hasSeveral {
                AgentNewSessionRow { pickerFor = pickerProfile }
                    .padding(.horizontal, 4)
                    .padding(.top, glass ? 8 : 4)
            }
        }
    }

    @ViewBuilder
    private var listContent: some View {
        if ClaudeAccountStore.shared.isLoggedIn || ClaudeProfiles.shared.hasSeveral {
            if ready { historyContent }
        } else if case .checking = ClaudeAccountStore.shared.status {
            HStack { Spacer(); PullYardLoader(size: 32); Spacer() }.padding(.top, 20)
        } else if case .unknown = ClaudeAccountStore.shared.status {
            HStack { Spacer(); PullYardLoader(size: 32); Spacer() }.padding(.top, 20)
        } else {
            VStack(alignment: .leading, spacing: 6) {
                Image(systemName: "lock.fill").font(.syTitle3).foregroundStyle(Color.syDim)
                Text("Session history and projects appear after you sign in to Claude.")
                    .font(.syCallout)
                    .foregroundStyle(Color.syMuted)
            }
            .padding(12)
        }
    }

    private var cascadeIDs: [String] {
        let all = groups
        let open = expanded.isEmpty ? Set(all.prefix(1).map(\.id)) : expanded
        return all.filter { $0.headerless || open.contains($0.id) }.flatMap { $0.sessions.prefix(30).map(\.id) }
    }

    /// Open tabs stay pinned under the header; only history below them scrolls.
    @ViewBuilder
    private var openSection: some View {
        let listedTabs = ws.listedTabs
        if ready, ClaudeAccountStore.shared.isLoggedIn || ClaudeProfiles.shared.hasSeveral, !listedTabs.isEmpty {
            AgentSectionHeader(title: "Open", collapsed: $openCollapsed, count: listedTabs.count) {
                OpenTabsMemory(ws: ws)
            }
            ForEach(openCollapsed ? [] : listedTabs) { tab in
                OpenTabRow(tab: tab, selected: ws.selectedTabID == tab.id, pinned: prefs.isPinned(tab.sessionId))
                    .modifier(AgentRowChrome(
                        glass: glass, glassRadius: 10,
                        selected: ws.selectedTabID == tab.id,
                        focused: listFocused && cursor == "tab:\(tab.id.uuidString)"
                    ))
                    .id("tab:\(tab.id.uuidString)")
                    .pyScrollID("tab:\(tab.id.uuidString)")
                    .onTapGesture {
                        ws.selectedTabID = tab.id
                        cursor = "tab:\(tab.id.uuidString)"
                        listFocused = true
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(ws.selectedTabID == tab.id ? [.isButton, .isSelected] : .isButton)
                    .accessibilityAction { ws.selectedTabID = tab.id }
                    .contextMenu { AgentTabMenu(tab: tab, ws: ws) }
                    .tabReorder(tab, ws: ws, vertical: true)
                    .transition(.opacity)
            }
        }
    }

    /// Projects / Recent header line, pinned above the scrolling project list.
    @ViewBuilder
    private var projectsHeader: some View {
        let groups = groups
        if ready, ClaudeAccountStore.shared.isLoggedIn || ClaudeProfiles.shared.hasSeveral,
           !groups.isEmpty, !(groups.count == 1 && groups[0].headerless && groups[0].sessions.isEmpty) {
            AgentSectionHeader(title: prefs.grouping == .none ? "Recent" : prefs.grouping == .account ? "Accounts" : "Projects") {
                // Glass (mockup `.sh .acts`): 10pt dim glyphs, 6pt apart, no button bezel padding.
                HStack(spacing: glass ? 6 : 8) {
                ForEach(headerActions) { action in
                    Button { run(action) } label: {
                        Image(systemName: action.symbol(showArchived: showArchived))
                            .font(glass ? .sy(size: 10) : nil)
                    }
                    .modifier(HeaderGlyphStyle(glass: glass))
                    .foregroundStyle(glass ? Color.syDim : Color.syMuted)
                    .help(action.title(showArchived: showArchived))
                    .accessibilityLabel(action.title(showArchived: showArchived))
                    .contextMenu {
                        Button("Remove from Header") { toggleHeaderAction(action) }
                    }
                }
                Menu {
                    groupMenu
                    if prefs.grouping == .folder {
                        Button("Sort A to Z") { withAnimation(Motion.smooth) { prefs.sortAlphabetically(accountScoped) } }
                    }
                    Divider()
                    Button(showArchived ? "Hide archived sessions" : "Show archived sessions") { withAnimation(Motion.smooth) { showArchived.toggle() } }
                    Divider()
                    Menu("Show in Header") {
                        ForEach(AgentHeaderAction.allCases) { action in
                            Toggle(action.menuTitle, isOn: Binding(get: { pinnedHeaderActions.contains(action) }, set: { _ in toggleHeaderAction(action) }))
                        }
                    }
                } label: {
                    Image(systemName: "line.3.horizontal.decrease")
                        .font(glass ? .sy(size: 10) : nil)
                        .foregroundStyle(glass ? Color.syDim : Color.syMuted)
                }
                .modifier(HeaderMenuPlain(glass: glass))
                .menuIndicator(.hidden)
                .fixedSize()
                .foregroundStyle(glass ? Color.syDim : Color.syMuted)
                .agentGlassTint(glass, Color.syDim)
                .help("Group, sort and filter")
                .accessibilityLabel("Group, sort and filter")
                }
            }
        }
    }

    @ViewBuilder
    private var historyContent: some View {
        let pinnedSessions = pinnedSessions
        if !pinnedSessions.isEmpty {
            AgentSectionHeader(title: "Pinned")
            ForEach(pinnedSessions) { s in
                sessionRow(s)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        if ws.accountFilter != nil, ClaudeProfiles.shared.hasSeveral, query.isEmpty, accountScoped.isEmpty, !ws.loadingProjects {
            AgentAccountEmpty(profile: pickerProfile) { pickerFor = pickerProfile }
                .padding(.horizontal, 8)
                .padding(.top, 6)
        }
        let groups = groups
        ForEach(groups) { group in
            let open = isOpen(group)
            VStack(alignment: .leading, spacing: 0) {
                if let project = group.project {
                    ProjectHeader(project: project, expanded: open, glass: glass) {
                        toggle(group)
                    } onNew: {
                        ws.newSession(folder: project.path, profileID: ws.accountFilter)
                    }
                    .padding(.horizontal, 4)
                    .contextMenu { projectMenu(project) }
                    .draggable(project.id)
                    .dropDestination(for: String.self) { items, _ in
                        guard let id = items.first, id != project.id else { return false }
                        withAnimation(Motion.smooth) { prefs.place(id, before: project.id, in: accountScoped) }
                        return true
                    } isTargeted: { on in
                        if on { dropTarget = project.id } else if dropTarget == project.id { dropTarget = nil }
                    }
                    .overlay(alignment: .top) {
                        if dropTarget == project.id {
                            Capsule().fill(Color.syAgentAccent).frame(height: 2).padding(.horizontal, 10)
                        }
                    }
                } else if let profile = group.profile {
                    AgentAccountGroupHeader(profile: profile, count: group.count, expanded: open) { toggle(group) } onNew: { pickerFor = profile }
                        .padding(.horizontal, 4)
                        .contextMenu { groupMenu }
                }
                Collapsible(open: open) {
                    groupRows(group)
                        .padding(.bottom, glass ? 0 : 4)
                }
                if !open {
                    let active = activeSessions(group)
                    ForEach(active) { s in
                        sessionRow(s, branch: s.id == active.last?.id ? .end : .through)
                            .transition(.opacity)
                    }
                }
            }
        }
        if ws.projects.isEmpty, !ws.loadingProjects {
            Text("No sessions yet. Press ⌘N to start one in a project.").font(.syBody).foregroundStyle(Color.syMuted).padding(12)
        } else {
            Button(showArchived ? "Hide archived sessions" : "Show archived sessions") { withAnimation(Motion.smooth) { showArchived.toggle() } }
                .buttonStyle(.link)
                .font(.syCaption)
                .padding(.horizontal, 8)
                .padding(.vertical, 12)
        }
    }

    /// The group's sessions, hanging off its header on a tree line that ends at the last one.
    private func groupRows(_ group: SidebarGroup) -> some View {
        let nodes = nodes(group)
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(nodes) { node in
                let lastNode = node.id == nodes.last?.id
                sessionRow(node.session, children: node.children.count, branch: group.headerless ? .none : lastNode ? .end : .through)
                if !node.children.isEmpty {
                    Collapsible(open: !collapsedParents.contains(node.id)) {
                        childRows(node, branch: group.headerless ? .none : lastNode ? .blank : .through)
                    }
                }
            }
        }
    }

    private func childRows(_ node: SessionTree.Node, branch: SessionGroupBranch.Kind) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(node.children) { child in
                sessionRow(child, depth: 1, last: child.id == node.children.last?.id, branch: branch)
            }
        }
    }

    /// Selecting a session shows it in the list: the list switches to the session's
    /// account when it is filtered to another one, then scrolls to its row.
    private struct OpenTabsMemory: View {
        let ws: ClaudeWorkspace
        @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

        var body: some View {
            let glass = GlassChrome.isActive(reduceTransparency: reduceTransparency)
            if ws.totalMemory > 0 {
                Text(ProcessMemory.format(ws.totalMemory))
                    .font(glass ? .sy(size: 12).monospacedDigit() : .syCaption2.monospacedDigit())
                    .foregroundStyle(Color.syDim)
                    .help("Memory used by running agent sessions")
            }
            if ws.awakeCount > 0 {
                Button { ws.sleepAll() } label: { Image(systemName: "moon.zzz") }
                    .buttonStyle(.borderless)
                    .font(glass ? .sy(size: 11) : .syCaption)
                    .foregroundStyle(glass ? Color.syDim : Color.syMuted)
                    .help("Sleep all idle sessions and free memory")
                    .accessibilityLabel("Sleep all idle sessions")
            }
        }
    }

    private func reveal(_ tab: ClaudeTab) {
        guard !tab.sessionId.isEmpty else { return }
        let owner = tab.profile?.id ?? ws.sessionsByID[tab.sessionId]?.profileID ?? ClaudeProfiles.defaultID
        if let filter = ws.accountFilter, filter != owner, ClaudeProfiles.shared.hasSeveral,
           ClaudeProfiles.shared.visible.contains(where: { $0.id == owner }) {
            withAnimation(Motion.smooth) {
                app.switchClaudeProfile(to: owner)
                ws.accountFilter = owner
            }
        }
        let target = tab.sessionId
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            scrollProxy.scrollTo(target)
        }
    }

    /// Sessions open in a tab stay listed even when their group is collapsed.
    private func activeSessions(_ group: SidebarGroup) -> [ClaudeSessionInfo] {
        group.sessions.filter { ws.tab(forSession: $0.id) != nil }
    }

    private func toggle(_ group: SidebarGroup) {
        withAnimation(Motion.smooth) {
            if expanded.contains(group.id) { expanded.remove(group.id) } else { expanded.insert(group.id) }
        }
    }

    private var pinnedHeaderActions: [AgentHeaderAction] {
        headerActionsRaw.split(separator: ",").compactMap { AgentHeaderAction(rawValue: String($0)) }
    }

    /// Header buttons the user pinned from the filter menu, minus ones that do nothing in the current grouping.
    private var headerActions: [AgentHeaderAction] {
        pinnedHeaderActions.filter { $0 != .sort || prefs.grouping == .folder }
    }

    private func toggleHeaderAction(_ action: AgentHeaderAction) {
        var list = pinnedHeaderActions
        if let i = list.firstIndex(of: action) { list.remove(at: i) } else { list.append(action) }
        headerActionsRaw = list.map(\.rawValue).joined(separator: ",")
    }

    private func run(_ action: AgentHeaderAction) {
        withAnimation(Motion.smooth) {
            switch action {
            case .collapseAll: expanded = []
            case .expandAll: expanded = Set(groups.map(\.id))
            case .sort: prefs.sortAlphabetically(accountScoped)
            case .archived: showArchived.toggle()
            }
        }
    }

    @ViewBuilder
    private var groupMenu: some View {
        Picker("Group by", selection: Binding(get: { prefs.grouping }, set: { g in withAnimation(Motion.smooth) { prefs.grouping = g } })) {
            ForEach(AgentGrouping.allCases) { Text($0.title).tag($0) }
        }
        .pickerStyle(.menu)
        Button("Collapse All") { withAnimation(Motion.smooth) { expanded = [] } }
        Button("Expand All") { withAnimation(Motion.smooth) { expanded = Set(groups.map(\.id)) } }
    }

    @ViewBuilder
    private func projectMenu(_ project: ClaudeProject) -> some View {
        Button("New Session") { ws.newSession(folder: project.path, profileID: ws.accountFilter) }
            .disabled(!project.exists)
        Button("Save as Environment…") { envDraft = AgentEnvironmentDraft(name: project.name, folders: [project.path]) }
            .disabled(!project.exists)
        Button("Change name in PullYard…") {
            if let name = AgentRename.ask(title: "Rename project", info: "The new name is only shown in PullYard. The folder “\(project.name)” is not renamed.", current: prefs.projectName(project.path) ?? project.name) {
                prefs.renameProject(project.path, to: name)
            }
        }
        if prefs.projectName(project.path) != nil {
            Button("Restore original name") { prefs.renameProject(project.path, to: nil) }
        }
        if ClaudeProfiles.shared.hasSeveral {
            Menu("New Session as") {
                ForEach(ClaudeProfiles.shared.visible) { p in
                    Button(p.label) { ws.newSession(folder: project.path, profileID: p.id) }
                }
            }
            .disabled(!project.exists)
            Menu("Move to Account") {
                ForEach(ClaudeProfiles.shared.visible) { p in
                    let movable = ws.sessionsToMove(project, to: p).count
                    Button(movable == 0 ? p.label : "\(p.label) (\(movable))") { ws.moveProject(project, to: p) }
                        .disabled(movable == 0)
                }
            }
        }
        Divider()
        let order = prefs.ordered(accountScoped).map(\.id)
        Button("Move Up") { withAnimation(Motion.smooth) { prefs.move(project.id, by: -1, in: accountScoped) } }
            .disabled(order.first == project.id)
        Button("Move Down") { withAnimation(Motion.smooth) { prefs.move(project.id, by: 1, in: accountScoped) } }
            .disabled(order.last == project.id)
        Button("Sort A to Z") { withAnimation(Motion.smooth) { prefs.sortAlphabetically(accountScoped) } }
        Divider()
        groupMenu
        Divider()
        Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: project.path)]) }
            .disabled(!project.exists)
        Button("Copy Path") { copyToPasteboard(project.path) }
        Divider()
        let live = project.sessions.filter { !prefs.isArchived($0) }
        Button("Hide All from List (\(live.count))") {
            withAnimation(Motion.smooth) { for s in live { prefs.setArchived(s.id, true) } }
        }
        .disabled(live.isEmpty)
        Button("Delete All Sessions (\(project.sessions.count))", role: .destructive) { ws.trashAll(project.sessions, in: project.name) }
    }

    private func sessionRow(_ s: ClaudeSessionInfo, children: Int = 0, depth: Int = 0, last: Bool = false, branch: SessionGroupBranch.Kind = .none) -> some View {
        SessionRow(
            session: prefs.titles[s.id] == nil ? s : s.retitled(prefs.title(s)),
            open: ws.tab(forSession: s.id) != nil,
            indicator: ws.indicator(for: s),
            checkout: ws.tab(forSession: s.id)?.git.path,
            childCount: children,
            collapsed: collapsedParents.contains(s.id),
            depth: depth,
            last: last,
            showAccount: prefs.grouping != .account && ws.accountFilter == nil && ClaudeProfiles.shared.hasSeveral,
            glass: glass,
            onToggle: {
                withAnimation(Motion.smooth) {
                    if collapsedParents.contains(s.id) { collapsedParents.remove(s.id) } else { collapsedParents.insert(s.id) }
                }
            }
        )
        .padding(.leading, branch.indent(glass: glass))
        .modifier(AgentRowChrome(
            glass: glass, glassRadius: 9,
            selected: ws.selectedTab.map { !$0.sessionId.isEmpty && $0.sessionId == s.id } ?? false,
            focused: listFocused && cursor == s.id
        ))
        .modifier(SessionGroupBranch(kind: branch))
        .rowAppear(s.id, ws.sessionRows)
        .id(s.id)
        .pyScrollID(s.id)
        // One single-tap gesture only, so the click acts immediately (a count-2 gesture makes
        // SwiftUI wait out the double-click interval first). The second click of a
        // double-click arrives with clickCount 2 and also wakes the session.
        .onTapGesture {
            cursor = s.id
            listFocused = true
            let tab = ws.resume(s)
            if (NSApp.currentEvent?.clickCount ?? 1) >= 2 {
                if let chat = tab.chat {
                    chat.wake()
                } else if !tab.running {
                    ws.restart(tab)
                }
            }
        }
        .contextMenu { sessionMenu(s, children: children) }
    }

    @ViewBuilder
    private func sessionMenu(_ s: ClaudeSessionInfo, children: Int) -> some View {
        Menu("Open in") {
            Button("Chat") { ws.resume(s, kind: .chat) }
            Button("Terminal Tab") { ws.resume(s, kind: .terminal) }
            Button("Terminal App") {
                try? ClaudeLauncher.launch(prompt: "", folder: s.cwd, target: .terminal, mode: .standard, sessionName: prefs.title(s), resumeId: s.id, configDir: ClaudeProfiles.shared.profile(id: s.profileID)?.configDir)
            }
            if let local = s.desktopId, DesktopSessionIndex.isInstalled {
                Button("Claude Desktop") { DesktopSessionIndex.open(localID: local) }
            }
            Divider()
            Button("Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: s.cwd)]) }
        }
        Divider()
        Button(prefs.isPinned(s.id) ? "Unpin" : "Pin") { withAnimation(Motion.smooth) { prefs.togglePin(s.id) } }
            .keyboardShortcut("p", modifiers: [])
        Button(isUnread(s) ? "Mark as read" : "Mark as unread") { toggleUnread(s) }
            .keyboardShortcut("u", modifiers: [])
        Button("Rename") { rename(s) }
            .keyboardShortcut("r", modifiers: [])
        Button("Fork") { ws.resume(s, fork: true) }
            .keyboardShortcut("f", modifiers: [])
        if children > 0 {
            Button(collapsedParents.contains(s.id) ? "Show nested sessions" : "Hide nested sessions") {
                withAnimation(Motion.smooth) {
                    if collapsedParents.contains(s.id) { collapsedParents.remove(s.id) } else { collapsedParents.insert(s.id) }
                }
            }
        }
        if s.parentId != nil {
            Divider()
            Button(prefs.isDetached(s.id) ? "Nest Under Parent" : "Detach to Top Level") {
                withAnimation(Motion.smooth) { prefs.setDetached(s.id, !prefs.isDetached(s.id)) }
            }
        }
        Divider()
        Button("Copy Session ID") { copyToPasteboard(s.id) }
        Button("Copy Resume Command") { copyToPasteboard("cd \(ClaudeLauncher.shellQuote(s.cwd)) && claude --resume \(s.id)") }
        Button("Reveal Transcript in Finder") { NSWorkspace.shared.activateFileViewerSelecting([s.file]) }
        if let pr = s.prURL { Button("Open Pull Request") { if let r = GitHubURL.parse(pr) { app.section = .prs(.mine); app.open(r) } } }
        Divider()
        if prefs.isArchived(s) { Button("Show in List Again") { withAnimation(Motion.smooth) { prefs.setArchived(s.id, false) } } }
        AgentArchiveButton(session: s, ws: ws)
            .keyboardShortcut("a", modifiers: [])
        Button("Delete", role: .destructive) { ws.trash(s) }
            .keyboardShortcut("d", modifiers: [])
    }

    private func isUnread(_ s: ClaudeSessionInfo) -> Bool {
        ws.indicator(for: s) == .done
    }

    private func toggleUnread(_ s: ClaudeSessionInfo) {
        if isUnread(s) {
            SessionSeen.shared.mark(s.id)
            ws.tab(forSession: s.id)?.unread = false
        } else if let tab = ws.tab(forSession: s.id) {
            ws.markUnread(tab)
        } else {
            SessionSeen.shared.markUnread(s.id)
        }
    }

    private func rename(_ s: ClaudeSessionInfo) {
        guard let name = AgentRename.ask(title: "Rename session", info: "The new name is only shown in PullYard.", current: prefs.title(s)) else { return }
        if let tab = ws.tab(forSession: s.id) { ws.rename(tab, to: name) } else { prefs.rename(s.id, to: name) }
    }
}

struct AgentEnvironmentDraft: Identifiable {
    let id = UUID()
    var editing: AgentEnvironment?
    var name = ""
    var folders: [String] = []
}

struct AgentTabMenu: View {
    let tab: ClaudeTab
    let ws: ClaudeWorkspace

    var body: some View {
        let prefs = AgentSessionPrefs.shared
        Button(prefs.isPinned(tab.sessionId) ? "Unpin" : "Pin") { withAnimation(Motion.smooth) { prefs.togglePin(tab.sessionId) } }
            .disabled(tab.sessionId.isEmpty)
        Button("Rename") { AgentTabMenu.rename(tab, ws: ws) }
        Button("Mark as Unread") { ws.markUnread(tab) }
            .disabled(tab.sessionId.isEmpty)
        if let s = ws.sessionsByID[tab.sessionId] {
            Button("Fork") { ws.resume(s, fork: true) }
        }
        Divider()
        if tab.running {
            Button("Free Memory (Sleep)") { tab.sleepNow() }
                .disabled(tab.state == .working || tab.state == .waiting)
        } else {
            Button("Wake Up") { ws.restart(tab) }
        }
        Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: tab.folder)]) }
        Button("Copy Session ID") { copyToPasteboard(tab.sessionId) }
            .disabled(tab.sessionId.isEmpty)
        Divider()
        Button("Close") { ws.requestClose(tab) }
        Button("Close Other Tabs") {
            for other in ws.tabs where other.id != tab.id && other.pipeline == nil && !AgentSessionPrefs.shared.isPinned(other.sessionId) { ws.requestClose(other) }
        }
        .disabled(ws.tabs.count < 2)
        Divider()
        AgentArchiveButton(session: ws.sessionsByID[tab.sessionId], ws: ws)
    }

    static func rename(_ tab: ClaudeTab, ws: ClaudeWorkspace) {
        guard let name = AgentRename.ask(title: "Rename session", info: "The new name is only shown in PullYard.", current: tab.title) else { return }
        ws.rename(tab, to: name)
    }
}

struct AgentAccountGroupHeader: View {
    let profile: ClaudeProfile
    let count: Int
    let expanded: Bool
    let onToggle: () -> Void
    let onNew: () -> Void
    @State private var hover = false

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "chevron.right")
                .font(.syCaption2.weight(.semibold))
                .foregroundStyle(Color.syDim)
                .rotationEffect(.degrees(expanded ? 90 : 0))
                .frame(width: 10)
            ProfileBadge(profile: profile, size: 18)
            Text(profile.label).font(.syBody.weight(.semibold)).foregroundStyle(Color.syText).lineLimit(1)
            Text(verbatim: "\(count)").font(.syCaption2.monospacedDigit()).foregroundStyle(Color.syDim)
            Spacer(minLength: 4)
            Button(action: onNew) {
                Image(systemName: "plus")
                    .font(.syCaption.weight(.semibold))
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .foregroundStyle(Color.syMuted)
            .opacity(hover ? 1 : 0)
            .help("New session as \(profile.label)")
            .accessibilityLabel("New session as \(profile.label)")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .frame(minHeight: 28)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(hover ? Color.syText.opacity(0.05) : Color.clear))
        .contentShape(Rectangle())
        .onTapGesture(perform: onToggle)
        .onScrollSafeHover { h in withAnimation(.easeOut(duration: Motion.Dur.micro)) { hover = h } }
        .help(profile.email ?? profile.label)
        .padding(.top, 4)
    }
}

struct AgentAccountEmpty: View {
    let profile: ClaudeProfile
    let onOpen: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                ProfileBadge(profile: profile, size: 24)
                Text("No sessions as \(profile.label) yet").font(.syCallout.weight(.semibold)).foregroundStyle(Color.syText)
            }
            Text("Pick a project to start the first session with this account.")
                .font(.syCaption)
                .foregroundStyle(Color.syMuted)
                .fixedSize(horizontal: false, vertical: true)
            Button(action: onOpen) { Label("Open project…", systemImage: "folder.badge.plus") }
                .buttonStyle(.borderedProminent)
                .tint(.syAgentFill)
                .controlSize(.small)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .card(radius: 10)
        .contentShape(Rectangle())
        .onTapGesture(count: 2, perform: onOpen)
    }
}

struct AgentProjectPicker: View {
    private let initialProfile: ClaudeProfile
    @State private var profileID: String
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var selection: String?
    @State private var envDraft: AgentEnvironmentDraft?
    @FocusState private var searchFocused: Bool

    init(profile: ClaudeProfile) {
        initialProfile = profile
        _profileID = State(initialValue: profile.id)
    }

    /// The account the new session starts as. Starts at the one the sheet was
    /// opened for and can be changed from the header before opening.
    private var profile: ClaudeProfile {
        ClaudeProfiles.shared.profile(id: profileID) ?? initialProfile
    }

    @ViewBuilder
    private var accountLine: some View {
        let text = Text("New session as \(profile.label)" + (profile.email.map { " · \($0)" } ?? ""))
            .font(.syCaption)
            .lineLimit(1)
        let others = ClaudeProfiles.shared.visible
        if others.count > 1 {
            Menu {
                Picker("Account", selection: $profileID) {
                    ForEach(others) { p in
                        Text(p.label + (p.email.map { " — \($0)" } ?? "")).tag(p.id)
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            } label: {
                HStack(spacing: 4) {
                    text
                    Image(systemName: "chevron.up.chevron.down").font(.syCaption2.weight(.semibold))
                }
                .foregroundStyle(Color.syMuted)
                .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Choose which Claude account this session uses")
        } else {
            text.foregroundStyle(Color.syMuted)
        }
    }

    private var environments: [AgentEnvironment] {
        let all = AgentEnvironments.shared.items
        guard !query.isEmpty else { return all }
        return all.filter { $0.name.localizedCaseInsensitiveContains(query) }
    }

    private var projects: [ClaudeProject] {
        let all = app.claude.projects.filter(\.exists)
        guard !query.isEmpty else { return all }
        return all.filter { $0.name.localizedCaseInsensitiveContains(query) || $0.path.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                ProfileBadge(profile: profile, size: 28)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Open a project").font(.syHeadline).foregroundStyle(Color.syText)
                    accountLine
                }
            }
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(Color.syDim)
                TextField("Search projects", text: $query)
                    .textFieldStyle(.plain)
                    .focused($searchFocused)
                    .onSubmit { if let first = projects.first { open(first.path) } }
            }
            .font(.syBody)
            .glassSwitch { base in
                base.padding(.horizontal, 14)
                    .frame(height: 34)
                    .glassPillStyle()
            } plain: { base in
                base.padding(.horizontal, 10)
                    .frame(height: 34)
                    .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.sySunken))
                    .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(searchFocused ? Color.syLineStrong : Color.syLine))
            }
            PYScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    if !environments.isEmpty {
                        sectionTitle("Environments")
                        ForEach(environments) { env in
                            environmentRow(env)
                        }
                        sectionTitle("Projects")
                    }
                    ForEach(projects) { p in
                        row(p)
                    }
                    if projects.isEmpty {
                        Text(query.isEmpty ? "No projects yet. Choose a folder below." : "No projects match “\(query)”.")
                            .font(.syCallout)
                            .foregroundStyle(Color.syMuted)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 24)
                    }
                }
                .padding(4)
            }
            .frame(height: 300)
            .glassSwitch { $0.glassCardStyle(radius: 14) } plain: { $0.card(radius: 10, fill: .sySunken) }
            HStack {
                Group {
                    Button { chooseFolder() } label: { Label("Choose folder…", systemImage: "folder") }
                    Button { envDraft = AgentEnvironmentDraft() } label: { Label("New environment…", systemImage: "square.stack.3d.up") }
                }
                .tint(Color.syText)
                Spacer()
                Button("Cancel") { dismiss() }
                    .tint(Color.syText)
                    .keyboardShortcut(.cancelAction)
                Button("Open") {
                    guard let selection else { return }
                    if selection.hasPrefix("env:"), let env = AgentEnvironments.shared.environment(id: String(selection.dropFirst(4))) { start(env) } else { open(selection) }
                }
                    .glassSheetPrimary(tint: .syCoralFill, plainTint: .syAgentFill)
                    .keyboardShortcut(.defaultAction)
                    .disabled(selection == nil)
            }
            .glassSheetPills()
        }
        .padding(20)
        .frame(width: 560)
        .glassSheetBackground()
        .tint(Color.syAgentAccent)
        .onAppear { searchFocused = true }
        .sheet(item: $envDraft) { d in AgentEnvironmentSheet(editing: d.editing, draftName: d.name, draftFolders: d.folders) }
    }

    private func sectionTitle(_ text: String) -> some View {
        GlassSheetHeader(title: text)
            .padding(.horizontal, 8)
            .padding(.top, 6)
            .padding(.bottom, 2)
    }

    private func environmentRow(_ env: AgentEnvironment) -> some View {
        let key = "env:" + env.id
        let selected = selection == key
        return HStack(spacing: 10) {
            Image(systemName: env.icon)
                .font(.syIcon(11))
                .foregroundStyle(Color.syAgentAccent)
                .frame(width: 26, height: 26)
                .background(RoundedRectangle(cornerRadius: 7).fill(Color.syAgentAccent.opacity(0.12)))
            VStack(alignment: .leading, spacing: 1) {
                Text(env.name).font(.syCallout.weight(.semibold)).foregroundStyle(Color.syText).lineLimit(1)
                Text(environmentDetail(env)).font(.syCaption).foregroundStyle(Color.syMuted).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 6)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .modifier(GlassSheetRow(selected: selected))
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { start(env) }
        .simultaneousGesture(TapGesture().onEnded { selection = key })
        .contextMenu {
            Button("Start Session") { start(env) }
            Button("Edit…") { envDraft = AgentEnvironmentDraft(editing: env) }
            Divider()
            Button("Delete", role: .destructive) { AgentEnvironments.shared.remove(env.id) }
        }
    }

    private func environmentDetail(_ env: AgentEnvironment) -> String {
        var parts: [String] = []
        if let first = env.startFolder { parts.append((first as NSString).lastPathComponent) }
        if env.folders.count > 1 { parts.append("+\(env.folders.count - 1) folders") }
        if !env.variableNames.isEmpty { parts.append("\(env.variableNames.count) variables") }
        return parts.isEmpty ? "Choose a folder when starting" : parts.joined(separator: " · ")
    }

    private func start(_ env: AgentEnvironment) {
        dismiss()
        DispatchQueue.main.async { app.claude.newSession(in: env, profileID: profile.id) }
    }

    private func row(_ p: ClaudeProject) -> some View {
        let selected = selection == p.path
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                Text(p.name).font(.syCallout.weight(.semibold)).foregroundStyle(Color.syText).lineLimit(1)
                Text(p.path.replacingOccurrences(of: FileManager.default.homeDirectoryForCurrentUser.path, with: "~"))
                    .font(.syCaption)
                    .foregroundStyle(Color.syMuted)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 6)
            Text(Fmt.rel(p.lastActivity)).font(.syCaption).foregroundStyle(Color.syDim)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .modifier(GlassSheetRow(selected: selected))
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { open(p.path) }
        .simultaneousGesture(TapGesture().onEnded { selection = p.path })
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Open"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        open(url.path)
    }

    private func open(_ path: String) {
        app.claude.newSession(folder: path, profileID: profile.id)
        dismiss()
    }
}

struct ProjectHeader: View {
    let project: ClaudeProject
    let expanded: Bool
    var glass = false
    let onToggle: () -> Void
    let onNew: () -> Void
    @State private var hover = false

    private var alias: String? { AgentSessionPrefs.shared.projectName(project.path) }

    var body: some View {
        if glass { glassBody } else { plainBody }
    }

    /// Mockup `.proj`: 30 tall, padding 0 10, gap 8; light dim chevron, 7×7 dot (repo colour
    /// in Fleet, dim otherwise), 13pt semibold muted name (repo colour in Fleet), 12pt dim count.
    private var glassBody: some View {
        let fleet = Theme.isFleet
        let tint = fleet ? RepoHue.color(for: project.name) : Color.syDim
        return HStack(spacing: 8) {
            Image(systemName: "chevron.right")
                .font(.sy(size: 10, weight: .light))
                .foregroundStyle(Color.syDim)
                .rotationEffect(.degrees(expanded ? 90 : 0))
                .frame(width: 7)
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(tint)
                .frame(width: 7, height: 7)
            Text(alias ?? project.name)
                .font(.sy(size: 13, weight: .semibold))
                .foregroundStyle(!project.exists ? Color.syDim : fleet ? tint : Color.syMuted)
                .lineLimit(1)
            if alias != nil {
                Text(verbatim: "(\(project.name))")
                    .font(.sy(size: 12))
                    .foregroundStyle(Color.syDim)
                    .lineLimit(1)
                    .layoutPriority(-1)
            }
            Text(verbatim: "\(project.sessions.count)")
                .font(.sy(size: 12).monospacedDigit())
                .foregroundStyle(Color.syDim)
            Spacer(minLength: 4)
            newButton
        }
        .padding(.horizontal, 10)
        .frame(height: 30)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(hover ? Color.syText.opacity(0.06) : Color.clear))
        .modifier(headerBehaviour)
    }

    private var newButton: some View {
        Button(action: onNew) {
            Image(systemName: "plus")
                .font(.syCaption.weight(.semibold))
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .foregroundStyle(Color.syMuted)
        .opacity(hover ? 1 : 0)
        .help("New session in \(project.name)")
        .accessibilityLabel("New session in \(project.name)")
        .disabled(!project.exists)
    }

    private var headerBehaviour: ProjectHeaderBehaviour {
        ProjectHeaderBehaviour(
            hover: $hover, onToggle: onToggle,
            help: project.path.replacingOccurrences(of: FileManager.default.homeDirectoryForCurrentUser.path, with: "~"),
            label: "\(alias ?? project.name), \(project.sessions.count) sessions, \(expanded ? "expanded" : "collapsed")"
        )
    }

    private var plainBody: some View {
        HStack(spacing: 7) {
            Image(systemName: "chevron.right")
                .font(.syCaption2.weight(.semibold))
                .foregroundStyle(Color.syDim)
                .rotationEffect(.degrees(expanded ? 90 : 0))
                .frame(width: 10)
            if Theme.isFleet { RepoSwatch(repo: project.name) }
            Text(alias ?? project.name)
                .font(.sySubheadline.weight(.semibold))
                .foregroundStyle(!project.exists ? Color.syDim : Theme.isFleet ? RepoHue.color(for: project.name) : Color.syMuted)
                .lineLimit(1)
            if alias != nil {
                Text(verbatim: "(\(project.name))")
                    .font(.syCaption)
                    .foregroundStyle(Color.syDim)
                    .lineLimit(1)
                    .layoutPriority(-1)
            }
            Text(verbatim: "\(project.sessions.count)")
                .font(.syCaption2.monospacedDigit())
                .foregroundStyle(Color.syDim)
            Spacer(minLength: 4)
            newButton
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .frame(minHeight: 28)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(hover ? Color.syText.opacity(0.05) : Color.clear))
        .modifier(headerBehaviour)
        .padding(.top, 4)
    }
}

private struct ProjectHeaderBehaviour: ViewModifier {
    @Binding var hover: Bool
    let onToggle: () -> Void
    let help: String
    let label: String

    func body(content: Content) -> some View {
        content
            .contentShape(Rectangle())
            .onTapGesture(perform: onToggle)
            .onScrollSafeHover { h in withAnimation(.easeOut(duration: Motion.Dur.micro)) { hover = h } }
            .help(help)
            .textCase(nil)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(label)
    }
}

enum SessionTree {
    struct Node: Identifiable {
        let session: ClaudeSessionInfo
        let children: [ClaudeSessionInfo]
        var id: String { session.id }
    }

    static func build(_ sessions: [ClaudeSessionInfo], detached: Set<String> = []) -> [Node] {
        let ids = Set(sessions.map(\.id))
        var children: [String: [ClaudeSessionInfo]] = [:]
        var roots: [ClaudeSessionInfo] = []
        for s in sessions {
            if let p = s.parentId, p != s.id, ids.contains(p), !detached.contains(s.id) { children[p, default: []].append(s) } else { roots.append(s) }
        }
        return roots
            .map { Node(session: $0, children: (children[$0.id] ?? []).sorted { $0.modified > $1.modified }) }
            .sorted { ($0.children.first?.modified ?? $0.session.modified).max($0.session.modified) > ($1.children.first?.modified ?? $1.session.modified).max($1.session.modified) }
    }
}

private extension Date {
    func max(_ other: Date) -> Date { self > other ? self : other }
}

struct SessionTreeGuide: View {
    let last: Bool

    var body: some View {
        GeometryReader { g in
            Path { p in
                let x: CGFloat = 0.5
                let mid = g.size.height / 2
                p.move(to: CGPoint(x: x, y: 0))
                if last {
                    p.addLine(to: CGPoint(x: x, y: mid - 6))
                    p.addQuadCurve(to: CGPoint(x: x + 8, y: mid), control: CGPoint(x: x, y: mid))
                } else {
                    p.addLine(to: CGPoint(x: x, y: g.size.height))
                }
            }
            .stroke(Color.syLineStrong, lineWidth: 1)
        }
        .frame(width: 10)
    }
}

/// Ties a session row to the project (or account) header above it: a line that drops from the
/// header's chevron, runs past every session and curves into the last one.
struct SessionGroupBranch: ViewModifier {
    enum Kind {
        /// Not under a header: no line, no indent.
        case none
        case through, end
        /// Below the group's last session (its nested rows): indented, the line has already ended.
        case blank

        /// Glass: titles line up with the project's name.
        func indent(glass: Bool) -> CGFloat {
            self == .none ? 0 : glass ? 16 : 20
        }
    }

    let kind: Kind

    func body(content: Content) -> some View {
        content.overlay(alignment: .leading) {
            if kind == .through || kind == .end {
                SessionTreeGuide(last: kind == .end)
                    .padding(.leading, 17)
                    .allowsHitTesting(false)
            }
        }
    }
}

struct SessionRow: View {
    let session: ClaudeSessionInfo
    let open: Bool
    var indicator: SessionIndicator = .none
    /// The checkout the header of an open session shows.
    var checkout: String?
    var childCount = 0
    var collapsed = false
    var depth = 0
    var last = false
    var showAccount = false
    /// Mockup `.srow` metrics: 31 tall, text 24pt in (42 for nested rows), 11.5pt age and PR.
    var glass = false
    var onToggle: () -> Void = {}
    @Environment(AppModel.self) private var app
    @State private var expired = false

    var body: some View {
        if glass {
            // The state dot lives in the 24pt leading gutter so titles line up with or without one.
            HStack(spacing: 0) {
                if depth > 0 {
                    SessionTreeGuide(last: last).padding(.leading, 20)
                }
                dot
                    .frame(width: depth > 0 ? 16 : 14)
                    .padding(.leading, depth > 0 ? 0 : 6)
                    .padding(.trailing, depth > 0 ? 0 : 4)
                columns
            }
            .padding(.trailing, 10)
            .frame(height: 31)
            .help(details)
        } else {
            HStack(spacing: 8) {
                if depth > 0 {
                    SessionTreeGuide(last: last).padding(.leading, 6)
                }
                dot
                columns
            }
            .padding(.vertical, 5)
            .padding(.leading, 2)
            .frame(minHeight: 28)
            .help(details)
        }
    }

    private var state: SessionIndicator { expired ? SessionIndicator(closed: session) : indicator }

    private var marked: Bool { !SessionWorktrees.shared.names(session.id, shown: checkout).isEmpty }

    private var dot: some View {
            // The mark always keeps this place, and titles start on one line. The state of a marked row follows its title.
            SessionIndicatorDot(indicator: marked ? .none : state)
                .overlay { WorktreeMark(sessionID: session.id, shown: checkout).fixedSize().offset(x: glass ? -3 : 0) }
                .task(id: indicator == .working && !open) {
                    guard indicator == .working && !open else { return }
                    let left = 15 - Date().timeIntervalSince(session.modified)
                    if left > 0 { try? await Task.sleep(for: .seconds(left + 0.2)) }
                    expired = true
                }
    }

    private var columns: some View {
        HStack(spacing: 8) {
            Text(session.title)
                .font(glass ? .sy(size: 13) : .syBody)
                .fontWeight(open ? .medium : .regular)
                .foregroundStyle(depth > 0 ? Color.syMuted : Color.syText)
                .lineLimit(1)
                .workingWave(indicator == .working && !expired)
            if marked, state != .none { SessionIndicatorDot(indicator: state).padding(.leading, -2) }
            if childCount > 0 {
                Button(action: onToggle) {
                    HStack(spacing: 2) {
                        Image(systemName: "chevron.down")
                            .font(glass ? .sy(size: 9, weight: .regular) : .syCaption2.weight(.semibold))
                            .rotationEffect(.degrees(collapsed ? -90 : 0))
                        Text(verbatim: "\(childCount)").font(glass ? .sy(size: 11).monospacedDigit() : .syCaption2.monospacedDigit())
                    }
                    .foregroundStyle(Color.syDim)
                    .padding(.horizontal, 3)
                    .contentShape(Rectangle())
                }
                .buttonStyle(PYPress())
                .help(collapsed ? "Show nested sessions" : "Hide nested sessions")
                .accessibilityLabel(collapsed ? "Show nested sessions" : "Hide nested sessions")
            }
            Spacer(minLength: 6)
            if let n = session.prNumber {
                let state = PRStateCache.shared.state(for: session.prURL)
                Text(verbatim: "#\(n)")
                    .font(glass ? .sy(size: 11.5, design: .monospaced) : .syCaption2.monospaced())
                    .foregroundStyle(state?.color ?? Color.syDim)
                    .animation(Motion.settle, value: state?.title)
                    .accessibilityLabel(state.map { "Pull request \(n), \($0.title)" } ?? "Pull request \(n)")
                    .task(id: session.prURL) {
                        if let url = session.prURL { PRStateCache.shared.want(url, api: app.api) }
                    }
            }
            if showAccount, let profile = ClaudeProfiles.shared.profile(id: session.profileID) {
                Circle()
                    .fill(AgentAccountChip.color(for: profile.id))
                    .frame(width: 6, height: 6)
                    .help(profile.label)
                    .accessibilityLabel("Account \(profile.label)")
            }
            Text(Self.age(session.modified))
                .font(glass ? .sy(size: 11.5).monospacedDigit() : .syCaption2.monospacedDigit())
                .foregroundStyle(Color.syDim)
                .frame(minWidth: 22, alignment: .trailing)
        }
    }

    static func age(_ date: Date) -> String {
        let s = max(0, Int(Date().timeIntervalSince(date)))
        switch s {
        case ..<60: return "now"
        case ..<3600: return "\(s / 60)m"
        case ..<86_400: return "\(s / 3600)h"
        case ..<604_800: return "\(s / 86_400)d"
        default: return "\(s / 604_800)w"
        }
    }

    private var details: String {
        var parts = ["Updated " + Fmt.rel(session.modified)]
        if let b = session.branch { parts.append("Branch: " + b) }
        if let w = session.worktreeName { parts.append("Worktree: " + w) }
        if let n = session.prNumber {
            let state = PRStateCache.shared.state(for: session.prURL).map { " · \($0.title)" } ?? ""
            parts.append("PR #\(n)\(state)")
        }
        return parts.joined(separator: "\n")
    }
}

struct OpenTabRow: View {
    let tab: ClaudeTab
    let selected: Bool
    var pinned = false
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        if GlassChrome.isActive(reduceTransparency: reduceTransparency) { glassBody } else { plainBody }
    }

    /// Mockup `.open`: 33 tall, padding 0 10, gap 9; 6pt dot / 11pt spinner; 13pt semibold
    /// title; 11.5pt repo (repo colour in Fleet, muted otherwise) or live activity (dim).
    private var glassBody: some View {
        HStack(spacing: 9) {
            AgentTabGlyph(state: tab.state, unread: tab.unread)
                // The glyph draws in a 14pt box; lay it out at its visible size.
                .frame(width: tab.state == .working || tab.state == .waiting ? 11 : 6, height: 14)
            Text(tab.title)
                .font(.sy(size: 13, weight: .semibold))
                .foregroundStyle(Color.syText)
                .lineLimit(1)
                .workingWave(tab.state == .working)
            WorktreeMark(sessionID: tab.sessionId, shown: tab.git.path)
            Spacer(minLength: 6)
            if pinned {
                Image(systemName: "pin.fill").font(.sy(size: 10)).foregroundStyle(Color.syDim)
            }
            if let live = liveTool {
                DwellText(text: live)
                    .font(.sy(size: 11.5))
                    .foregroundStyle(Color.syDim)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 130, alignment: .trailing)
            } else {
                Text(tab.projectName)
                    .font(.sy(size: 11.5))
                    .foregroundStyle(Theme.isFleet ? RepoHue.color(for: tab.projectName) : Color.syMuted)
                    .lineLimit(1)
                    .frame(maxWidth: 110, alignment: .trailing)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 33)
        .hoverTip(activityTip)
    }

    private var plainBody: some View {
        HStack(spacing: 8) {
            AgentTabGlyph(state: tab.state, unread: tab.unread)
            Text(tab.title)
                .font(.syBody)
                .fontWeight(selected ? .semibold : .regular)
                .foregroundStyle(Color.syText)
                .lineLimit(1)
                .workingWave(tab.state == .working)
            WorktreeMark(sessionID: tab.sessionId, shown: tab.git.path)
            Spacer(minLength: 6)
            if pinned {
                Image(systemName: "pin.fill").font(.syCaption2).foregroundStyle(Color.syDim)
            }
            if let live = liveTool {
                DwellText(text: live)
                    .font(.syCaption)
                    .foregroundStyle(Color.syMuted)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 130, alignment: .trailing)
            } else {
                Text(tab.projectName)
                    .font(.syCaption)
                    .foregroundStyle(Theme.isFleet ? RepoHue.color(for: tab.projectName) : Color.syDim)
                    .lineLimit(1)
                    .frame(maxWidth: 110, alignment: .trailing)
            }
        }
        .padding(.vertical, 5)
        .padding(.leading, 2)
        .frame(minHeight: 28)
        .hoverTip(activityTip)
    }

    /// The session's state and what the agent is doing right now (or did last).
    private var liveTool: String? {
        guard tab.state == .working, let chat = tab.chat,
              let last = chat.items.last(where: { if case .tool = $0 { return true }; return false }),
              case .tool(let call) = last, call.status == .running else { return nil }
        let file = { (key: String) in ((call.input[key] as? String ?? "") as NSString).lastPathComponent }
        switch call.name {
        case "Read": return "Reading " + file("file_path")
        case "Edit", "MultiEdit", "Write": return "Editing " + file("file_path")
        case "NotebookEdit": return "Editing " + file("notebook_path")
        case "Grep", "Glob": return "Searching"
        case "WebFetch", "WebSearch": return "Browsing"
        case "Task", "Agent": return "Delegating"
        case "Bash": return (call.input["description"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Running a command"
        default: return ToolGrouping.title(call, folder: tab.folder)
        }
    }

    private var activityTip: String {
        var lines = [tab.title, tab.state.title]
        if let chat = tab.chat, let last = chat.items.last(where: { if case .tool = $0 { return true }; return false }),
           case .tool(let call) = last {
            let verb = call.status == .running ? "Now: " : "Last: "
            lines[1] += " · " + verb + ToolGrouping.title(call, folder: tab.folder)
        }
        return lines.joined(separator: "\n")
    }
}

struct SessionStateGlyph: View {
    let state: ClaudeTabState

    var body: some View {
        Group {
            switch state {
            case .working:
                if Theme.usesGlass { GlassSpinner().accessibilityLabel("Working") } else { PYLoader(size: 11, label: "Working") }
            case .waiting: Circle().fill(Color.syAmber).frame(width: 7, height: 7)
            case .active: Circle().fill(Color.syMuted).frame(width: 5, height: 5)
            case .sleeping, .stopped: Circle().strokeBorder(Color.syDim, lineWidth: 1).frame(width: 6, height: 6)
            }
        }
        .frame(width: 12, height: 12)
        .help(state.help)
        .accessibilityLabel(state.title)
    }
}

/// Inset, selection and hover of a sessions-column row. Glass off: today's 8pt padding,
/// flat selection and 7pt hover. Glass on (mockup `.open` / `.srow`): the row lays out its
/// own padding, sits 4pt in from the list edge (10 from the column edge) and selects with
/// the `--sel` pill and its top highlight.
struct AgentRowChrome: ViewModifier {
    let glass: Bool
    let glassRadius: CGFloat
    let selected: Bool
    let focused: Bool

    func body(content: Content) -> some View {
        if glass {
            content
                .modifier(HoverHighlight(radius: glassRadius))
                .background(AgentRowBackground(selected: selected, focused: focused, glassRadius: glassRadius))
                .padding(.horizontal, 4)
                .contentShape(Rectangle())
        } else {
            content
                .padding(.horizontal, 8)
                .background(AgentRowBackground(selected: selected, focused: focused))
                .modifier(HoverHighlight(radius: 7))
                .contentShape(Rectangle())
        }
    }
}

extension View {
    /// Tints a control only on glass chrome; glass off keeps the inherited accent.
    @ViewBuilder
    func agentGlassTint(_ glass: Bool, _ color: Color) -> some View {
        if glass { self.tint(color) } else { self }
    }
}

struct ClaudeRowHighlight: View {
    let selected: Bool
    var color: Color = .syText

    var body: some View {
        if selected {
            RoundedRectangle(cornerRadius: 6).fill(color.opacity(0.08)).padding(.horizontal, 4)
        } else {
            Color.clear
        }
    }
}

struct ClaudeHairline: View {
    /// Chrome hairlines (bars, inspector headers) vanish under Liquid Glass: the glass
    /// panel's own edge separates the chrome, a drawn line would only add noise.
    var chrome = false
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        if chrome, GlassChrome.isActive(reduceTransparency: reduceTransparency) {
            EmptyView()
        } else {
            Rectangle().fill(Color.syLine).frame(height: 1)
        }
    }
}

struct ClaudeBarBackground: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        if GlassChrome.isActive(reduceTransparency: reduceTransparency) {
            // The bars sit inside one floating glass panel (see ClaudeWorkspaceView).
            content
        } else if Theme.isBrand || scheme == .dark {
            content
                .background(Color.syBar)
                .overlay(alignment: .bottom) { ClaudeHairline() }
        } else {
            content.background(.bar)
        }
    }
}

/// `.surface(_:)` that steps aside under Liquid Glass, so a glass panel supplied by the
/// container (projects column, inspector) shows through instead of an opaque fill.
struct ClaudeGlassAwareSurface: ViewModifier {
    let surface: Surface
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        if GlassChrome.isActive(reduceTransparency: reduceTransparency) {
            content.scrollContentBackground(.hidden)
        } else {
            content.surface(surface)
        }
    }
}

extension View {
    func claudeSurface(_ s: Surface) -> some View { modifier(ClaudeGlassAwareSurface(surface: s)) }

    /// The agents content layer (chat/terminal column, empty and sign-in states). Glass off:
    /// today's flat `.panel` surface. Glass on: the shell gives this column no background, so
    /// it draws an opaque rounded `syPanel` card that the floating glass chrome sits over.
    @ViewBuilder
    func claudeContentLayer(glass: Bool) -> some View {
        if glass {
            self.scrollContentBackground(.hidden)
                .modifier(GlassChatContentLayer())
                // No clip: the chat web view has a transparent page, so its square corners show
                // nothing, and a rounded mask over a WKWebView costs a pass on every scroll frame.
        } else {
            self.surface(.panel)
        }
    }
}

struct CompactLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 3) {
            configuration.icon.imageScale(.small)
            configuration.title
        }
    }
}

struct ClaudeWorkspaceView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @AppStorage(InspectorTab.pipelineKey) private var pipelineTab: InspectorTab = .pipeline
    @AppStorage("agents.inspectorHidden") private var hiddenPanels = ""
    @AppStorage("agents.inspectorWidth") private var inspectorWidth: Double = 380
    @AppStorage("agents.inspectorExpanded") private var inspectorExpanded = false
    /// Height of the floating glass tab/control panel; only changes when its layout does
    /// (never per scroll frame), and feeds the chat's top inset.
    @State private var chromeHeight: CGFloat = 0

    private static let inspectorDefault: Double = 380

    static func breadcrumb(_ folder: String) -> String {
        let root = ProjectRoot.of(folder)
        let project = (root as NSString).lastPathComponent
        let leaf = (folder as NSString).lastPathComponent
        return root == folder || leaf == project ? project : "\(project) › \(leaf)"
    }

    var body: some View {
        let ws = app.claude
        let account = ClaudeAccountStore.shared
        let glass = GlassChrome.isActive(reduceTransparency: reduceTransparency)
        Group {
            if case .loggedOut = account.status, !FixTour.shared.active {
                ClaudeAuthView().claudeContentLayer(glass: glass)
            } else if case .notInstalled = account.status, !FixTour.shared.active {
                ClaudeAuthView().claudeContentLayer(glass: glass)
            } else if PipelineCenter.shared.composing {
                PipelineComposeView().claudeContentLayer(glass: glass)
            } else if let tab = ws.selectedTab {
                GeometryReader { geo in
                    let maxWidth = Double(InspectorLayout.limit(available: geo.size.width, glass: glass))
                    let width = Double(InspectorLayout.width(stored: CGFloat(inspectorWidth), available: geo.size.width, glass: glass))
                    let expanded = inspectorExpanded && ws.showInspector
                    // Docked inspector span: resize handle + panel. Under glass the handle is the
                    // gutter between the chat's content layer and the floating inspector; the
                    // shell already supplies the outer gutters.
                    let span = width + Double(InspectorLayout.gap(glass: glass))
                    ZStack(alignment: .trailing) {
                        mainColumn(tab: tab, ws: ws, glass: glass)
                            .frame(minWidth: ws.showInspector ? max(0, min(420, geo.size.width - span)) : 0, maxWidth: .infinity)
                            .claudeContentLayer(glass: glass)
                            .padding(.trailing, ws.showInspector ? span : 0)
                            .allowsHitTesting(!expanded)
                            .accessibilityHidden(expanded)
                        if ws.showInspector {
                            HStack(spacing: 0) {
                                if !expanded {
                                    ColumnResizeHandle(
                                        width: Binding(get: { width }, set: { inspectorWidth = $0 }),
                                        range: Double(InspectorLayout.minimum)...maxWidth,
                                        edge: .trailing,
                                        reset: Self.inspectorDefault,
                                        gap: glass ? GlassChrome.gutter : nil
                                    )
                                }
                                ClaudeInspector(tab: tab, expanded: expanded, onToggleExpand: toggleExpanded, floating: true)
                            }
                            .frame(width: expanded ? geo.size.width : span)
                            .background {
                                if expanded {
                                    Button("Collapse inspector") { toggleExpanded() }
                                        .keyboardShortcut(.cancelAction)
                                        .frame(width: 0, height: 0)
                                        .opacity(0)
                                        .accessibilityHidden(true)
                                }
                            }
                        }
                    }
                    .edgeReveal(.trailing, enabled: !ws.showInspector, width: width, outset: glass ? GlassChrome.gutter : 0) {
                        ClaudeInspector(tab: tab)
                            .surface(.panel)
                            .environment(app)
                            .font(.syBody)
                            .tint(Color.syAccent)
                            .environment(\.locale, .app)
                    }
                }
            } else if let run = PipelineCenter.shared.selectedRun {
                PipelineTaskView(run: run, center: .shared) { _ in EmptyView() }.claudeContentLayer(glass: glass)
            } else {
                ClaudeEmptyState()
            }
        }
        .modifier(SectionWindowTitle(title: ws.selectedTab?.title ?? "Agents", subtitle: ws.selectedTab.map { Self.breadcrumb($0.folder) } ?? ""))
        .panelToolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                if ws.selectedTab != nil {
                    GlassToolbarAction("Inspector", systemImage: "sidebar.right") { toggleInspector() }
                        .help(ws.showInspector ? "Hide changes panel" : "Show changes panel")
                }
            }
        }
    }

    /// Tab bar + control bar over the session. Glass off: today's opaque bars stacked above
    /// the content. Glass on: both bars share one floating glass panel; a chat runs full
    /// height underneath it (told how much it covers via `glassChromeInsets`), a terminal
    /// still starts below it. The panel keeps its identity across chat and terminal tabs.
    @ViewBuilder
    private func mainColumn(tab: ClaudeTab, ws: ClaudeWorkspace, glass: Bool) -> some View {
        if tab.pipeline != nil, let run = PipelineCenter.shared.selectedRun {
            PipelineTaskView(run: run, center: .shared, stepsInPanel: ws.showInspector && pipelineTab == .pipeline && !hiddenPanels.contains("pipeline")) { tab in
                if let chat = tab.chat {
                    ChatView(tab: tab, chat: chat).id(tab.id).environment(\.glassOverScroll, true)
                }
            }
        } else {
            sessionColumn(tab: tab, ws: ws, glass: glass)
        }
    }

    @ViewBuilder
    private func sessionColumn(tab: ClaudeTab, ws: ClaudeWorkspace, glass: Bool) -> some View {
        let floats = glass && tab.chat != nil
        // Mockup `.floattop`: inset 10 from the chat column's left, right and top.
        let gutter: CGFloat = GlassChrome.topPanelInset
        ZStack(alignment: .top) {
            VStack(spacing: 0) {
                if !glass {
                    ClaudeTabBar()
                    ClaudeControlBar(tab: tab)
                    if !Theme.isBrand { Divider() }
                } else if !floats {
                    Color.clear.frame(height: chromeHeight + 2 * gutter)
                }
                sessionContent(tab: tab, ws: ws)
                    .id(tab.id)
                    .environment(\.glassOverScroll, true)
                    .environment(\.glassChromeInsets, EdgeInsets(top: floats ? chromeHeight + gutter : 0, leading: 0, bottom: 0, trailing: 0))
            }
            if glass {
                PYGlassGroup {
                    VStack(spacing: 0) {
                        ClaudeTabBar()
                        ClaudeControlBar(tab: tab)
                    }
                    // Floating top panel: radius GlassChrome.topPanelRadius, padding 6 8.
                    .padding(.vertical, 6)
                    .padding(.horizontal, 8)
                    .pyGlassPanel(radius: GlassChrome.topPanelRadius, fallback: .bar)
                    .environment(\.glassOverScroll, floats)
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { chromeHeight = $0 }
                .padding(gutter)
            }
        }
    }

    @ViewBuilder
    private func sessionContent(tab: ClaudeTab, ws: ClaudeWorkspace) -> some View {
        if let chat = tab.chat {
            ChatView(tab: tab, chat: chat)
        } else {
            ZStack {
                ClaudeTerminalHost(tab: tab)
                if !tab.running {
                    VStack(spacing: 10) {
                        if tab.terminalSleeping {
                            Label("Sleeping to save memory", systemImage: "moon.zzz").foregroundStyle(Color.syMuted)
                        } else {
                            Text("Session ended" + (tab.exitCode.map { " (\($0))" } ?? "")).foregroundStyle(Color.syMuted)
                        }
                        HStack {
                            Button("Resume session") { ws.restart(tab) }.buttonStyle(.borderedProminent).tint(.syAgentFill)
                            Button("Close tab") { ws.close(tab) }
                        }
                    }
                    .padding(16)
                    .card(radius: 12)
                    .transition(.pop)
                }
            }
            .animation(Motion.smooth, value: tab.running)
        }
    }

    private func toggleInspector() {
        if app.claude.showInspector { inspectorExpanded = false }
        app.claude.showInspector.toggle()
    }

    private func toggleExpanded() {
        withAnimation(Motion.smooth) { inspectorExpanded.toggle() }
    }
}

struct ClaudeEmptyState: View {
    @Environment(AppModel.self) private var app
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        let ws = app.claude
        let projects = Array(ws.projects.filter(\.exists).prefix(6))
        ZStack {
            if Theme.isBrand { BrandAurora().opacity(0.8) }
            VStack(spacing: 18) {
                ZStack(alignment: .bottom) {
                    HarborWaves().frame(width: 180, height: 20).offset(y: 14)
                    DrawnLogoMark(key: "agents-empty", size: 88)
                }
                .padding(.bottom, 10)
                Text("Agents on deck")
                    .font(.sy(size: 26, weight: .semibold))
                    .foregroundStyle(Color.syText)
                Text("Runs Claude Code, installed on this Mac. Start a new session in a project or resume one from the history on the left.")
                    .foregroundStyle(Color.syMuted)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 440)
                if !projects.isEmpty {
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                        ForEach(projects) { p in
                            AgentProjectCard(name: p.name, path: p.path, last: p.lastActivity) { ws.newSession(folder: p.path) }
                        }
                    }
                    .frame(maxWidth: 520)
                    .padding(.top, 6)
                }
                HStack(spacing: 16) {
                    HStack(spacing: 6) { Keycap(key: "⌘N"); Text("New session").font(.syCaption).foregroundStyle(Color.syMuted) }
                    HStack(spacing: 6) { Keycap(key: "⇧⌘K"); Text("Go to session").font(.syCaption).foregroundStyle(Color.syMuted) }
                }
                .padding(.top, 4)
            }
            .padding(32)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .claudeContentLayer(glass: GlassChrome.isActive(reduceTransparency: reduceTransparency))
    }
}

private struct AgentProjectCard: View {
    let name: String
    let path: String
    let last: Date
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: "folder.fill")
                    .font(.syIcon(13))
                    .foregroundStyle(Color.syCoral)
                    .frame(width: 30, height: 30)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.syCoral.opacity(0.12)))
                VStack(alignment: .leading, spacing: 1) {
                    Text(name).font(.syCallout.weight(.semibold)).foregroundStyle(Color.syText).lineLimit(1)
                    Text(Fmt.rel(last)).font(.syCaption).foregroundStyle(Color.syMuted)
                }
                Spacer(minLength: 4)
                Image(systemName: "plus")
                    .font(.syIcon(11))
                    .foregroundStyle(hovering ? Color.syCoralInk : Color.syDim)
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.syRaised))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(hovering ? Color.syCoral.opacity(0.45) : Color.syLine))
            .contentShape(Rectangle())
        }
        .buttonStyle(PressScale())
        .onScrollSafeHover { h in withAnimation(.easeOut(duration: Motion.Dur.fast)) { hovering = h } }
        .help("New session in \(path)")
    }
}

struct ClaudeTabBar: View {
    @Environment(AppModel.self) private var app
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        let ws = app.claude
        let glass = GlassChrome.isActive(reduceTransparency: reduceTransparency)
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(ws.barTabs) { tab in
                    ClaudeTabChip(tab: tab, selected: tab.id == ws.selectedTabID, pinned: AgentSessionPrefs.shared.isPinned(tab.sessionId))
                        .tabReorder(tab, ws: ws, vertical: false)
                }
                Menu {
                    if let current = ws.selectedTab {
                        Button("Chat in \(current.projectName)") { ws.newSession(folder: current.folder, kind: .chat, profileID: current.profile?.id) }
                        Button("Terminal in \(current.projectName)") { ws.newSession(folder: current.folder, kind: .terminal, profileID: current.profile?.id) }
                        if ClaudeProfiles.shared.hasSeveral {
                            Menu("New Chat As") {
                                ForEach(ClaudeProfiles.shared.visible) { p in
                                    Button(p.email.map { "\(p.label) · \($0)" } ?? p.label) { ws.newSession(folder: current.folder, kind: .chat, profileID: p.id) }
                                }
                            }
                        }
                        Divider()
                    }
                    if !AgentEnvironments.shared.items.isEmpty {
                        Menu("Environments") {
                            ForEach(AgentEnvironments.shared.items) { env in
                                Button { ws.newSession(in: env) } label: { Label(env.name, systemImage: env.icon) }
                            }
                        }
                        Divider()
                    }
                    ForEach(ws.projects.filter(\.exists).prefix(12)) { p in
                        Button(p.name) { ws.newSession(folder: p.path) }
                    }
                } label: {
                    Image(systemName: "plus")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .frame(width: glass ? 28 : nil, height: glass ? 28 : nil)
                .help("New session")
                .accessibilityLabel("New session")
            }
            // Glass: the floating panel supplies the padding (mockup `.tabbar` has none).
            .padding(.horizontal, glass ? 0 : 10)
            .padding(.vertical, glass ? 0 : 6)
        }
        .scrollBounceBehavior(.basedOnSize)
        .fixedSize(horizontal: false, vertical: true)
        .modifier(ClaudeBarBackground())
    }
}

struct ClaudeControlBar: View {
    @Environment(AppModel.self) private var app
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let tab: ClaudeTab

    var body: some View {
        let ws = app.claude
        // Glass (mockup `.ctrl`): gap 10, 12.5pt, padding 6 4 2 8 inside the floating panel.
        let glass = GlassChrome.isActive(reduceTransparency: reduceTransparency)
        HStack(spacing: glass ? 10 : 6) {
            HStack(spacing: glass ? 10 : 8) {
                Text(tab.projectName)
                    .font(glass ? .sy(size: 13.5, weight: .bold) : nil)
                    .fontWeight(glass ? .bold : .semibold).foregroundStyle(Color.syText).lineLimit(1)
                    .layoutPriority(2)
                AgentAccountChip(profile: tab.profile)
                if let env = tab.environment {
                    Label(env.name, systemImage: env.icon)
                        .labelStyle(CompactLabelStyle())
                        .font(.syCaption.weight(.medium))
                        .foregroundStyle(Color.syAgentAccent)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.syAgentAccent.opacity(0.12)))
                        .help("Environment: " + env.name)
                }
                let pr = ws.pullRequest(for: tab)
                ViewThatFits(in: .horizontal) {
                    AgentBranchMenu(tab: tab, pr: pr, style: .full)
                    AgentBranchMenu(tab: tab, pr: pr, style: .compact)
                    AgentBranchMenu(tab: tab, pr: pr, style: .minimal)
                }
                TabStateBadge(state: tab.state, memory: tab.memoryBytes)
            }
            .lineLimit(1)
            .layoutPriority(1)
            Spacer(minLength: 8)
            if tab.kind == .terminal {
            ControlMenu(icon: "cpu", title: ws.defaults.modelTitle, help: "Model") {
                Button { ws.defaults.model = "" } label: { checkLabel("Default", ws.defaults.model.isEmpty) }
                ForEach(ws.defaults.modelChoices) { m in
                    Button { ws.defaults.model = m.value } label: { checkLabel(m.displayName, ws.defaults.model == m.value) }
                }
                Divider()
                Button("Apply to current session (/model)") { ws.applyModelToCurrent() }
                    .disabled(!tab.running || ws.defaults.model.isEmpty)
            }
            ControlMenu(icon: "gauge.with.dots.needle.50percent", title: ws.effort == .standard ? "Effort" : ws.effort.rawValue, help: "Effort") {
                ForEach(ClaudeEffort.allCases) { e in
                    Button { ws.effort = e } label: { checkLabel(e.title, ws.effort == e) }
                }
            }
            ControlMenu(icon: "hand.raised", title: ws.mode.title, help: "Permission mode") {
                ForEach(ClaudeMode.allCases) { m in
                    Button { ws.mode = m } label: { checkLabel(m.title, ws.mode == m) }
                }
            }
            } else if let chat = tab.chat, glass || chat.totalCost > 0 || chat.sessionId != nil {
                // The model is already shown in the composer; under glass the control row omits it.
                if !glass {
                    Text(chat.model.isEmpty ? ws.defaults.modelTitle : chat.model.replacingOccurrences(of: "claude-", with: "")).font(.syCaption).foregroundStyle(Color.syMuted)
                        .lineLimit(1)
                        .fixedSize()
                }
                if chat.totalCost > 0, SessionCost.billedPerUse || SessionCost.budget > 0 {
                    Text(SessionCost.format(chat.totalCost))
                        .lineLimit(1)
                        .fixedSize()
                        .font(glass ? .sy(size: 12.5).monospacedDigit() : .syCaption.monospacedDigit())
                        .foregroundStyle(chat.budgetPaused ? Color.syAmber : Color.syMuted)
                        .help(SessionCost.budget > 0 ? "Session cost · limit \(SessionCost.format(SessionCost.budget))" : "Session cost")
                        .accessibilityLabel("Session cost \(SessionCost.format(chat.totalCost))")
                }
            }
            OpenInMenu(folder: tab.folder)
                // Glass: the app icon alone (no chevron); the other apps stay on long-press.
                .menuIndicator(glass ? .hidden : .automatic)
            let kind = Binding(get: { tab.kind }, set: { k in
                if k == .terminal && tab.kind == .chat { ws.openInTerminal(tab) }
                if k == .chat && tab.kind == .terminal { ws.openInChat(tab) }
            })
            Group {
                if glass {
                    AgentKindSegments(kind: kind)
                } else {
                    Picker("", selection: kind) {
                        Image(systemName: "bubble.left.and.text.bubble.right").accessibilityLabel("Chat").tag(ClaudeTabKind.chat)
                        Image(systemName: "terminal").accessibilityLabel("Terminal").tag(ClaudeTabKind.terminal)
                    }
                    .pickerStyle(.segmented).tint(Color.sySlateFill)
                    .labelsHidden()
                    .fixedSize()
                }
            }
            .disabled(tab.sessionId.isEmpty)
            .help("Chat or terminal (same session)")
            .accessibilityLabel("Chat or terminal")
            Menu {
                Button("Restart with New Settings") {
                    if tab.kind == .chat { tab.chat?.stop() } else if tab.running { tab.terminal.terminate() }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { ws.restart(tab) }
                }
                Button("Free Memory Now") { tab.sleepNow() }
                    .disabled(!tab.running || tab.state == .working || tab.state == .waiting)
                Menu("Sleep After Idle") {
                    ForEach([0, 5, 15, 30, 60], id: \.self) { m in
                        Button { ws.idleMinutes = m } label: { checkLabel(m == 0 ? "Never" : "\(m) min", ws.idleMinutes == m) }
                    }
                }
                Button { AgentDefaults.shared.keepAwake.toggle() } label: {
                    checkLabel("Keep Running When Mac Is Locked", AgentDefaults.shared.keepAwake)
                }
                Menu("Open New Sessions as") {
                    Button { ws.preferredKind = .chat } label: { checkLabel("Chat", ws.preferredKind == .chat) }
                    Button { ws.preferredKind = .terminal } label: { checkLabel("Terminal", ws.preferredKind == .terminal) }
                }
                Divider()
                Button("Continue in Terminal") {
                    try? ClaudeLauncher.launch(prompt: "", folder: tab.folder, target: .terminal, mode: .standard, sessionName: tab.title, resumeId: tab.sessionId, configDir: tab.configDir)
                }
                if DesktopSessionIndex.isInstalled, let local = ws.sessionsByID[tab.sessionId]?.desktopId {
                    Button("Open in Claude Desktop") { DesktopSessionIndex.open(localID: local) }
                }
                Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: tab.folder)]) }
                Button("Copy Session ID") { copyToPasteboard(tab.sessionId) }
                if let chat = tab.chat {
                    Divider()
                    Button("Copy Conversation as Markdown") { copyToPasteboard(chat.markdownTranscript(title: tab.title)) }
                        .disabled(chat.items.isEmpty)
                    Button("Export Conversation…") { ws.exportTranscript(tab) }
                        .disabled(chat.items.isEmpty)
                }
            } label: {
                // Glass: a plain accent ⋯ in a 28pt hit circle, no outline.
                Image(systemName: glass ? "ellipsis" : "ellipsis.circle")
                    .font(glass ? .sy(size: 13, weight: .regular) : nil)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .frame(width: glass ? 28 : nil, height: glass ? 28 : nil)
            .contentShape(Circle())
            .help("More actions")
            .accessibilityLabel("More actions")
        }
        .font(glass ? .sy(size: 12.5) : .syCallout)
        .padding(.top, 6)
        .padding(.bottom, glass ? 2 : 6)
        .padding(.leading, glass ? 8 : 12)
        .padding(.trailing, glass ? 4 : 12)
        .frame(maxWidth: .infinity)
        .clipped()
        .modifier(ClaudeBarBackground())
    }

    @ViewBuilder
    private func checkLabel(_ title: String, _ on: Bool) -> some View {
        if on { Label(title, systemImage: "checkmark") } else { Text(title) }
    }
}

/// Chat / terminal switch on glass chrome (mockup `.seg`): a capsule `--inset` track with 2pt
/// padding holding two 32×24 capsule buttons; the selected one is `--sel` with the top
/// highlight, the other a dim glyph only.
/// Sessions-column header glyph buttons: plain under glass (exact glyph size, no bezel padding).
private struct HeaderGlyphStyle: ViewModifier {
    let glass: Bool

    func body(content: Content) -> some View {
        if glass { content.buttonStyle(.plain).contentShape(Rectangle()) } else { content.buttonStyle(.borderless) }
    }
}

private struct HeaderMenuPlain: ViewModifier {
    let glass: Bool

    func body(content: Content) -> some View {
        if glass { content.menuStyle(.button).buttonStyle(.plain) } else { content.menuStyle(.borderlessButton) }
    }
}

struct AgentKindSegments: View {
    @Binding var kind: ClaudeTabKind
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        HStack(spacing: 0) {
            segment(.chat, label: "Chat") {
                Image(systemName: "bubble.left.fill").font(.sy(size: 11.5))
            }
            segment(.terminal, label: "Terminal") {
                Text(verbatim: "›_").font(.sy(size: 12, weight: .semibold, design: .monospaced))
            }
        }
        .padding(2)
        .background(Capsule().fill(AgentGlass.inset(dark: scheme == .dark)))
        .opacity(enabled ? 1 : 0.5)
        .fixedSize()
    }

    private func segment<Glyph: View>(_ value: ClaudeTabKind, label: String, @ViewBuilder glyph: () -> Glyph) -> some View {
        let on = kind == value
        return Button { kind = value } label: {
            glyph()
                // Mockup: the selected glyph takes the text colour (#ECECEC in dark System).
                .foregroundStyle(on ? (scheme == .dark ? Color(white: 0xEC / 255.0) : Color.syText) : Color.syDim)
                .frame(width: 32, height: 24)
                .background { if on { AgentGlassSelection(shape: Capsule()) } }
                .contentShape(Capsule())
        }
        .buttonStyle(PYPress())
        .accessibilityLabel(label)
        .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
    }
}

struct ControlMenu<Content: View>: View {
    let icon: String
    let title: String
    let help: String
    @ViewBuilder let content: Content

    var body: some View {
        Menu {
            content
        } label: {
            HStack(spacing: 4) {
                Image(systemName: icon)
                Text(title).lineLimit(1)
            }
        }
        .menuStyle(.button)
        .buttonStyle(.bordered)
        .controlSize(.small)
        .fixedSize()
        .help(help + " — " + "applies to new and restarted sessions")
    }
}

enum InspectorTab: String, CaseIterable, Identifiable {
    /// `pipeline` exists only for a session that belongs to a pipeline task.
    case pipeline, changes, tasks, files, pr

    /// Where pipeline sessions keep their chosen tab, apart from ordinary sessions.
    static let pipelineKey = "agents.inspectorTab.pipeline"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .changes: return "Changes"
        case .tasks: return "Tasks"
        case .files: return "Files"
        case .pr: return "PR"
        case .pipeline: return "Pipeline"
        }
    }

    /// Every tab in the user's saved order; tabs the saved order doesn't know go last, Pipeline first.
    static func ordered(_ raw: String) -> [InspectorTab] {
        var out: [InspectorTab] = raw.split(separator: ",").contains("pipeline") ? [] : [.pipeline]
        for tab in raw.split(separator: ",").compactMap({ InspectorTab(rawValue: String($0)) }) + allCases where !out.contains(tab) { out.append(tab) }
        return out
    }

    /// The saved order after dropping one tab on another: the dragged tab takes its place.
    static func moving(_ tab: InspectorTab, onto target: InspectorTab, in raw: String) -> String {
        var order = ordered(raw)
        guard tab != target, let from = order.firstIndex(of: tab), let to = order.firstIndex(of: target) else { return raw }
        order.remove(at: from)
        order.insert(tab, at: to)
        return order.map(\.rawValue).joined(separator: ",")
    }
}

struct ClaudeInspector: View {
    let tab: ClaudeTab
    var expanded = false
    var onToggleExpand: (() -> Void)?
    /// Docked beside the chat: under Liquid Glass it draws itself as a floating glass panel.
    var floating = false
    @AppStorage("agents.inspectorTab") private var plainSelection: InspectorTab = .changes
    @AppStorage(InspectorTab.pipelineKey) private var pipelineSelection: InspectorTab = .pipeline
    @AppStorage("agents.inspectorHidden") private var hiddenRaw = ""
    @AppStorage("agents.inspectorOrder") private var orderRaw = ""

    private var hidden: Set<InspectorTab> {
        Set(hiddenRaw.split(separator: ",").compactMap { InspectorTab(rawValue: String($0)) })
    }

    private var available: [InspectorTab] {
        InspectorTab.ordered(orderRaw).filter { ($0 != .tasks || tab.chat != nil) && ($0 != .pipeline || run != nil) }
    }

    private var run: PipelineRun? {
        tab.pipeline.flatMap { ref in PipelineCenter.shared.runs.first { $0.id == ref.run } }
    }

    private var selection: InspectorTab {
        get { run == nil ? plainSelection : pipelineSelection }
        nonmutating set { if run == nil { plainSelection = newValue } else { pipelineSelection = newValue } }
    }

    private var visible: [InspectorTab] {
        let shown = available.filter { !hidden.contains($0) }
        return shown.isEmpty ? Array(available.prefix(1)) : shown
    }


    private var current: InspectorTab {
        visible.contains(selection) ? selection : (visible.first ?? .changes)
    }

    private var tabs: [TabItem<InspectorTab>] {
        visible.map { item in
            switch item {
            case .changes:
                return TabItem(id: item, title: item.title, icon: "plusminus")
            case .tasks:
                let running = tab.chat?.taskCalls.filter { ChatTaskState($0) == .running }.count ?? 0
                return TabItem(id: item, title: item.title, icon: "terminal", badge: running > 0 ? "\(running)" : nil, badgeColor: .sySky)
            case .files:
                return TabItem(id: item, title: item.title, icon: "folder")
            case .pr:
                return TabItem(id: item, title: item.title, icon: "arrow.triangle.pull")
            case .pipeline:
                return TabItem(id: item, title: item.title, icon: "checklist")
            }
        }
    }

    private func move(_ item: InspectorTab, onto target: InspectorTab) {
        orderRaw = InspectorTab.moving(item, onto: target, in: orderRaw)
    }

    private func setVisible(_ item: InspectorTab, _ show: Bool) {
        var set = hidden
        if show { set.remove(item) } else { set.insert(item) }
        hiddenRaw = InspectorTab.allCases.filter { set.contains($0) }.map(\.rawValue).joined(separator: ",")
    }

    @ViewBuilder
    private var panelChoices: some View {
        ForEach(available) { item in
            Toggle(item.title, isOn: Binding(get: { !hidden.contains(item) }, set: { setVisible(item, $0) }))
                .disabled(!hidden.contains(item) && visible.count == 1)
        }
    }

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    /// Glass header (mockup `.ihead`): padding 10 10 6 12, gap 6, capsule tab pills,
    /// dim ⋯ and expand glyphs on the right.
    private var glassHeader: some View {
        HStack(spacing: 6) {
            InspectorGlassTabs(items: tabs, selection: Binding(get: { current }, set: { selection = $0 }), onMove: move)
                .contextMenu { panelChoices }
            Spacer(minLength: 0)
            Menu {
                panelChoices
            } label: {
                Image(systemName: "ellipsis").font(.sy(size: 12))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .foregroundStyle(Color.syDim)
            .agentGlassTint(true, Color.syDim)
            .help("Choose which panels to show")
            .accessibilityLabel("Choose panels")
            if let onToggleExpand {
                Button(action: onToggleExpand) {
                    Image(systemName: expanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                        .font(.sy(size: 11))
                }
                .buttonStyle(.borderless)
                .foregroundStyle(Color.syDim)
                .help(expanded ? "Collapse (Esc)" : "Expand over the chat")
                .accessibilityLabel(expanded ? "Collapse inspector" : "Expand inspector")
            }
        }
        .padding(.top, 10)
        .padding(.leading, 12)
        .padding(.trailing, 10)
        .padding(.bottom, 6)
    }

    var body: some View {
        VStack(spacing: 0) {
            if floating, GlassChrome.isActive(reduceTransparency: reduceTransparency) {
                glassHeader
            } else {
                plainHeader
            }
            ClaudeHairline(chrome: true)
            switch current {
            case .changes: ChangesPanel(tab: tab)
            case .tasks:
                if let chat = tab.chat { ChatTasksPanel(chat: chat) } else { ChangesPanel(tab: tab) }
            case .files: LocalFilesPanel(root: tab.folder)
            case .pr: BranchPRPanel(tab: tab)
            case .pipeline:
                if let run { PipelinePanel(run: run, center: .shared) }
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .clipped()
        .modifier(InspectorBackground(floating: floating))
    }

    private var plainHeader: some View {
            HStack(spacing: 0) {
                TabStrip(items: tabs, selection: Binding(get: { current }, set: { selection = $0 }), onMove: move)
                    .contextMenu { panelChoices }
                Menu {
                    panelChoices
                } label: {
                    Image(systemName: "ellipsis")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .foregroundStyle(Color.syMuted)
                .padding(.trailing, onToggleExpand == nil ? 10 : 6)
                .help("Choose which panels to show")
                .accessibilityLabel("Choose panels")
                if let onToggleExpand {
                    Button(action: onToggleExpand) {
                        Image(systemName: expanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(Color.syMuted)
                    .padding(.trailing, 10)
                    .help(expanded ? "Collapse (Esc)" : "Expand over the chat")
                    .accessibilityLabel(expanded ? "Collapse inspector" : "Expand inspector")
                }
            }
            .padding(.top, 4)
    }
}

/// Inspector tabs on glass (mockup `.itab`): capsule pills 28 tall, padding 0 11, gap 7,
/// 13pt semibold; the active one is `--sel` with the top highlight, the rest dim. Drops the
/// titles (icons only) when the panel is too narrow for them.
private struct InspectorGlassTabs: View {
    let items: [TabItem<InspectorTab>]
    @Binding var selection: InspectorTab
    let onMove: (InspectorTab, InspectorTab) -> Void
    @State private var hovered: InspectorTab?

    var body: some View {
        ViewThatFits(in: .horizontal) {
            strip(titles: true)
            strip(titles: false)
        }
        .animation(Motion.smooth, value: selection)
    }

    private func strip(titles: Bool) -> some View {
        HStack(spacing: 6) {
            ForEach(items) { item in
                let selected = item.id == selection
                TabItemButton(item: item, items: items, onMove: onMove) { selection = item.id } label: {
                    HStack(spacing: 7) {
                        Image(systemName: item.icon).font(.sy(size: 11.5, weight: .medium))
                        if titles { Text(item.title).lineLimit(1).fixedSize() }
                        if let badge = item.badge {
                            Text(badge)
                                .font(.sy(size: 10.5, weight: .semibold).monospacedDigit())
                                .foregroundStyle(item.badgeColor)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(Color.syText.opacity(0.08)))
                                .fixedSize()
                        }
                    }
                    .font(.sy(size: 13, weight: .semibold))
                    .foregroundStyle(selected || hovered == item.id ? Color.syText : Color.syDim)
                    .padding(.horizontal, titles ? 11 : 9)
                    .frame(height: 28)
                    .background { if selected { AgentGlassSelection(shape: Capsule()) } }
                    .contentShape(Capsule())
                }
                .onScrollSafeHover { h in hovered = h ? item.id : (hovered == item.id ? nil : hovered) }
                .help(item.title)
                .accessibilityLabel(item.badge.map { "\(item.title), \($0)" } ?? item.title)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .fixedSize()
    }
}

private struct InspectorBackground: ViewModifier {
    let floating: Bool
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        if floating, GlassChrome.isActive(reduceTransparency: reduceTransparency) {
            content.pyGlassPanel(radius: 20, fallback: .panel)
        } else {
            content
                .background(Theme.isBrand ? Color.syPanel : Color.syWindow)
                .overlay(alignment: .leading) { if Theme.isBrand { Rectangle().fill(Color.syLine).frame(width: 1) } }
        }
    }
}

struct ChangesPanel: View {
    let tab: ClaudeTab
    @State private var collapsed: Set<String> = []
    @State private var target: String?

    var body: some View {
        let git = tab.git
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                if git.loading { PYLoader(size: 12) }
                Text(git.changes.isEmpty ? "No uncommitted changes" : plural(git.changes.count, "file changed", "files changed"))
                    .font(.syCaption.weight(.medium)).foregroundStyle(git.changes.isEmpty ? Color.syMuted : Color.syText)
                if !git.changes.isEmpty {
                    DiffStat(additions: git.changes.reduce(0) { $0 + $1.additions }, deletions: git.changes.reduce(0) { $0 + $1.deletions })
                }
                Spacer()
                Button { Task { await git.refresh() } } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless)
                    .help("Refresh")
                    .accessibilityLabel("Refresh")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            if !git.unpushed.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.up.circle.fill").foregroundStyle(Color.syCoral)
                        Text(plural(git.unpushed.count, "unpushed commit", "unpushed commits"))
                            .font(.sy(size: 10, weight: .semibold))
                            .foregroundStyle(Color.syCoralInk)
                    }
                    ForEach(git.unpushed.prefix(6)) { c in
                        HStack(spacing: 6) {
                            Text(c.short)
                                .font(.syCaption2.monospaced())
                                .foregroundStyle(Color.syMuted)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(Color.syText.opacity(0.05)))
                            Text(c.subject).font(.syCaption).foregroundStyle(Color.syText).lineLimit(1)
                        }
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.syCoral.opacity(0.06)))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.syCoral.opacity(0.2)))
                .padding(.horizontal, 10)
                .padding(.bottom, 8)
            }
            ClaudeHairline(chrome: true)
            if git.changes.isEmpty {
                InspectorEmptyState(icon: "checkmark.seal", title: "Working tree clean", message: "Changes the agent makes will show up here automatically.")
            } else {
                PlainDiffList(files: git.changes, collapsed: $collapsed, scrollTarget: target) { path in
                    NSWorkspace.shared.open(URL(fileURLWithPath: tab.folder + "/" + path))
                }
            }
        }
        .task(id: tab.id) { await git.refresh() }
    }
}

struct LocalFilesPanel: View {
    let root: String
    @State private var dir = ""
    @State private var entries: [TreeEntry] = []
    @State private var file: String?
    @State private var content: String?

    var body: some View {
        VSplitView {
            VStack(spacing: 0) {
                HStack(spacing: 4) {
                    Button { if !dir.isEmpty { dir = (dir as NSString).deletingLastPathComponent } } label: { Image(systemName: "chevron.left") }
                        .buttonStyle(.borderless)
                        .disabled(dir.isEmpty)
                        .help("Parent folder")
                        .accessibilityLabel("Parent folder")
                    Text(dir.isEmpty ? (root as NSString).lastPathComponent : dir).font(.syCaption.monospaced()).foregroundStyle(Color.syMuted).lineLimit(1).truncationMode(.head)
                    Spacer()
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                ClaudeHairline(chrome: true)
                List(entries) { e in
                    EntryRow(entry: e)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            if e.isDir { dir = e.path } else { file = e.path }
                        }
                        .listRowBackground(ClaudeRowHighlight(selected: file == e.path))
                }
                .listStyle(.plain)
                .claudeSurface(.panel)
            }
            .frame(minHeight: 140, idealHeight: 220)
            Group {
                if let file, let content {
                    CodeTextView(text: content, ext: (file as NSString).pathExtension.isEmpty ? (file as NSString).lastPathComponent : (file as NSString).pathExtension)
                } else if file != nil {
                    Text("Binary or large file").foregroundStyle(Color.syMuted).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    Text("Pick a file").foregroundStyle(Color.syDim).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(minHeight: 160)
        }
        .task(id: dir) { load() }
        .task(id: file) {
            guard let file else { content = nil; return }
            let full = root + "/" + file
            content = await Task.detached {
                guard let attrs = try? FileManager.default.attributesOfItem(atPath: full), (attrs[.size] as? Int ?? 0) < 2_000_000 else { return nil }
                return try? String(contentsOfFile: full, encoding: .utf8)
            }.value
        }
    }

    private func load() {
        let fm = FileManager.default
        let base = dir.isEmpty ? root : root + "/" + dir
        let names = (try? fm.contentsOfDirectory(atPath: base)) ?? []
        entries = names.filter { $0 != ".git" && $0 != ".DS_Store" }.compactMap { name in
            var isDir: ObjCBool = false
            let full = base + "/" + name
            guard fm.fileExists(atPath: full, isDirectory: &isDir) else { return nil }
            let size = (try? fm.attributesOfItem(atPath: full)[.size] as? Int) ?? nil
            return TreeEntry(name: name, path: dir.isEmpty ? name : dir + "/" + name, type: isDir.boolValue ? "tree" : "blob", object: BlobMeta(byteSize: isDir.boolValue ? nil : size, isBinary: nil))
        }
        .sorted { a, b in a.isDir != b.isDir ? a.isDir : a.name.localizedStandardCompare(b.name) == .orderedAscending }
    }
}

enum PRListScope: String, CaseIterable, Identifiable {
    case open, merged, mine
    var id: String { rawValue }

    var title: String {
        switch self {
        case .open: return "Open"
        case .merged: return "Merged"
        case .mine: return "Mine"
        }
    }
}

struct BranchPRPanel: View {
    @Environment(AppModel.self) private var app
    let tab: ClaudeTab
    @State private var branchPRs: [SearchItem] = []
    @State private var linked: SearchItem?
    @State private var list: [SearchItem] = []
    @State private var scope: PRListScope = .open
    @State private var branchLoading = false
    @State private var listLoading = false
    @State private var branchError: String?
    @State private var error: String?
    @State private var lastUpdated: Date?
    @State private var selected: ItemRef?
    @State private var rows = RowAppearTracker()
    @State private var listScope: PRListScope?

    private var repo: RepoRef? { tab.git.repo }

    var body: some View {
        Group {
            if let selected {
                InspectorPRDetail(tab: tab, ref: selected) { self.selected = nil }
            } else if repo == nil, let remote = tab.git.remote {
                ForgeBranchPanel(tab: tab, remote: remote)
            } else if repo == nil {
                VStack(spacing: 8) {
                    Image(systemName: "link.badge.plus").font(.syTitle2).foregroundStyle(Color.syDim)
                    Text("Folder isn’t linked to a remote repository").foregroundStyle(Color.syMuted)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if app.api == nil {
                VStack(spacing: 8) {
                    Image(systemName: "person.crop.circle.badge.questionmark").font(.syTitle2).foregroundStyle(Color.syDim)
                    Text("Switch to a GitHub account to see pull requests for \(repo?.full ?? "this repository")")
                        .foregroundStyle(Color.syMuted)
                        .multilineTextAlignment(.center)
                    if let remote = tab.git.remote { Button("Open in browser") { openInBrowser(remote.webURL + "/pulls") }.controlSize(.small) }
                }
                .padding(20)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                listView
            }
        }
        .task(id: "\(repo?.full ?? "")|\(tab.git.branch ?? "")") { await loadBranch() }
        .task(id: "\(repo?.full ?? "")|\(scope.rawValue)") { await loadList() }
        .onLiveTick { if selected == nil { await load() } }
        .onChange(of: app.refreshTick) { if selected == nil { Task { await load() } } }
        .onChange(of: tab.busy) { _, busy in if !busy { Task { await loadBranch() } } }
        .onChange(of: tab.git.ahead) { Task { await loadBranch() } }
    }

    private var listView: some View {
        List {
            Section {
                if let branchError, branchPRs.isEmpty {
                    Text(branchError).font(.syCaption).foregroundStyle(Color.syRed)
                } else if branchPRs.isEmpty && linked == nil && !branchLoading {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(tab.git.branch.map { "No pull request for \($0) yet" } ?? "No pull request for this branch yet")
                            .font(.syCallout).foregroundStyle(Color.syMuted)
                        if let repo, let b = tab.git.branch, b != "HEAD" {
                            HStack(spacing: 8) {
                                Button("Open a pull request with the agent") {
                                    app.claude.send(AgentShip.openPRPrompt(branch: b, defaultBranch: nil, hasChanges: !tab.git.changes.isEmpty, ahead: tab.git.ahead, remote: tab.git.remote), to: tab)
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(.syAgentFill)
                                .disabled(tab.busy)
                                Button("Create in browser") { openInBrowser("https://github.com/\(repo.full)/pull/new/\(b)") }
                            }
                            .controlSize(.small)
                        }
                    }
                    .padding(.vertical, 4)
                }
                ForEach(branchPRs) { item in row(item) }
                if let linked, !branchPRs.contains(where: { $0.number == linked.number }) {
                    row(linked, note: "from this session")
                }
            } header: {
                HStack(spacing: 6) {
                    Text("This branch").font(.sySubheadline.weight(.semibold))
                    if let b = tab.git.branch { BranchTag(name: b) }
                }
                .textCase(nil)
            }
            Section {
                Picker("", selection: $scope) {
                    ForEach(PRListScope.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented).tint(Color.sySlateFill)
                .labelsHidden()
                .listRowSeparator(.hidden)
                if let error { Text(error).font(.syCaption).foregroundStyle(Color.syRed) }
                if list.isEmpty, !listLoading, error == nil {
                    ListEmptyNote(title: scope == .mine ? "No pull requests by you" : "No \(scope.title.lowercased()) pull requests", compact: true)
                }
                ForEach(list) { item in row(item) }
            } header: {
                HStack {
                    Text(repo?.full ?? "").font(.sySubheadline.weight(.semibold))
                    Spacer()
                    RefreshStatus(updated: lastUpdated, refreshing: branchLoading || listLoading, error: branchError ?? error, compact: true) {
                        Task { await load() }
                    }
                }
                .textCase(nil)
            }
        }
        .listStyle(.inset)
        .claudeSurface(.panel)
        .liveRefresh(updated: lastUpdated, refreshing: branchLoading || listLoading, footer: false, button: false) { await load() }
    }

    private func row(_ item: SearchItem, note: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .top, spacing: 6) {
                StateBadge(state: item.visualState, compact: true)
                Text(item.title).font(.syBody).lineLimit(2).fontWeight(.medium).foregroundStyle(Color.syText)
            }
            HStack(spacing: 6) {
                Text(verbatim: "#\(item.number)").foregroundStyle(item.isPR ? item.visualState.color : Color.syMuted)
                Text(item.author?.login ?? "").foregroundStyle(Color.syMuted)
                CIIcon(state: item.ciState)
                if let a = item.additions, let d = item.deletions { DiffStat(additions: a, deletions: d) }
                if let note { Text(note).foregroundStyle(Color.syMuted) }
                Spacer()
                Text(Fmt.rel(item.updatedAt)).foregroundStyle(Color.syDim)
            }
            .font(.syCaption)
        }
        .padding(.vertical, 2)
        .rowAppear(item.id, rows)
        .contentShape(Rectangle())
        .onTapGesture { selected = item.ref }
        .contextMenu {
            Button("Show in Pull Requests") { app.section = .prs(.mine); app.open(item.route) }
            Button("Open in Browser") { openInBrowser(item.url) }
            Button("Copy Link") { copyToPasteboard(item.url) }
            Button("Copy Short Link") { app.copyShortLink(item.ref) }
        }
    }

    private func load() async {
        async let b: Void = loadBranch()
        async let l: Void = loadList()
        _ = await (b, l)
    }

    private func loadBranch() async {
        guard let api = app.api, let repo else { return }
        let branch = tab.git.branch
        branchLoading = true
        defer { branchLoading = false }
        do {
            var found: [SearchItem] = []
            if let branch, branch != "HEAD" {
                found = try await api.repoPullRequests(repo, headRefName: branch, states: ["OPEN", "MERGED", "CLOSED"], first: 5)
            }
            var linkedItem: SearchItem?
            if let number = app.claude.sessionsByID[tab.sessionId]?.prNumber,
               !found.contains(where: { $0.number == number }) {
                linkedItem = try? await api.pullRequestItem(ItemRef(repo: repo, number: number))
            }
            guard branch == tab.git.branch, repo == self.repo else { return }
            rows.ingest((found + [linkedItem].compactMap { $0 }).map(\.id), mode: .refresh)
            branchPRs = found
            linked = linkedItem
            branchError = nil
            lastUpdated = Date()
        } catch {
            if isCancellation(error) { return }
            branchError = error.localizedDescription
        }
    }

    private func loadList() async {
        guard let api = app.api, let repo else { return }
        let scope = scope
        listLoading = true
        defer { listLoading = false }
        do {
            let items: [SearchItem]
            switch scope {
            case .open: items = try await api.repoPullRequests(repo, states: ["OPEN"])
            case .merged: items = try await api.repoPullRequests(repo, states: ["MERGED"])
            case .mine: items = try await api.search("repo:\(repo.full) is:pr author:@me sort:updated-desc").nodes
            }
            guard scope == self.scope, repo == self.repo else { return }
            rows.ingest(items.map(\.id), mode: listScope == scope ? .refresh : .cascade)
            listScope = scope
            list = items
            error = nil
            lastUpdated = Date()
        } catch {
            if isCancellation(error) { return }
            self.error = error.localizedDescription
        }
    }
}

struct ForgeBranchPanel: View {
    @Environment(AppModel.self) private var app
    let tab: ClaudeTab
    let remote: GitRemote
    @State private var items: [SearchItem] = []
    @State private var loading = false
    @State private var error: String?
    @State private var lastUpdated: Date?

    private var client: ForgeClient? {
        guard let forge = app.forge, forge.host.lowercased() == remote.host.lowercased() else { return nil }
        return forge
    }

    private var kind: GitRemote.Kind { remote.kind(for: client?.provider) }
    private var noun: String { remote.requestNoun(kind) }

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    if let b = tab.git.branch, b != "HEAD" {
                        HStack(spacing: 8) {
                            Button("Open \(kind == .gitlab ? "MR" : "PR") with Agent") {
                                app.claude.send(AgentShip.openPRPrompt(branch: b, defaultBranch: nil, hasChanges: !tab.git.changes.isEmpty, ahead: tab.git.ahead, remote: remote.with(kind: kind)), to: tab)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.syAgentFill)
                            .disabled(tab.busy)
                            Button("Create in browser") { openInBrowser(remote.newRequestURL(branch: b, kind: kind)) }
                        }
                        .controlSize(.small)
                    }
                    Button("Open \(remote.with(kind: kind).service)") { openInBrowser(remote.webURL) }
                        .buttonStyle(.link)
                        .font(.syCaption)
                }
                .padding(.vertical, 4)
            } header: {
                HStack(spacing: 6) {
                    Text("This branch").font(.sySubheadline.weight(.semibold))
                    if let b = tab.git.branch { BranchTag(name: b) }
                }
                .textCase(nil)
            }
            Section {
                if client == nil {
                    Text("Switch to an account on \(remote.host) to list your \(noun)s here.")
                        .font(.syCaption)
                        .foregroundStyle(Color.syMuted)
                }
                if let error { Text(error).font(.syCaption).foregroundStyle(Color.syRed) }
                if client != nil, items.isEmpty, !loading, error == nil {
                    ListEmptyNote(title: "No open \(noun)s by you or awaiting your review", compact: true)
                }
                ForEach(items) { item in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(alignment: .top, spacing: 6) {
                            StateBadge(state: item.visualState, compact: true)
                            Text(item.title).font(.syBody).lineLimit(2).fontWeight(.medium).foregroundStyle(Color.syText)
                        }
                        HStack(spacing: 6) {
                            Text(verbatim: "#\(item.number)").foregroundStyle(item.isPR ? item.visualState.color : Color.syMuted)
                            Text(item.author?.login ?? "").foregroundStyle(Color.syMuted)
                            Spacer()
                            Text(Fmt.rel(item.updatedAt)).foregroundStyle(Color.syDim)
                        }
                        .font(.syCaption)
                    }
                    .padding(.vertical, 2)
                    .contentShape(Rectangle())
                    .onTapGesture { openInBrowser(item.url) }
                    .contextMenu {
                        Button("Open in Browser") { openInBrowser(item.url) }
                        Button("Copy Link") { copyToPasteboard(item.url) }
                    }
                }
            } header: {
                HStack {
                    Text(remote.path).font(.sySubheadline.weight(.semibold))
                    Spacer()
                    RefreshStatus(updated: lastUpdated, refreshing: loading, error: error, compact: true) {
                        Task { await load() }
                    }
                }
                .textCase(nil)
            }
        }
        .listStyle(.inset)
        .claudeSurface(.panel)
        .task(id: "\(remote.host)/\(remote.path)|\(client == nil)") { await load() }
        .onLiveTick { await load() }
        .onChange(of: tab.busy) { _, busy in if !busy { Task { await load() } } }
    }

    private func load() async {
        guard let client else {
            items = []
            return
        }
        loading = true
        defer { loading = false }
        do {
            var found: [SearchItem] = []
            for filter in [PRFilter.mine, .reviewRequested] where app.forgeCaps.pullFilters.contains(filter) {
                found += try await client.pullRequests(filter, state: .open)
            }
            let path = remote.path.lowercased()
            var seen = Set<String>()
            items = found.filter { $0.repository.nameWithOwner.lowercased() == path && seen.insert($0.id).inserted }
            error = nil
            lastUpdated = Date()
        } catch {
            if isCancellation(error) { return }
            self.error = error.localizedDescription
        }
    }
}

struct InspectorPRDetail: View {
    @Environment(AppModel.self) private var app
    let tab: ClaudeTab
    let ref: ItemRef
    let onBack: () -> Void
    @State private var model: PRDetailModel?
    @State private var showFiles = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Button(action: onBack) { Label("Back", systemImage: "chevron.left") }
                    .buttonStyle(.borderless)
                Spacer()
                if let model {
                    RefreshStatus(updated: model.lastUpdated, refreshing: model.loading, error: model.refreshError, compact: true) {
                        Task { await model.load(full: true) }
                    }
                }
                Button { openInBrowser("https://github.com/\(ref.repo.full)/pull/\(ref.number)") } label: { Image(systemName: "safari") }
                    .buttonStyle(.borderless)
                    .help("Open in browser")
                    .accessibilityLabel("Open in browser")
                Button("Open full") { app.section = .prs(.mine); app.open(.pr(ref)) }
                    .controlSize(.small)
            }
            .padding(10)
            ClaudeHairline(chrome: true)
            if let pr = model?.pr {
                PYScrollView { content(pr).padding(12) }
                    .liveRefresh(updated: model?.lastUpdated, refreshing: model?.loading ?? false, footer: false, button: false) { await model?.load(full: true) }
            } else if let e = model?.error {
                ErrorStateView(title: "Couldn’t open #\(ref.number)", message: e) { Task { await model?.load() } }
            } else {
                LoadingView()
            }
        }
        .task(id: ref) {
            model?.inspectorFilesVisible = false
            let m = app.prModel(ref)
            model = m
            m?.inspectorFilesVisible = showFiles
            await m?.load(live: m?.pr != nil)
        }
        .onLiveTick { await model?.load(live: true) }
        .onChange(of: app.refreshTick) { Task { await model?.load(full: true) } }
        .onChange(of: tab.busy) { _, busy in if !busy { Task { await model?.load(live: true) } } }
        .alert(model?.actionErrorTitle ?? "Couldn’t finish that", isPresented: Binding(get: { model?.actionError != nil }, set: { if !$0 { model?.actionError = nil } })) {
            Button("OK") {}
        } message: {
            Text(model?.actionError ?? "")
        }
    }

    @ViewBuilder
    private func content(_ pr: PullRequestDetail) -> some View {
        let unresolved = pr.reviewThreads.nodes.filter { !$0.isResolved }
        let fix = FixPromptExtractor.latest(in: pr)
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Text(pr.title).font(.syHeadline).textSelection(.enabled)
                HStack(spacing: 6) {
                    StateBadge(state: pr.visualState)
                    Text(verbatim: "#\(pr.number)").foregroundStyle(Color.syMuted)
                    DiffStat(additions: pr.additions, deletions: pr.deletions)
                }
                HStack(spacing: 4) {
                    BranchTag(name: pr.baseRefName)
                    Image(systemName: "arrow.left").font(.syCaption2).foregroundStyle(Color.syMuted)
                    BranchTag(name: pr.headRefName)
                }
            }
            if let m = model, pr.isOpen {
                MergeStatusBar(model: m, pr: pr, onMerge: { app.section = .prs(.mine); app.open(.pr(ref)) })
                ReReviewBanner(model: m, pr: pr, inset: false) { app.section = .prs(.mine); app.open(.pr(ref)) }
            }
            HStack(spacing: 14) {
                let checks = pr.checks
                Label("\(checks.filter { $0.outcome == .success }.count)/\(checks.count)", systemImage: "checklist")
                    .foregroundStyle(checks.contains { $0.outcome == .failure } ? Color.syRed : Color.syMuted)
                    .accessibilityLabel("\(checks.filter { $0.outcome == .success }.count) of \(checks.count) checks passed")
                Label("\(unresolved.count)", systemImage: "text.bubble")
                    .foregroundStyle(unresolved.isEmpty ? Color.syMuted : Color.syAmber)
                    .help("Unresolved comments")
                    .accessibilityLabel("\(unresolved.count) unresolved comments")
                if !model!.reviewers.isEmpty {
                    HStack(spacing: 3) {
                        ForEach(model!.reviewers, id: \.login) { ReviewerBadge(login: $0.login, avatar: $0.avatar, state: $0.state) }
                    }
                }
            }
            .font(.syCaption)
            if tab.chat != nil || tab.running {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Send to this session").font(.syCaption.weight(.semibold)).foregroundStyle(Color.syMuted)
                    if let fix {
                        Button {
                            app.claude.send(FixPromptExtractor.wrap(fix, pr: pr, options: FixOptions()), to: tab)
                        } label: {
                            Label("Fix prompt by @\(fix.author)", systemImage: "wand.and.stars")
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    Button {
                        app.claude.send(FixPrompt.build(pr: pr, repo: ref.repo, threads: unresolved, general: FixPrompt.generalFeedback(pr), options: FixOptions()), to: tab)
                    } label: {
                        Label("Unresolved comments (\(unresolved.count))", systemImage: "text.bubble")
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .disabled(unresolved.isEmpty)
                    Button {
                        app.claude.send("Review PR #\(pr.number) (\(pr.url)) and briefly summarize what it does and any problems.", to: tab)
                    } label: {
                        Label("Ask the agent to review this pull request", systemImage: "text.magnifyingglass")
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .tint(.syAgentFill)
                }
                .controlSize(.small)
            }
            if !unresolved.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Unresolved comments").font(.syCaption.weight(.semibold)).foregroundStyle(Color.syMuted)
                    ForEach(unresolved) { th in
                        VStack(alignment: .leading, spacing: 3) {
                            Text("\(th.path)\((th.line ?? th.originalLine).map { ":\($0)" } ?? "")")
                                .font(.syCaption.monospaced()).foregroundStyle(Color.syMuted).lineLimit(1).truncationMode(.head)
                            if let c = th.comments.nodes.first {
                                HStack(alignment: .top, spacing: 5) {
                                    Avatar(url: c.author?.avatarUrl, size: 14)
                                    MarkdownText(text: c.body).font(.syCallout).lineLimit(4)
                                }
                            }
                        }
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .card(radius: 8, fill: .sySunken)
                    }
                }
            }
            DisclosureGroup(isExpanded: $showFiles) {
                VStack(alignment: .leading, spacing: 3) {
                    if let m = model, m.filesLoaded {
                        ForEach(m.files) { f in
                            HStack(spacing: 6) {
                                Text(f.statusLetter).font(.syCaption2.weight(.semibold).monospaced()).foregroundStyle(Color.syMuted)
                                Text(f.id).font(.syCaption.monospaced()).lineLimit(1).truncationMode(.head)
                                Spacer()
                                DiffStat(additions: f.additions, deletions: f.deletions)
                            }
                        }
                    } else {
                        PullYardLoader(size: 28).frame(maxWidth: .infinity)
                    }
                }
                .padding(.top, 4)
            } label: {
                Text("Files changed · \(pr.changedFiles)").font(.syCaption.weight(.semibold))
            }
            .onChange(of: showFiles) { _, open in model?.inspectorFilesVisible = open }
            .onDisappear { model?.inspectorFilesVisible = false }
        }
    }
}

struct AgentBranchMenu: View {
    /// How much of the label to show; the control bar falls back to a
    /// shorter one when the full label doesn't fit its column.
    enum Style { case full, compact, minimal }

    let tab: ClaudeTab
    let pr: (number: Int, url: String)?
    var style: Style = .full
    @Environment(AppModel.self) private var app
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var hover = false
    @State private var open = false
    @State private var query = ""
    @State private var worktrees: [GitWorktreeEntry] = []

    var body: some View {
        Group {
            content
        }
        // Follow the agent when it moves into another worktree of this repo.
        .task(id: tab.chat?.items.count ?? 0) {
            try? await Task.sleep(for: .milliseconds(400))
            await app.claude.followActiveWorktree(tab)
        }
    }

    @ViewBuilder
    private var content: some View {
        let git = tab.git
        if git.isRepo, let branch = git.branch {
            Button { open.toggle() } label: {
                label(branch: branch, git: git)
            }
            .buttonStyle(PYPress())
            .fixedSize()
            .onScrollSafeHover { hover = $0 }
            .help(helpText(branch: branch, git: git))
            .popover(isPresented: $open, arrowEdge: .bottom) { panel(branch: branch, git: git) }
        } else {
            Color.clear.frame(width: 0, height: 0)
        }
    }

    private func helpText(branch: String, git: GitWorkingCopy) -> String {
        var parts = [branch]
        if let worktree = git.worktree { parts.append("worktree " + worktree) }
        if tab.followsOtherWorktree { parts.append("the agent is working here, not in the session folder") }
        if let pr { parts.append("#\(pr.number)") }
        return parts.joined(separator: " · ")
    }

    private func label(branch: String, git: GitWorkingCopy) -> some View {
                HStack(spacing: 5) {
                    Image(systemName: "arrow.triangle.branch").imageScale(.small)
                    if style != .minimal {
                        Text(branch == "HEAD" ? "Detached HEAD" : branch).lineLimit(1).truncationMode(.middle).frame(maxWidth: style == .full ? 240 : 150, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                    }
                    if let worktree = git.worktree {
                        if style != .minimal { Text("·").foregroundStyle(Color.syDim) }
                        Image(systemName: "square.stack.3d.up").imageScale(.small)
                        if style == .full {
                            Text(worktree).lineLimit(1).truncationMode(.middle).frame(maxWidth: 180, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    if let pr, style != .minimal {
                        Text("·").foregroundStyle(Color.syDim)
                        Text(verbatim: "#\(pr.number)")
                    }
                    Image(systemName: "chevron.down").font(glass ? .sy(size: 8.5, weight: .regular) : .syCaption2.weight(.semibold)).foregroundStyle(Color.syDim)
                }
                .modifier(BranchLabelChrome(glass: glass, active: hover || open))
    }

    private var glass: Bool { GlassChrome.isActive(reduceTransparency: reduceTransparency) }

    // MARK: Popover

    private func panel(branch: String, git: GitWorkingCopy) -> some View {
        let working = tab.state == .working
        let others = git.localBranches.filter { $0 != branch }
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        let shown = q.isEmpty ? others : others.filter { $0.lowercased().contains(q) }
        return VStack(alignment: .leading, spacing: 2) {
            Text("Branch")
                .font(.sySubheadline.weight(.medium))
                .foregroundStyle(Color.syDim)
                .padding(.horizontal, 10)
                .padding(.top, 4)
                .padding(.bottom, 2)
            BranchPanelRow(name: branch == "HEAD" ? "Detached HEAD" : branch, detail: git.worktree.map { "worktree · \($0)" } ?? "checked out", current: true) {}
            if worktrees.count > 1 {
                Divider().padding(.vertical, 4)
                HStack {
                    Text("Worktree")
                        .font(.sySubheadline.weight(.medium))
                        .foregroundStyle(Color.syDim)
                    Spacer()
                    Text(working ? "agent is working" : "the agent works where you pick").font(.syCaption2).foregroundStyle(Color.syDim)
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 2)
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(worktrees) { w in
                            let here = ActiveWorktree.standard(w.path) == ActiveWorktree.standard(git.path)
                            BranchPanelRow(icon: w.isMain ? "folder" : "square.stack.3d.up",
                                           name: w.isMain ? "\(w.name) · main checkout" : w.name,
                                           detail: (w.branch ?? "detached HEAD") + " · " + w.path.replacingOccurrences(of: FileManager.default.homeDirectoryForCurrentUser.path, with: "~"),
                                           current: here, disabled: working) {
                                close { app.claude.pinWorktree(tab, to: w) }
                            }
                        }
                    }
                }
                .frame(maxHeight: 200)
                .fixedSize(horizontal: false, vertical: true)
            }
            if others.count > 0 {
                Divider().padding(.vertical, 4)
                HStack {
                    Text("Switch branch")
                        .font(.sySubheadline.weight(.medium))
                        .foregroundStyle(Color.syDim)
                    Spacer()
                    if working { Text("agent is working").font(.syCaption2).foregroundStyle(Color.syDim) }
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 2)
                if others.count > 8 {
                    TextField("Filter branches", text: $query)
                        .glassSheetTextField(height: 26)
                        .controlSize(.small)
                        .padding(.horizontal, 8)
                        .padding(.bottom, 4)
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(shown.prefix(40), id: \.self) { b in
                            BranchPanelRow(name: b, detail: nil, current: false, disabled: working) {
                                close { switchTo(b) }
                            }
                        }
                        if shown.isEmpty {
                            Text("No branch matches").font(.syCaption).foregroundStyle(Color.syMuted).padding(10)
                        }
                    }
                }
                .frame(maxHeight: 260)
                .fixedSize(horizontal: false, vertical: true)
            }
            Divider().padding(.vertical, 4)
            PanelActionRow(icon: "plus", title: "New branch…", disabled: working) { close { newBranch() } }
            if branch != "HEAD" {
                PanelActionRow(icon: "doc.on.doc", title: "Copy branch name") { close { copyToPasteboard(branch) } }
            }
            if let worktree = git.worktree {
                PanelActionRow(icon: "folder", title: "Reveal “\(worktree)” in Finder") {
                    close { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: git.path)]) }
                }
            }
            if tab.followsOtherWorktree {
                PanelActionRow(icon: "arrow.uturn.backward", title: "Show session folder") { close { tab.pinnedWorktree = nil; tab.follow(app.claude.git(for: tab.folder)) } }
            }
            if let pr {
                Divider().padding(.vertical, 4)
                PanelActionRow(icon: "arrow.triangle.pull", title: "Open pull request #\(pr.number)") {
                    close { if let r = GitHubURL.parse(pr.url) { app.section = .prs(.mine); app.open(r) } }
                }
                if !git.changes.isEmpty {
                    PanelActionRow(icon: "arrow.up.circle", title: "Commit and push with agent", disabled: working) {
                        close { app.claude.send(AgentShip.commitPrompt(pr: pr.number), to: tab) }
                    }
                }
            } else if branch != "HEAD", let remote = git.remote {
                Divider().padding(.vertical, 4)
                PanelActionRow(icon: "arrow.triangle.pull", title: remote.kind == .gitlab ? "Open merge request with agent" : "Open pull request with agent", disabled: working) {
                    close { app.claude.send(AgentShip.openPRPrompt(branch: branch, defaultBranch: nil, hasChanges: !git.changes.isEmpty, ahead: git.ahead, remote: remote), to: tab) }
                }
            }
        }
        .padding(6)
        .frame(width: 360)
        .glassSheetRoot()
        .onDisappear { query = "" }
        .task {
            let dir = tab.folder
            worktrees = await Task.detached(priority: .userInitiated) { GitWorktreeEntry.list(in: dir) }.value
        }
    }

    private func close(_ action: @escaping () -> Void) {
        open = false
        DispatchQueue.main.async(execute: action)
    }

    private func switchTo(_ branch: String, create: Bool = false) {
        Task {
            if let error = await tab.git.switchBranch(branch, create: create) {
                let alert = NSAlert()
                alert.messageText = "Couldn’t switch to \(branch)"
                alert.informativeText = error
                alert.runModal()
            }
        }
    }

    private func newBranch() {
        let alert = NSAlert()
        alert.messageText = "New branch"
        alert.informativeText = "Creates the branch from the current HEAD and switches to it."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.placeholderString = "feature/name"
        alert.accessoryView = field
        alert.addButton(withTitle: "Create")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        switchTo(name, create: true)
    }
}

/// Glass off: today's 6pt rounded well. Glass on (mockup `.branch`): a capsule 24 tall,
/// padding 0 9, gap 5, `--inset` fill, muted 12.5pt text.
private struct BranchLabelChrome: ViewModifier {
    let glass: Bool
    let active: Bool
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        if glass {
            let dark = scheme == .dark
            content
                .font(.sy(size: 12.5))
                .foregroundStyle(Color.syMuted)
                .padding(.horizontal, 9)
                .frame(height: 24)
                .background(Capsule().fill(AgentGlass.inset(dark: dark)))
                .overlay { if active { Capsule().fill(AgentGlass.hover(dark: dark)) } }
                .contentShape(Capsule())
        } else {
            content
                .font(.syCallout)
                .foregroundStyle(Color.syMuted)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.syText.opacity(active ? 0.08 : 0.04)))
                .contentShape(Rectangle())
        }
    }
}

private struct BranchPanelRow: View {
    var icon = "arrow.triangle.branch"
    let name: String
    let detail: String?
    let current: Bool
    var disabled = false
    let action: () -> Void
    @State private var hover = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        let glass = GlassChrome.isActive(reduceTransparency: reduceTransparency)
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.syCallout.weight(current ? .semibold : .regular))
                    .foregroundStyle(current ? Color.syAgentAccent : Color.syMuted)
                    .frame(width: 26, height: 26)
                    .background(Circle().fill(current ? Color.syAgentAccent.opacity(0.14) : Color.clear))
                VStack(alignment: .leading, spacing: 1) {
                    Text(name)
                        .font(.syCallout.weight(current ? .semibold : .regular))
                        .foregroundStyle(Color.syText)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let detail {
                        Text(detail).font(.syCaption).foregroundStyle(Color.syMuted).lineLimit(1).truncationMode(.middle)
                    }
                }
                Spacer(minLength: 6)
                if current {
                    Image(systemName: "checkmark").font(.syCaption.weight(.semibold)).foregroundStyle(Color.syAgentAccent).frame(width: 14)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, current ? 6 : 2)
            .background {
                if glass {
                    if current { GlassSelection() } else if hover && !disabled { RoundedRectangle(cornerRadius: 10, style: .continuous).fill(GlassChrome.hoverFill(dark: scheme == .dark)) }
                } else {
                    RoundedRectangle(cornerRadius: 8, style: .continuous).fill(hover && !current && !disabled ? Color.syText.opacity(0.07) : Color.clear)
                }
            }
            .contentShape(Rectangle())
            .opacity(disabled ? 0.45 : 1)
        }
        .buttonStyle(PYPress())
        .disabled(disabled)
        .allowsHitTesting(!current)
        .onScrollSafeHover { hover = $0 }
        .accessibilityAddTraits(current ? [.isSelected] : [])
    }
}

struct Collapsible<Content: View>: View {
    let open: Bool
    @ViewBuilder let content: () -> Content
    @State private var mounted: Bool
    @State private var unmount: DispatchWorkItem?

    init(open: Bool, @ViewBuilder content: @escaping () -> Content) {
        self.open = open
        self.content = content
        _mounted = State(initialValue: open)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if mounted || open { content() }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .frame(height: open ? nil : 0, alignment: .top)
        .clipped()
        .opacity(open ? 1 : 0)
        .onChange(of: open) { _, now in
            unmount?.cancel()
            if now {
                mounted = true
            } else {
                let item = DispatchWorkItem { mounted = false }
                unmount = item
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: item)
            }
        }
    }
}

private struct ClaudeTabChip: View {
    let tab: ClaudeTab
    let selected: Bool
    var pinned = false
    @Environment(AppModel.self) private var app
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorScheme) private var scheme
    @State private var hovering = false

    var body: some View {
        let ws = app.claude
        Group {
            if GlassChrome.isActive(reduceTransparency: reduceTransparency) { glassChip } else { plainChip }
        }
        .contentShape(Rectangle())
        .onTapGesture { ws.selectedTabID = tab.id }
        .simultaneousGesture(TapGesture(count: 2).onEnded { AgentTabMenu.rename(tab, ws: ws) })
        .contextMenu { AgentTabMenu(tab: tab, ws: ws) }
        .onScrollSafeHover { h in withAnimation(.easeOut(duration: Motion.Dur.micro)) { hovering = h } }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(tab.title), \(tab.projectName), \(tab.state.title)")
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { ws.selectedTabID = tab.id }
    }

    private var needsYou: some View {
        Text("Needs you")
            .font(.sy(size: 10, weight: .semibold))
            .foregroundStyle(Color.syCoralInk)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(Capsule().fill(Color.syCoral.opacity(0.14)))
    }

    private func closeButton(glass: Bool) -> some View {
        Button { app.claude.requestClose(tab) } label: {
            Group {
                if glass {
                    // Mockup: a plain 11.5pt regular ✕ in the dim colour.
                    Text(verbatim: "✕").font(.sy(size: 11.5, weight: .regular))
                } else {
                    Image(systemName: "xmark").font(.syCaption2.weight(.semibold))
                }
            }
            .frame(width: glass ? 14 : 16, height: glass ? 14 : 16)
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .foregroundStyle(glass ? Color.syDim : Color.syMuted)
        .opacity(selected || hovering ? 1 : 0)
        .help("Close \(tab.title)")
        .accessibilityLabel("Close \(tab.title)")
    }

    /// Mockup `.tchip`: capsule 30 tall, padding 0 12, gap 8, 12.5pt; inactive is bare muted
    /// text, active is `--sel` with the top highlight and a half-point line, semibold.
    private var glassChip: some View {
        let waiting = tab.state == .waiting
        return HStack(spacing: 8) {
            if pinned {
                Image(systemName: "pin.fill").font(.sy(size: 10)).foregroundStyle(Color.syDim)
            }
            SessionStateGlyph(state: tab.state)
                .frame(width: tab.state == .working || tab.state == .waiting ? 11 : 6, height: 12)
            Text(tab.title)
                .italic(tab.peek)
                .lineLimit(1)
                .frame(maxWidth: 190, alignment: .leading)
                .foregroundStyle(selected ? Color.syText : Color.syMuted)
            AgentAccountChip(profile: tab.profile, compact: true)
            if waiting {
                needsYou
            } else {
                Text(tab.projectName)
                    .font(.sy(size: 11.5))
                    .fontWeight(.regular)
                    .foregroundStyle(Theme.isFleet ? RepoHue.color(for: tab.projectName) : Color.syMuted)
                    .lineLimit(1)
            }
            closeButton(glass: true)
        }
        .font(.sy(size: 12.5, weight: selected ? .semibold : .regular))
        .padding(.horizontal, 12)
        .frame(height: 30)
        .background {
            if selected {
                AgentGlassSelection(shape: Capsule(), outlined: true)
            } else if hovering {
                Capsule().fill(AgentGlass.hover(dark: scheme == .dark))
            }
        }
        .overlay {
            if waiting, !selected { Capsule().strokeBorder(Color.syCoral.opacity(0.4)) }
        }
    }

    private var plainChip: some View {
        let waiting = tab.state == .waiting
        return HStack(spacing: 6) {
            if pinned {
                Image(systemName: "pin.fill").font(.syCaption2).foregroundStyle(Color.syDim)
            }
            SessionStateGlyph(state: tab.state)
            Text(tab.title)
                .italic(tab.peek)
                .lineLimit(1)
                .frame(maxWidth: 180, alignment: .leading)
                .foregroundStyle(selected ? Color.syText : Color.syMuted)
                .fontWeight(selected ? .medium : .regular)
            AgentAccountChip(profile: tab.profile, compact: true)
            if waiting {
                needsYou
            } else {
                Text(tab.projectName).font(.syCaption).foregroundStyle(Color.syDim).lineLimit(1)
            }
            closeButton(glass: false)
        }
        .font(.syCallout)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background {
            RoundedRectangle(cornerRadius: Radius.m)
                .fill(selected ? Color.syRaised : (hovering ? Color.syHover : Color.clear))
                .shadow(color: .black.opacity(selected ? 0.06 : 0), radius: 4, y: 1)
        }
        .overlay {
            RoundedRectangle(cornerRadius: Radius.m)
                .strokeBorder(selected ? Color.syLineStrong : (waiting ? Color.syCoral.opacity(0.4) : Color.clear))
        }
        .overlay(alignment: .bottom) {
            if selected {
                Capsule().fill(Color.syAgentAccent).frame(height: 2).padding(.horizontal, 10).offset(y: 1)
            }
        }
    }
}

struct InspectorEmptyState: View {
    let icon: String
    let title: String
    let message: String

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: icon)
                .font(.syIcon(18))
                .foregroundStyle(Color.syAgentAccent)
                .frame(width: 44, height: 44)
                .background(Circle().fill(Color.syAgentAccent.opacity(0.1)))
                .overlay(Circle().strokeBorder(Color.syAgentAccent.opacity(0.2)))
            Text(title)
                .font(.sy(size: 15, weight: .semibold))
                .foregroundStyle(Color.syText)
            Text(message)
                .font(.syCaption)
                .foregroundStyle(Color.syMuted)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 240)
            HarborWaves().frame(width: 90, height: 12).opacity(0.7)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct AgentAccountChip: View {
    let profile: ClaudeProfile?
    var compact = false

    static func color(for id: String) -> Color {
        let palette: [Color] = [.sySky, .syViolet, .syTeal, .syAmberInk, .syIndigo, .syCoralInk]
        let sum = id.unicodeScalars.reduce(0) { $0 + Int($1.value) }
        return palette[id == ClaudeProfiles.defaultID ? 0 : 1 + sum % (palette.count - 1)]
    }

    var body: some View {
        if ClaudeProfiles.shared.hasSeveral, let profile {
            let tint = Self.color(for: profile.id)
            Text(compact ? profile.initial : profile.label)
                .font(.sy(size: 10, weight: .semibold))
                .foregroundStyle(tint)
                .lineLimit(1)
                .padding(.horizontal, compact ? 5 : 6)
                .padding(.vertical, 1)
                .background(Capsule().fill(tint.opacity(0.14)))
                .help(profile.email.map { "\(profile.label) · \($0)" } ?? profile.label)
                .accessibilityLabel("Account \(profile.label)")
        }
    }
}

struct AgentAccountFilter: View {
    @Environment(AppModel.self) private var app
    var onOpenProject: (ClaudeProfile) -> Void = { _ in }

    var body: some View {
        let ws = app.claude
        HStack(spacing: 4) {
            filterButton(title: "All", id: nil, tint: .syMuted, selected: ws.accountFilter == nil)
            ForEach(ClaudeProfiles.shared.visible) { p in
                filterButton(title: AgentAccountFilter.name(p), id: p.id, tint: AgentAccountChip.color(for: p.id), selected: ws.accountFilter == p.id)
                    .simultaneousGesture(TapGesture(count: 2).onEnded { onOpenProject(p) })
                    .contextMenu {
                        Button("Open Project as \(p.label)…") { onOpenProject(p) }
                        Button("Rename “\(p.label)”…") { AgentRename.account(p) }
                        if p.id != ClaudeProfiles.shared.activeID {
                            Divider()
                            Button("Make Default for New Sessions") { app.switchClaudeProfile(to: p.id) }
                        }
                    }
            }
            Spacer(minLength: 0)
        }
    }

    static func name(_ p: ClaudeProfile) -> String {
        let twins = ClaudeProfiles.shared.visible.filter { $0.label == p.label }.count > 1
        guard twins, let user = p.email?.split(separator: "@").first else { return p.label }
        return "\(p.label) · \(user)"
    }

    private func filterButton(title: String, id: String?, tint: Color, selected: Bool) -> some View {
        Button {
            app.claude.accountFilter = id
            if let id { app.switchClaudeProfile(to: id) }
        } label: {
            HStack(spacing: 4) {
                if id != nil { Circle().fill(tint).frame(width: 6, height: 6) }
                Text(title).lineLimit(1)
            }
            .font(.syCaption.weight(selected ? .semibold : .regular))
            .foregroundStyle(selected ? Color.syText : Color.syMuted)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Capsule().fill(selected ? Color.syRaised : Color.clear))
            .overlay(Capsule().strokeBorder(selected ? Color.syLineStrong : Color.syLine))
            .contentShape(Capsule())
        }
        .buttonStyle(PYPress())
        .help(id == nil ? "Sessions from all accounts" : "Only sessions from \(title). Double-click to open a project as \(title).")
    }
}

extension View {
    /// Drag a tab (in the tab bar or the Open list) onto another to move it there.
    func tabReorder(_ tab: ClaudeTab, ws: ClaudeWorkspace, vertical: Bool) -> some View {
        modifier(TabReorder(tab: tab, ws: ws, vertical: vertical))
    }
}

private struct TabReorder: ViewModifier {
    let tab: ClaudeTab
    let ws: ClaudeWorkspace
    let vertical: Bool
    @State private var targeted = false
    private static let prefix = "pullyard.tab|"

    func body(content: Content) -> some View {
        content
            .draggable(Self.prefix + tab.id.uuidString) {
                Text(tab.title).font(.syCallout).lineLimit(1).padding(.horizontal, 10).padding(.vertical, 5)
                    .background(RoundedRectangle(cornerRadius: 7).fill(Color.syRaised))
            }
            .overlay(alignment: vertical ? .top : .leading) {
                if targeted {
                    Capsule().fill(Color.syAgentAccent)
                        .frame(width: vertical ? nil : 2, height: vertical ? 2 : nil)
                        .offset(x: vertical ? 0 : -3, y: vertical ? -1 : 0)
                        .allowsHitTesting(false)
                }
            }
            .dropDestination(for: String.self) { payloads, _ in
                guard let raw = payloads.first, raw.hasPrefix(Self.prefix),
                      let id = UUID(uuidString: String(raw.dropFirst(Self.prefix.count))) else { return false }
                withAnimation(Motion.smooth) { ws.moveTab(id, onto: tab.id) }
                return true
            } isTargeted: { targeted = $0 }
    }
}

/// Filter-menu actions that can be pinned as one-click buttons in the Projects header.
enum AgentHeaderAction: String, CaseIterable, Identifiable {
    case collapseAll, expandAll, sort, archived

    var id: String { rawValue }

    var menuTitle: String {
        switch self {
        case .collapseAll: return "Collapse All"
        case .expandAll: return "Expand All"
        case .sort: return "Sort A to Z"
        case .archived: return "Show Archived Sessions"
        }
    }

    func title(showArchived: Bool) -> String {
        self == .archived ? (showArchived ? "Hide archived sessions" : "Show archived sessions") : menuTitle
    }

    func symbol(showArchived: Bool) -> String {
        switch self {
        case .collapseAll: return "rectangle.compress.vertical"
        case .expandAll: return "rectangle.expand.vertical"
        case .sort: return "textformat.abc"
        case .archived: return showArchived ? "archivebox.fill" : "archivebox"
        }
    }
}

/// Window title from a background child, so a hidden, kept-alive section doesn't set it.
struct SectionWindowTitle: ViewModifier {
    let title: String
    let subtitle: String
    var gate = SectionGate()

    func body(content: Content) -> some View {
        content.background {
            if !gate.hidden { Color.clear.navigationTitle(title).navigationSubtitle(subtitle) }
        }
    }
}

/// Deletes a chat together with the worktree, simulators and build files it left. Asks first.
struct AgentArchiveButton: View {
    let session: ClaudeSessionInfo?
    let ws: ClaudeWorkspace

    var body: some View {
        let busy = session.flatMap { ws.tab(forSession: $0.id) }.map { [.working, .waiting].contains($0.state) } ?? false
        Button(busy ? "Stop and Archive…" : "Archive…", role: .destructive) { if let session { PipelineCenter.shared.askArchive(session) } }
            .disabled(session.map { PipelineCenter.shared.archivingSessions.contains($0.id) } ?? true)
    }
}
