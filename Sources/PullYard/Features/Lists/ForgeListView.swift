import SwiftUI

enum ForgeListKind: Hashable {
    case pulls(PRFilter)
    case pullsByProject
    case issues(IssueFilter)

    var key: String {
        switch self {
        case .pulls(let f): return "pr-\(f.rawValue)"
        case .pullsByProject: return "pr-grouped"
        case .issues(let f): return "issue-\(f.rawValue)"
        }
    }

    var grouped: Bool { self == .pullsByProject }

    func emptyCopy(_ provider: GitProvider, state: StateFilter) -> EmptyCopy {
        switch self {
        case .pulls(let f): return .prs(f, noun: provider.requestTitle, state: state)
        case .pullsByProject: return .prs(.mine, noun: provider.requestTitle, state: state)
        case .issues(let f): return .issues(f, state: state)
        }
    }

    func title(_ provider: GitProvider) -> String {
        switch self {
        case .pulls(let f): return f.title
        case .pullsByProject: return PRFilter.mine.title
        case .issues(let f): return "Issues: \(f.title)"
        }
    }

    @MainActor
    func fetch(_ forge: ForgeClient, state: StateFilter) async throws -> [SearchItem] {
        switch self {
        case .pulls(let f): return try await forge.pullRequests(f, state: state)
        case .pullsByProject: return try await forge.pullRequests(.mine, state: state)
        case .issues(let f): return try await forge.issues(f, state: state)
        }
    }
}

@Observable
@MainActor
final class ForgeListModel {
    private static var cache: [String: (items: [SearchItem], updated: Date)] = [:]

    static var cachedItems: [SearchItem] {
        cache.values.flatMap(\.items)
    }

    static func resetCache() {
        cache = [:]
    }

    var items: [SearchItem] = []
    var loading = false
    var refreshing = false
    var lastUpdated: Date?
    var error: String?
    private var currentKey = ""
    private var generation = 0
    let rows: RowAppearTracker

    init(rows: RowAppearTracker) {
        self.rows = rows
    }

    func load(_ forge: ForgeClient?, account: String, kind: ForgeListKind, state: StateFilter, silent: Bool = false) async {
        guard let forge else { return }
        let key = "\(account)|\(kind.key)|\(state.rawValue)"
        var switched = false
        if key != currentKey {
            switched = true
            currentKey = key
            error = nil
            if let hit = Self.cache[key] {
                rows.ingest(hit.items.map(\.id), mode: .silent, signatures: hit.items.changeSignatures)
                items = hit.items
                lastUpdated = hit.updated
            } else {
                items = []
                lastUpdated = nil
            }
        }
        generation += 1
        let gen = generation
        if !silent || switched { loading = true }
        refreshing = true
        defer {
            if gen == generation {
                loading = false
                refreshing = false
            }
        }
        do {
            let fresh = try await kind.fetch(forge, state: state)
            guard gen == generation else { return }
            let updated = Date()
            Self.cache[key] = (fresh, updated)
            rows.ingest(fresh.map(\.id), mode: switched && items.isEmpty ? .cascade : .refresh, signatures: fresh.changeSignatures)
            items = fresh
            lastUpdated = updated
            error = nil
        } catch {
            guard gen == generation, !isCancellation(error) else { return }
            self.error = error.localizedDescription
        }
    }
}

struct ForgeListView: View {
    let kind: ForgeListKind
    @Environment(AppModel.self) private var app
    @State private var model: ForgeListModel
    @State private var stateFilter: StateFilter = .open
    @State private var text = ""
    @State private var collapsed: Set<String> = []
    @State private var autoOpened = false

    init(kind: ForgeListKind) {
        self.kind = kind
        _model = State(initialValue: ForgeListModel(rows: .shared("forge|\(kind.key)")))
    }

    private func groups(_ items: [SearchItem]) -> [RepoGroup] {
        var order: [String] = []
        var byRepo: [String: [SearchItem]] = [:]
        for item in items {
            let key = item.repository.nameWithOwner
            if byRepo[key] == nil { order.append(key) }
            byRepo[key, default: []].append(item)
        }
        return order.map { RepoGroup(id: $0, items: byRepo[$0] ?? []) }
    }

    private var visible: [SearchItem] {
        let q = text.trimmingCharacters(in: .whitespaces).lowercased()
        let account = app.cacheAccount
        let focused = model.items.filter { RepoFocus.shared.includes($0.repository.nameWithOwner, account: account) }
        guard !q.isEmpty else { return focused }
        return focused.filter {
            $0.title.lowercased().contains(q) || $0.repository.nameWithOwner.lowercased().contains(q) || ($0.author?.login.lowercased().contains(q) ?? false) || "\($0.number)" == q
        }
    }

    var body: some View {
        let items = visible
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                ListStatePicker(selection: $stateFilter, options: StateFilter.allCases.map { ($0, $0.title) })
                if canGroup {
                    Menu {
                        Toggle("Group by project", isOn: Binding(get: { kind.grouped }, set: { on in
                            app.setGroupsMinePRsByProject(on)
                        }))
                    } label: {
                        if Theme.usesGlass {
                            ListPillLabel(icon: "square.stack", title: kind.grouped ? "Grouped" : "List")
                        } else {
                            PYPillMenuLabel(icon: "square.stack", title: kind.grouped ? "Grouped" : "List")
                        }
                    }
                    .listPillMenuStyle()
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .glassPill()
                    .help(kind.grouped ? "Grouped by project" : "Group by project")
                    .accessibilityLabel("Grouping")
                }
            }
            .padding(.horizontal, Theme.usesGlass ? 2 : 12)
            .padding(.top, 8)
            .padding(.bottom, 6)
            FocusBanner()
            ColumnList(selection: Binding(get: { app.forgeSelection?.id }, set: { id in app.forgeSelection = model.items.first { $0.id == id } }), items: kind.grouped ? groups(items).flatMap { !collapsed.contains($0.id) || !text.isEmpty ? $0.items : [] } : items, value: \.id) {
                if kind.grouped {
                    ForEach(groups(items)) { group in
                        let open = !collapsed.contains(group.id) || !text.isEmpty
                        RepoGroupHeader(group: group, expanded: open) {
                            withAnimation(Motion.quick) { if collapsed.contains(group.id) { collapsed.remove(group.id) } else { collapsed.insert(group.id) } }
                        }
                        if open { ForEach(group.items) { row($0, showRepo: false) } }
                    }
                } else {
                    let multi = multiRepo(items)
                    ForEach(items) { row($0, showRepo: multi) }
                }
                if model.items.count >= ForgeLimits.listCap {
                    Text("Showing the \(ForgeLimits.listCap) most recently updated. Older ones are on \(app.forge?.host ?? "the web").")
                        .font(.syCaption)
                        .foregroundStyle(Color.syMuted)
                        .selectionDisabled()
                }
            }
            .readsNarrowList()
            .opacity(model.loading && !model.items.isEmpty ? 0.55 : 1)
            .animation(.easeOut(duration: 0.15), value: model.loading)
            .overlay(alignment: .top) { LoadingBar(active: model.loading && !model.items.isEmpty) }
            .overlay {
                if model.loading && model.items.isEmpty {
                    SkeletonRows()
                } else if let e = model.error, model.items.isEmpty {
                    ListErrorNote(message: e, centered: true) { await reload() }
                } else if items.isEmpty, !model.loading {
                    let copy = kind.emptyCopy(app.provider, state: stateFilter)
                    ListEmptyNote(title: copy.title, message: copy.message, filter: text.trimmingCharacters(in: .whitespaces)) { text = "" }
                }
            }
            .liveRefresh(updated: model.lastUpdated, refreshing: model.refreshing, error: model.items.isEmpty ? nil : model.error, delta: model.rows.lastDelta) {
                await reload(silent: true)
            }
        }
        .toolbarSearch(text: $text, prompt: "Filter by title, repository or author")
        .columnTitle(kind.title(app.provider), subtitle: subtitle(items))
        .task(id: "\(stateFilter.rawValue)|\(app.account?.id ?? "")") { await reload() }
        .onChange(of: app.refreshTick) { Task { await reload(silent: !model.items.isEmpty) } }
        .onLiveTick { await reload(silent: true) }
    }

    private func row(_ item: SearchItem, showRepo: Bool) -> some View {
        ItemRow(item: item, showRepo: showRepo, numberPrefix: item.isPR ? app.provider.numberPrefix : "#")
            .rowAppear(item.id, model.rows)
            .tag(item.id)
            .glassListRow(selected: app.forgeSelection?.id == item.id) { app.forgeSelection = item }
            .contextMenu { ForgeItemContextMenu(item: item) }
    }

    private func multiRepo(_ items: [SearchItem]) -> Bool {
        guard let first = items.first?.repository.nameWithOwner else { return false }
        return items.contains { $0.repository.nameWithOwner != first }
    }

    private var canGroup: Bool {
        switch kind {
        case .pulls(.mine), .pullsByProject: return true
        default: return false
        }
    }

    private func subtitle(_ items: [SearchItem]) -> String {
        if model.loading && model.items.isEmpty { return "Loading…" }
        if model.error != nil && model.items.isEmpty { return "" }
        let noun: String
        if case .issues = kind { noun = "issue" } else { noun = app.provider.requestTitle }
        var text: String
        switch stateFilter {
        case .open: text = "\(items.count) open"
        case .closed: text = "\(items.count) closed"
        case .all: text = plural(items.count, noun, noun + "s")
        }
        if kind.grouped { text += " · " + plural(groups(items).count, "project", "projects") }
        if model.items.count >= ForgeLimits.listCap { text += " (latest)" }
        return text
    }

    private func reload(silent: Bool = false) async {
        await model.load(app.forge, account: app.account?.id ?? "", kind: kind, state: stateFilter, silent: silent)
        guard !autoOpened, app.forgeSelection == nil, let first = visible.first else { return }
        autoOpened = true
        app.forgeSelection = first
    }
}

struct ForgeItemContextMenu: View {
    let item: SearchItem

    var body: some View {
        Button("Open in Browser") { openInBrowser(item.url) }
        Button("Copy Link") { copyToPasteboard(item.url) }
        if let base = item.baseRefName {
            Button("Copy Target Branch") { copyToPasteboard(base) }
        }
    }
}

struct ForgeDetailColumn: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        @Bindable var app = app
        if let item = app.forgeSelection {
            if item.isPR, app.forgeReviews {
                NavigationStack(path: $app.detailPath) {
                    WindowRootFrame(minWidth: 320, minHeight: 240) {
                        PRDetailView(ref: item.ref)
                            .environment(\.liveFront, app.detailPath.isEmpty)
                    }
                    .navigationDestination(for: Route.self) { route in
                        WindowRootFrame(minWidth: 320, minHeight: 240) { RouteView(route: route) }
                    }
                }
                .environment(\.detailKey, "forge:\(item.id)")
                .id(item.id)
                .transition(.routeSwap)
            } else {
                ForgeItemDetailView(item: item, provider: app.provider, caps: app.forgeCaps).id(item.id).transition(.routeSwap)
                    .environment(\.detailKey, "forge:\(item.id)")
            }
        } else if let line = placeholder {
            QuietDetailPlaceholder(line: line, shortcuts: [("⌘K", "Command palette"), ("⌘/", "Shortcuts")])
        } else {
            Color.clear
        }
    }
}

private extension ForgeDetailColumn {
    var placeholder: String? {
        switch app.section {
        case .notifications?: return "Inbox items open in the browser. Press ↩ or double-click a row."
        case .repos?: return "\(app.provider.repositoriesTitle) open in the browser. Press ↩ or double-click a row."
        default: return nil
        }
    }
}

struct ForgeItemDetailView: View {
    let item: SearchItem
    let provider: GitProvider
    var caps = ForgeCapabilities(pullFilters: [])

    var body: some View {
        PYScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 8) {
                    StateBadge(state: item.visualState)
                    Text("\(item.repository.nameWithOwner)\(item.isPR ? provider.numberPrefix : "#")\(item.number)")
                        .font(.syCallout.monospaced())
                        .foregroundStyle(Color.syMuted)
                        .textSelection(.enabled)
                }
                Text(item.title)
                    .font(.syTitle2.weight(.semibold))
                    .foregroundStyle(Color.syText)
                    .textSelection(.enabled)
                HStack(spacing: 6) {
                    Avatar(url: item.author?.avatarUrl, size: 18)
                    Text(item.author?.login ?? "").fontWeight(.medium)
                    Text("opened \(Fmt.rel(item.createdAt)) · updated \(Fmt.rel(item.updatedAt))").foregroundStyle(Color.syMuted)
                }
                .font(.syCallout)
                if let base = item.baseRefName {
                    Label("into \(base)", systemImage: "arrow.triangle.merge")
                        .font(.syCallout)
                        .foregroundStyle(Color.syMuted)
                        .textSelection(.enabled)
                }
                if let labels = item.labels?.nodes, !labels.isEmpty {
                    HStack(spacing: 4) { ForEach(labels.prefix(8), id: \.name) { LabelChip(label: $0) } }
                }
                HStack {
                    Button {
                        openInBrowser(item.url)
                    } label: {
                        Label("Open in browser", systemImage: "safari")
                    }
                    .pyGlassButton(prominent: true)
                    Button("Copy link") { copyToPasteboard(item.url) }
                        .pyGlassButton()
                }
                .controlSize(.large)
                .padding(.top, 4)
                if !item.isPR || caps.pullRequestReview != .supported {
                    Label(item.isPR ? prNotice : "Comments for \(provider.title) issues are coming in a later version. Open the issue in the browser to reply.", systemImage: "info.circle")
                        .font(.syCallout)
                        .foregroundStyle(Color.syMuted)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .pyCardSurface(radius: 12)
                }
            }
            .padding(24)
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background { PYBackdrop(tints: [item.visualState.color, .syAccent], base: .clear, strength: 1.2).equatable() }
        .detailTitle(item.title, subtitle: "\(item.repository.nameWithOwner)\(item.isPR ? provider.numberPrefix : "#")\(item.number)")
    }
}

private extension ForgeItemDetailView {
    var prNotice: String {
        let review = "Changed files, comments and review for \(provider.title) are coming in a later version."
        let merge = caps.mergeRequirements == .supported ? "" : " Merge requirements aren’t available for \(provider.title) yet."
        return review + merge + " Open the \(provider.requestTitle) in the browser to review it."
    }
}

struct ForgeUnavailableView: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        VStack(spacing: 10) {
            IconTile(systemImage: app.provider.icon, color: .syDim, size: 40)
            Text("Not available for \(app.provider.title) yet").foregroundStyle(Color.syMuted)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
