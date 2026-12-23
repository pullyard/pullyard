import AppKit
import SwiftUI

enum StateFilter: String, CaseIterable, Identifiable {
    case open, closed, all
    var id: String { rawValue }

    var title: String {
        switch self {
        case .open: return "Open"
        case .closed: return "Closed"
        case .all: return "All"
        }
    }

    var query: String {
        switch self {
        case .open: return "is:open"
        case .closed: return "is:closed"
        case .all: return ""
        }
    }
}

enum ListDensity: String, CaseIterable, Identifiable {
    case compact, standard, roomy
    static let key = "list.density"
    static let defaultValue: ListDensity = .standard
    var id: String { rawValue }

    var title: String {
        switch self {
        case .compact: return "Compact"
        case .standard: return "Standard"
        case .roomy: return "Roomy"
        }
    }
}

enum ListSort: String, CaseIterable, Identifiable {
    case updated, created, comments
    var id: String { rawValue }

    var short: String {
        switch self {
        case .updated: return "Updated"
        case .created: return "Newest"
        case .comments: return "Comments"
        }
    }

    var title: String {
        switch self {
        case .updated: return "Recently updated"
        case .created: return "Newest"
        case .comments: return "Most commented"
        }
    }

    var query: String {
        switch self {
        case .updated: return "sort:updated-desc"
        case .created: return "sort:created-desc"
        case .comments: return "sort:comments-desc"
        }
    }
}

@MainActor
enum ListFilterMemory {
    static var text: [String: String] = [:]
}

struct EmptyCopy {
    let title: String
    let message: String

    static func prs(_ filter: PRFilter, noun: String = "pull request", state: StateFilter = .open) -> EmptyCopy {
        let nouns = "\(noun)s"
        let lead = nouns.prefix(1).uppercased() + nouns.dropFirst()
        let message: String
        switch filter {
        case .reviewRequested: message = "When someone requests your review, it shows up here."
        case .mine: message = "\(lead) you open show up here."
        case .assigned: message = "\(lead) assigned to you show up here."
        case .mentioned: message = "\(lead) that mention you show up here."
        case .reviewed: message = "\(lead) you’ve reviewed show up here."
        }
        if state == .closed { return EmptyCopy(title: "No closed \(nouns)", message: message) }
        switch filter {
        case .reviewRequested: return EmptyCopy(title: "No review requests", message: message)
        case .mine: return EmptyCopy(title: state == .open ? "No open \(nouns)" : "No \(nouns) yet", message: message)
        case .assigned: return EmptyCopy(title: "Nothing assigned to you", message: message)
        case .mentioned: return EmptyCopy(title: "No mentions", message: message)
        case .reviewed: return EmptyCopy(title: "Nothing reviewed yet", message: message)
        }
    }

    static func issues(_ filter: IssueFilter, state: StateFilter = .open) -> EmptyCopy {
        let message: String
        switch filter {
        case .assigned: message = "Issues assigned to you show up here."
        case .mine: message = "Issues you open show up here."
        case .mentioned: message = "Issues that mention you show up here."
        }
        if state == .closed { return EmptyCopy(title: "No closed issues", message: message) }
        switch filter {
        case .assigned: return EmptyCopy(title: "No issues assigned to you", message: message)
        case .mine: return EmptyCopy(title: state == .open ? "No open issues" : "No issues yet", message: message)
        case .mentioned: return EmptyCopy(title: "No mentions", message: message)
        }
    }

    static func search(kind: String, baseQuery: String, state: StateFilter) -> EmptyCopy {
        if kind == "issue", let f = IssueFilter.allCases.first(where: { $0.query == baseQuery }) { return issues(f, state: state) }
        if kind == "pr", let f = PRFilter.allCases.first(where: { $0.query == baseQuery }) { return prs(f, state: state) }
        let noun = kind == "issue" ? "issues" : "pull requests"
        return EmptyCopy(title: state == .all ? "No \(noun)" : "No \(state.title.lowercased()) \(noun)", message: "Matching \(noun) show up here.")
    }
}

extension Notification.Name {
    /// A pull request turned out to be merged or closed; the object is its URL (`SearchItem.id`).
    static let pullRequestLeftOpen = Notification.Name("PullYard.pullRequestLeftOpen")
}

@Observable
@MainActor
final class SearchListModel {
    private struct Snapshot: Codable {
        let items: [SearchItem]
        let total: Int
        let cursor: String?
        let hasMore: Bool
        let updated: Date
    }

    private static var cache: [String: Snapshot] = [:]

    static var cachedItems: [SearchItem] {
        cache.values.flatMap(\.items)
    }

    static func resetCache() {
        cache = [:]
    }

    var items: [SearchItem] = []
    var total = 0
    var loading = false
    var refreshing = false
    var showingCached = false
    var checkingCache = false
    var lastUpdated: Date?
    var error: String?
    private var cursor: String?
    private var hasMore = false
    private(set) var loadingMore = false
    private(set) var loadMoreError: String?
    private var currentQuery = ""
    /// The server's own count at the last refresh, before items it wrongly calls open are dropped.
    private var serverTotal = 0
    private var currentKey = ""
    private var generation = 0
    let rows: RowAppearTracker

    init(rows: RowAppearTracker) {
        self.rows = rows
    }

    func load(api: GitHubAPI?, account: String?, query: String, silent: Bool = false, typing: Bool = false, persist: Bool = false) async {
        loadMoreError = nil
        guard let api else { return }
        var switched = false
        var cached = false
        let key = "\(account ?? "")|\(query)"
        let diskKey = "search|\(query)"
        if key != currentKey {
            switched = true
            currentQuery = query
            currentKey = key
            error = nil
            if let snap = Self.cache[key] {
                cached = true
                apply(snap, mode: .silent)
            } else {
                items = []
                total = 0
                lastUpdated = nil
                serverTotal = 0
            }
        }
        showingCached = cached
        generation += 1
        let gen = generation
        if !silent || switched { loading = true }
        refreshing = true
        async let fetched = api.search(query)
        if switched, !cached, persist {
            checkingCache = true
            let snap = await ListCache.load(Snapshot.self, account: account, key: diskKey)?.value
            checkingCache = false
            guard gen == generation else { return }
            if let snap {
                cached = true
                showingCached = true
                apply(snap, mode: .silent)
            }
        }
        do {
            let r = try await fetched
            guard gen == generation else { return }
            let firstPage = Self.live(r.nodes, query: query)
            var merged = firstPage
            var nextCursor = r.pageInfo?.endCursor
            var more = r.pageInfo?.hasNextPage ?? false
            // Later pages were loaded by scrolling. When the server has no next page any more,
            // the first page is the whole list and whatever else we hold has left it.
            if !switched, more, items.count > r.nodes.count {
                if r.issueCount < serverTotal {
                    // Something left the list, maybe from a later page: load those pages again.
                    let wanted = items.count
                    while more, merged.count < wanted, let after = nextCursor {
                        let page = try await api.search(query, after: after)
                        guard gen == generation else { return }
                        let known = Set(merged.map(\.id))
                        merged += Self.live(page.nodes, query: query).filter { !known.contains($0.id) }
                        nextCursor = page.pageInfo?.endCursor
                        more = page.pageInfo?.hasNextPage ?? false
                    }
                } else {
                    let fresh = Set(r.nodes.map(\.id))
                    merged += items.dropFirst(r.nodes.count).filter { !fresh.contains($0.id) }
                    nextCursor = cursor
                    more = hasMore
                }
            }
            serverTotal = r.issueCount
            let total = max(0, r.issueCount - (r.nodes.count - firstPage.count))
            let snap = Snapshot(items: merged, total: total, cursor: nextCursor, hasMore: more, updated: Date())
            Self.cache[key] = snap
            if persist {
                let first = Snapshot(items: firstPage, total: total, cursor: r.pageInfo?.endCursor, hasMore: r.pageInfo?.hasNextPage ?? false, updated: snap.updated)
                ListCache.save(first, account: account, key: diskKey)
            }
            apply(snap, mode: typing ? .silent : (switched && !cached ? .cascade : .refresh))
            error = nil
            loading = false
            refreshing = false
            showingCached = false
        } catch {
            guard gen == generation else { return }
            loading = false
            refreshing = false
            showingCached = false
            if isCancellation(error) { return }
            self.error = error.localizedDescription
        }
    }

    /// GitHub's search index lags a few minutes behind a merge or close, so an `is:open` search
    /// still returns the item, but with its real state. Drop those.
    static func live(_ nodes: [SearchItem], query: String) -> [SearchItem] {
        guard isOpenOnly(query) else { return nodes }
        return nodes.filter(\.isOpen)
    }

    private static func isOpenOnly(_ query: String) -> Bool {
        query.split(separator: " ").contains("is:open")
    }

    /// Removes a pull request that was just merged or closed from every cached open list.
    static func forgetOpen(_ id: String) {
        for (key, snap) in cache where isOpenOnly(key) && snap.items.contains(where: { $0.id == id }) {
            cache[key] = Snapshot(items: snap.items.filter { $0.id != id }, total: max(0, snap.total - 1), cursor: snap.cursor, hasMore: snap.hasMore, updated: snap.updated)
        }
    }

    /// The same for the list on screen, without waiting for the next refresh.
    func dropClosed(_ id: String) {
        guard Self.isOpenOnly(currentQuery), items.contains(where: { $0.id == id }) else { return }
        items.removeAll { $0.id == id }
        total = max(0, total - 1)
    }

    private func apply(_ snap: Snapshot, mode: RowAppearMode) {
        loadMoreError = nil
        rows.ingest(snap.items.map(\.id), mode: mode, signatures: snap.items.changeSignatures)
        items = snap.items
        total = snap.total
        cursor = snap.cursor
        hasMore = snap.hasMore
        lastUpdated = snap.updated
    }

    func loadMore(api: GitHubAPI?) async {
        if !hasMore { loadMoreError = nil }
        guard let api, hasMore, !loadingMore, let cursor else { return }
        let query = currentQuery
        let key = currentKey
        loadingMore = true
        loadMoreError = nil
        defer { loadingMore = false }
        let fetched: (nodes: [SearchItem], pageInfo: PageInfo?)
        do {
            let r = try await api.search(query, after: cursor)
            fetched = (r.nodes, r.pageInfo)
        } catch {
            if !isCancellation(error), key == currentKey { loadMoreError = error.localizedDescription }
            return
        }
        if key == currentKey {
            let r = fetched
            let known = Set(items.map(\.id))
            let added = Self.live(r.nodes, query: query).filter { !known.contains($0.id) }
            rows.ingest(added.map(\.id), mode: .append)
            items += added
            self.cursor = r.pageInfo?.endCursor
            hasMore = r.pageInfo?.hasNextPage ?? false
            Self.cache[key] = Snapshot(items: items, total: total, cursor: self.cursor, hasMore: hasMore, updated: lastUpdated ?? Date())
        }
    }

    func loadAll(api: GitHubAPI?, limit: Int = 400) async {
        while hasMore, items.count < limit, !Task.isCancelled {
            let before = items.count
            await loadMore(api: api)
            if items.count == before { return }
        }
    }

    var hasMorePages: Bool { hasMore }

    var groups: [RepoGroup] {
        var order: [String] = []
        var byRepo: [String: [SearchItem]] = [:]
        for item in items {
            let key = item.repository.nameWithOwner
            if byRepo[key] == nil { order.append(key) }
            byRepo[key, default: []].append(item)
        }
        return order.map { RepoGroup(id: $0, items: byRepo[$0] ?? []) }
    }
}

struct RepoGroup: Identifiable {
    let id: String
    let items: [SearchItem]

    var owner: String { id.split(separator: "/").first.map(String.init) ?? "" }
    var name: String { id.split(separator: "/").last.map(String.init) ?? id }
}

struct LoadingBar: View {
    let active: Bool

    var body: some View {
        ZStack {
            if active {
                WakeBar().transition(.opacity)
            }
        }
        .frame(height: 4)
        .clipped()
    }
}

struct WakeBar: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        WakeBarLayer(animated: !reduceMotion)
            .frame(height: 2)
            .frame(maxHeight: .infinity, alignment: .center)
            .accessibilityLabel("Loading")
    }
}

private struct WakeBarLayer: NSViewRepresentable {
    let animated: Bool

    func makeNSView(context: Context) -> WakeBarView { WakeBarView() }

    func updateNSView(_ view: WakeBarView, context: Context) {
        view.animated = animated
    }
}

final class WakeBarView: NSView {
    private let bar = CAGradientLayer()
    private var laidOutWidth: CGFloat = -1
    var animated = true {
        didSet { if animated != oldValue { laidOutWidth = -1; needsLayout = true } }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        bar.startPoint = CGPoint(x: 0, y: 0.5)
        bar.endPoint = CGPoint(x: 1, y: 0.5)
        bar.cornerRadius = 1
        layer?.addSublayer(bar)
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        laidOutWidth = -1
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        guard w > 0, w != laidOutWidth else { return }
        laidOutWidth = w
        applyColors()
        let span = max(60, w * 0.32)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        bar.removeAllAnimations()
        bar.bounds = CGRect(x: 0, y: 0, width: animated ? span : w, height: bounds.height)
        bar.position = CGPoint(x: w / 2, y: bounds.midY)
        CATransaction.commit()
        guard animated else { return }
        let move = CABasicAnimation(keyPath: "position.x")
        move.fromValue = -span / 2
        move.toValue = w + span / 2
        move.duration = 1.4
        move.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        move.repeatCount = .infinity
        bar.add(move, forKey: "sweep")
    }

    private func applyColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let wake = NSColor.syWake
            bar.colors = [wake.withAlphaComponent(0).cgColor, wake.cgColor, wake.withAlphaComponent(0).cgColor]
        }
    }
}

struct SearchListView: View {
    let title: String
    let kind: String
    let baseQuery: String
    let grouped: Bool
    /// The base query names its own repo, so the sidebar's repo focus must not widen it.
    var ignoresFocus = false
    @Environment(AppModel.self) private var app
    @State private var model: SearchListModel
    @AppStorage private var stateFilter: StateFilter
    @AppStorage private var sort: ListSort
    @State private var text: String
    @State private var loadedText = ""
    @State private var collapsed: Set<String> = []
    @AppStorage(ListDensity.key) private var density: ListDensity = ListDensity.defaultValue
    @State private var showSnoozed = false
    @State private var autoOpened = false
    @State private var showSyntax = false
    private let memoryKey: String

    init(title: String, kind: String, baseQuery: String, grouped: Bool = false, ignoresFocus: Bool = false) {
        self.ignoresFocus = ignoresFocus
        self.title = title
        self.kind = kind
        self.baseQuery = baseQuery
        self.grouped = grouped
        let key = "search|\(kind)|\(baseQuery)\(grouped ? "|grouped" : "")"
        memoryKey = key
        _model = State(initialValue: SearchListModel(rows: .shared(key)))
        _stateFilter = AppStorage(wrappedValue: .open, "list.state.\(kind)")
        _sort = AppStorage(wrappedValue: .updated, "list.sort.\(kind)")
        _text = State(initialValue: ListFilterMemory.text[key] ?? "")
    }

    private var query: String {
        [baseQuery, "is:\(kind)", stateFilter.query, "archived:false", ignoresFocus ? "" : RepoFocus.shared.query(app.cacheAccount), sort.query, text]
            .filter { !$0.isEmpty }.joined(separator: " ")
    }

    var body: some View {
        @Bindable var app = app
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                ListStatePicker(selection: $stateFilter, options: StateFilter.allCases.map { ($0, $0.title) }, tint: Color.sySlateFill)
                Menu {
                    Picker("Sort by", selection: $sort) {
                        ForEach(ListSort.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.inline)
                    Divider()
                    Picker("Density", selection: $density) {
                        ForEach(ListDensity.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.inline)
                    if canGroupByProject {
                        Divider()
                        Toggle("Group by project", isOn: Binding(get: { grouped }, set: { on in
                            app.setGroupsMinePRsByProject(on)
                        }))
                    }
                } label: {
                    if GlassSegmented<Int>.isActive {
                        ListPillLabel(icon: "arrow.up.arrow.down", title: sort.short)
                    } else {
                        PYPillMenuLabel(icon: "arrow.up.arrow.down", title: sort.short)
                    }
                }
                .listPillMenuStyle()
                .menuIndicator(.hidden)
                .fixedSize()
                .glassPill()
                .help("Sort: \(sort.title) · Density: \(density.title)\(grouped ? " · Grouped by project" : "")")
                .accessibilityLabel("Sort")
                .accessibilityValue(sort.title)
                Button { showSyntax.toggle() } label: {
                    if GlassSegmented<Int>.isActive {
                        Image(systemName: "questionmark")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Color.syMuted)
                            .frame(width: 26)
                            .glassPill(height: 26, horizontal: 0)
                    } else {
                        Image(systemName: "questionmark.circle")
                            .font(.syIcon(12, weight: .regular))
                            .foregroundStyle(Color.syMuted)
                    }
                }
                .buttonStyle(.borderless)
                .help("Filter syntax")
                .accessibilityLabel("Filter syntax")
                .popover(isPresented: $showSyntax, arrowEdge: .bottom) { FilterSyntaxHelp(kind: kind) }
            }
            .padding(.horizontal, Theme.usesGlass ? 2 : 12)
            .padding(.top, 8)
            .padding(.bottom, 6)
            if !ignoresFocus { FocusBanner() }
            ColumnList(selection: Binding(get: { app.detailRoot }, set: { app.select($0) }), items: listedItems, value: \.route) {
                if grouped {
                    ForEach(model.groups) { group in
                        let open = !collapsed.contains(group.id) || !text.isEmpty
                        RepoGroupHeader(group: group, expanded: open) {
                            withAnimation(Motion.quick) { if collapsed.contains(group.id) { collapsed.remove(group.id) } else { collapsed.insert(group.id) } }
                        }
                        if open {
                            ForEach(group.items) { row($0, showRepo: false) }
                        }
                    }
                } else {
                    let queue = QueueStore.shared
                    let active = model.items.filter { queue.snoozedUntil($0.ref) == nil }
                    let sleeping = model.items.filter { queue.snoozedUntil($0.ref) != nil }
                    let multi = multiRepo
                    ForEach(active) { row($0, showRepo: multi) }
                    if !sleeping.isEmpty {
                        Button { withAnimation(Motion.quick) { showSnoozed.toggle() } } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "chevron.right").rotationEffect(.degrees(showSnoozed ? 90 : 0))
                                Label("Snoozed · \(sleeping.count)", systemImage: "moon.zzz")
                                Spacer(minLength: 0)
                            }
                            .font(.syCaption.weight(.semibold))
                            .foregroundStyle(Color.syMuted)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityValue(showSnoozed ? "Expanded" : "Collapsed")
                        .listRowSeparator(.hidden)
                        .selectionDisabled()
                        if showSnoozed { ForEach(sleeping) { row($0, showRepo: multi).opacity(0.7) } }
                    }
                }
                if let e = model.loadMoreError {
                    LoadMoreErrorRow(message: e) {
                        await model.loadMore(api: app.api)
                        if grouped { await model.loadAll(api: app.api) }
                    }
                    .listRowSeparator(.hidden)
                } else if model.loadingMore {
                    LoadingMoreRow().listRowSeparator(.hidden)
                } else if grouped, model.hasMorePages, !model.loading {
                    Button("Showing \(model.items.count) of \(model.total) — load more") { Task { await model.loadAll(api: app.api, limit: model.items.count + 400) } }
                        .buttonStyle(.link)
                        .font(.syCaption)
                        .listRowSeparator(.hidden)
                }
            }
            .onKeyPress(characters: CharacterSet(charactersIn: "jk")) { press in
                step(press.characters == "j" ? 1 : -1)
                return .handled
            }
            .readsNarrowList()
            .opacity(model.loading && !model.showingCached && !model.items.isEmpty ? 0.55 : 1)
            .animation(.easeOut(duration: 0.15), value: model.loading)
            .overlay(alignment: .top) { LoadingBar(active: model.loading && !model.showingCached && !model.items.isEmpty) }
            .overlay {
                if model.loading && !model.checkingCache && model.items.isEmpty {
                    SkeletonRows()
                } else if let e = model.error, model.items.isEmpty {
                    ListErrorNote(message: e, centered: true) { await reload() }
                } else if model.items.isEmpty, !model.loading {
                    let copy = EmptyCopy.search(kind: kind, baseQuery: baseQuery, state: stateFilter)
                    ListEmptyNote(title: copy.title, message: copy.message, filter: text.trimmingCharacters(in: .whitespaces)) { text = "" }
                }
            }
            .liveRefresh(updated: model.lastUpdated, refreshing: model.refreshing, error: model.items.isEmpty ? nil : model.error, delta: model.rows.lastDelta) {
                await reload(silent: true)
            }
        }
        .toolbarSearch(text: $text, prompt: kind == "issue" ? "Filter issues" : "Filter pull requests")
        .columnTitle(title, subtitle: subtitle)
        .task(id: "\(query)|\(app.cacheAccount ?? "")|\(app.api != nil)") {
            if !text.isEmpty { try? await Task.sleep(nanoseconds: 350_000_000) }
            guard !Task.isCancelled else { return }
            let typing = text != loadedText
            loadedText = text
            await reload(typing: typing)
        }
        .onChange(of: app.refreshTick) { Task { await reload(silent: !model.items.isEmpty) } }
        .onChange(of: text) { _, value in ListFilterMemory.text[memoryKey] = value.isEmpty ? nil : value }
        .onLiveTick { await reload(silent: true) }
        .onReceive(NotificationCenter.default.publisher(for: .pullRequestLeftOpen)) { note in
            guard let id = note.object as? String else { return }
            withAnimation(Motion.quick) { model.dropClosed(id) }
        }
    }

    private var multiRepo: Bool {
        guard let first = model.items.first?.repository.nameWithOwner else { return false }
        return model.items.contains { $0.repository.nameWithOwner != first }
    }

    private var canGroupByProject: Bool {
        kind == "pr" && baseQuery == PRFilter.mine.query && !ignoresFocus
    }

    private var subtitle: String {
        if model.loading && model.items.isEmpty { return "Loading…" }
        if model.error != nil && model.items.isEmpty { return "" }
        let count: String
        switch stateFilter {
        case .open: count = "\(model.total) open"
        case .closed: count = "\(model.total) closed"
        case .all: count = kind == "issue" ? plural(model.total, "issue", "issues") : plural(model.total, "pull request", "pull requests")
        }
        if grouped { return "\(count) · \(plural(model.groups.count, "project", "projects"))" }
        return count
    }

    private func autoOpenFirst() {
        guard !autoOpened, app.detailRoot == nil else { return }
        let queue = QueueStore.shared
        let items = visibleItems
        guard let first = items.first(where: { queue.snoozedUntil($0.ref) == nil }) ?? items.first else { return }
        autoOpened = true
        app.detailRoot = first.route
    }

    private func row(_ item: SearchItem, showRepo: Bool) -> some View {
        ItemRow(item: item, showRepo: showRepo, toFix: app.unresolvedCount(item))
            .rowAppear(item.id, model.rows)
            .tag(item.route)
            .glassListRow(selected: app.detailRoot == item.route, rail: Theme.isSignals ? item.signal(toFix: app.unresolvedCount(item)) : nil) { app.select(item.route) }
            .onAppear {
                if !grouped, item.id == model.items.last?.id { Task { await model.loadMore(api: app.api) } }
            }
            .contextMenu { ItemContextMenu(item: item) }
    }

    /// The rows on screen, top to bottom.
    private var listedItems: [SearchItem] {
        guard !grouped else { return visibleItems }
        let queue = QueueStore.shared
        let active = model.items.filter { queue.snoozedUntil($0.ref) == nil }
        return showSnoozed ? active + model.items.filter { queue.snoozedUntil($0.ref) != nil } : active
    }

    private var visibleItems: [SearchItem] {
        guard grouped else { return model.items }
        return model.groups.flatMap { !collapsed.contains($0.id) || !text.isEmpty ? $0.items : [] }
    }

    private func step(_ delta: Int) {
        let items = listedItems
        guard !items.isEmpty else { return }
        let index = items.firstIndex { $0.route == app.detailRoot }
        let next = index.map { min(items.count - 1, max(0, $0 + delta)) } ?? (delta > 0 ? 0 : items.count - 1)
        app.select(items[next].route)
    }

    private func reload(silent: Bool = false, typing: Bool = false) async {
        await model.load(api: app.api, account: app.cacheAccount, query: query, silent: silent, typing: typing, persist: text.isEmpty)
        if grouped { await model.loadAll(api: app.api) }
        autoOpenFirst()
    }
}

struct FilterSyntaxHelp: View {
    let kind: String

    private var rows: [(String, String)] {
        var out: [(String, String)] = [
            ("text", "Words in the title or body"),
            ("repo:org/name", "One repository"),
            ("org:name", "One organization"),
            ("label:bug", "Has a label"),
            ("author:login", "Opened by someone"),
            ("-label:wip", "Excludes a match"),
        ]
        if kind == "pr" {
            out += [("is:draft", "Draft pull requests"), ("review:approved", "Approved"), ("status:failure", "Failing checks")]
        }
        return out
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Filter syntax")
                .font(.syCallout.weight(.semibold))
                .foregroundStyle(Color.syText)
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 5) {
                ForEach(rows, id: \.0) { row in
                    GridRow {
                        Text(row.0).font(.syCaption.monospaced()).foregroundStyle(Color.syText)
                        Text(row.1).font(.syCaption).foregroundStyle(Color.syMuted)
                    }
                }
            }
            Text("Combine terms with spaces.")
                .font(.syCaption)
                .foregroundStyle(Color.syDim)
        }
        .padding(14)
        .frame(width: 300, alignment: .leading)
        .glassSheetRoot()
    }
}

struct LoadingMoreRow: View {
    var body: some View {
        HStack(spacing: Space.s) {
            PYLoader(size: 16)
            Text("Loading more…").font(.syCaption).foregroundStyle(Color.syMuted)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, Space.s)
        .accessibilityElement(children: .combine)
    }
}

struct LoadMoreErrorRow: View {
    let message: String
    let retry: () async -> Void
    @State private var retrying = false

    var body: some View {
        HStack(spacing: Space.m) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Color.syAmber).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text("Couldn’t load more results").font(.syCallout.weight(.medium)).foregroundStyle(Color.syText)
                Text(message).font(.syCaption).foregroundStyle(Color.syMuted).lineLimit(2)
            }
            Spacer(minLength: Space.s)
            Button(retrying ? "Retrying…" : "Retry") {
                retrying = true
                Task {
                    await retry()
                    retrying = false
                }
            }
            .controlSize(.small)
            .disabled(retrying)
        }
        .padding(.vertical, Space.s)
        .accessibilityElement(children: .combine)
    }
}

struct RepoGroupHeader: View {
    let group: RepoGroup
    let expanded: Bool
    let onToggle: () -> Void
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        let drawn = GlassChrome.isActive(reduceTransparency: reduceTransparency)
        HStack(spacing: 7) {
            Image(systemName: "chevron.right")
                .font(.syCaption2.weight(.semibold))
                .foregroundStyle(Color.syDim)
                .rotationEffect(.degrees(expanded ? 90 : 0))
                .frame(width: 10)
            if Theme.isFleet { RepoSwatch(repo: group.id) }
            Text(group.name)
                .font(.sySubheadline.weight(.semibold))
                .foregroundStyle(Theme.isFleet ? RepoHue.color(for: group.id) : Color.syMuted)
                .lineLimit(1)
                .layoutPriority(1)
            Text(group.owner)
                .font(.syCaption)
                .foregroundStyle(Color.syDim)
                .lineLimit(1)
            Spacer(minLength: 6)
            Text("\(group.items.count)")
                .countTransition(group.items.count)
                .font(.syCaption.monospacedDigit().weight(.semibold))
                .foregroundStyle(Color.syMuted)
        }
        .padding(drawn ? EdgeInsets(top: 14, leading: 12, bottom: 6, trailing: 12) : EdgeInsets())
        .contentShape(Rectangle())
        .onTapGesture(perform: onToggle)
        .textCase(nil)
        .help(group.id)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityValue(expanded ? "Expanded" : "Collapsed")
        .listRowInsets(EdgeInsets(top: 16, leading: 14, bottom: 6, trailing: 24))
        .listRowBackground(RepoGroupHeaderBackground())
        .listRowSeparator(.hidden)
        .selectionDisabled()
    }
}

private struct RepoGroupHeaderBackground: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        if GlassChrome.isActive(reduceTransparency: reduceTransparency) {
            // Glass: bare on the backdrop like the sessions list's project headers.
            Color.clear
        } else if Theme.isBrand {
            ZStack(alignment: .bottom) {
                Color.syList
                Rectangle()
                    .fill(Color.syLine)
                    .frame(height: 1)
                    .padding(.horizontal, 6)
            }
        } else {
            Color.clear
        }
    }
}

struct ItemContextMenu: View {
    let item: SearchItem
    @Environment(AppModel.self) private var app

    var body: some View {
        let queue = QueueStore.shared
        if let until = queue.snoozedUntil(item.ref) {
            Button("Wake Up (Snoozed Until \(until.formatted(date: .abbreviated, time: .shortened)))") { queue.wake(item.ref) }
        } else {
            Menu("Snooze") {
                ForEach(QueueStore.presets(), id: \.title) { preset in
                    Button(preset.title) {
                        queue.snooze(item.ref, until: preset.date)
                        app.showToast("Snoozed \(ShortLink.make(item.ref))", action: ToastAction(title: "Undo") { queue.wake(item.ref) })
                    }
                }
            }
        }
        Button("Mark as Seen") { queue.markSeen(item.ref) }
            .disabled(!queue.hasNews(item))
        Divider()
        OpenItemInWindowButton(route: item.route)
        Button("Open in Browser") { openInBrowser(item.url) }
        Button("Copy Link") { copyToPasteboard(item.url) }
        Button("Copy Short Link") { app.copyShortLink(item.ref) }
        if item.isPR {
            Button("Copy “gh pr checkout”") { copyToPasteboard("gh pr checkout \(item.number) -R \(item.repository.nameWithOwner)") }
        }
    }
}

extension SearchItem {
    func signal(toFix: Int?) -> Color? {
        guard isPR, visualState == .open || visualState == .draft else { return nil }
        if ciState == "FAILURE" || ciState == "ERROR" { return .syRed }
        if reviewDecision == "CHANGES_REQUESTED" || (toFix ?? 0) > 0 { return .syAmber }
        if reviewDecision == "APPROVED" && ciState == "SUCCESS" { return .syGreen }
        if ciState == "PENDING" || ciState == "EXPECTED" { return .syAccent }
        return nil
    }
}

struct ItemRow: View {
    let item: SearchItem
    var showRepo = true
    var numberPrefix = "#"
    var toFix: Int?
    @AppStorage(ListDensity.key) private var density: ListDensity = ListDensity.defaultValue
    @Environment(\.narrowList) private var narrow

    private var news: Bool { QueueStore.shared.hasNews(item) }

    private var newsDot: some View {
        Circle()
            .fill(Color.syAccent)
            .frame(width: 7, height: 7)
            .overlay(Circle().strokeBorder(Theme.usesGlass ? Color.clear : Color.syList, lineWidth: 1.5))
            .opacity(news ? 1 : 0)
            .help("New activity since you last opened it")
            .accessibilityHidden(!news)
            .accessibilityLabel("New activity")
    }

    private var repoTint: Color { Theme.isFleet ? RepoHue.color(for: item.repository.nameWithOwner) : .syMuted }

    private var spokenLabel: String {
        var parts = [item.title, "\(item.repository.nameWithOwner)\(numberPrefix)\(item.number)"]
        if let login = item.author?.login, !login.isEmpty { parts.append("by \(login)") }
        parts.append(item.visualState.title)
        if item.isPR {
            switch item.ciState {
            case "SUCCESS": parts.append("checks passed")
            case "FAILURE", "ERROR": parts.append("checks failed")
            case "PENDING", "EXPECTED": parts.append("checks running")
            default: break
            }
            switch item.reviewDecision {
            case "APPROVED": parts.append("approved")
            case "CHANGES_REQUESTED": parts.append("changes requested")
            case "REVIEW_REQUIRED": parts.append("review required")
            default: break
            }
        }
        if let comments = item.comments?.totalCount, comments > 0 { parts.append(plural(comments, "comment", "comments")) }
        if let toFix, toFix > 0 { parts.append("\(toFix) to fix") }
        parts.append("updated \(Fmt.rel(item.updatedAt))")
        return parts.joined(separator: ", ")
    }

    var body: some View {
        Group {
            switch density {
            case .compact: compactRow
            case .standard: standardRow
            case .roomy: roomyRow
            }
        }
        .padding(.vertical, density == .compact ? 2 : 4)
        .padding(.horizontal, 6)
        .contentShape(Rectangle())
        .hoverHighlight(radius: 10, color: Theme.isBrand || Theme.usesGlass ? .clear : .syText)
        .padding(.horizontal, -6)
        .help(item.title)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spokenLabel)
    }

    @ViewBuilder
    private var fixChip: some View {
        if let toFix, toFix > 0 {
            ListRowChip(text: "\(toFix) to fix", color: .syAmberInk)
                .help(plural(toFix, "unresolved review comment", "unresolved review comments"))
        }
    }

    @ViewBuilder
    private var trailingChips: some View {
        fixChip
        if item.isPR {
            ReviewChip(decision: item.reviewDecision)
            CIChip(state: item.ciState)
        }
        if let comments = item.comments?.totalCount, comments > 0 {
            Label("\(comments)", systemImage: "bubble.left").labelStyle(.titleAndIcon).monospacedDigit()
        }
    }

    private var compactRow: some View {
        HStack(spacing: 8) {
            Image(systemName: item.visualState.compactIcon)
                .font(.syIcon(10))
                .foregroundStyle(item.visualState.color)
                .frame(width: 16)
                .overlay(alignment: .topTrailing) { newsDot.offset(x: 3, y: -3) }
                .accessibilityHidden(true)
            Text(item.title)
                .font(.syBody.weight(.medium))
                .foregroundStyle(Color.syText)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 6)
            if let toFix, toFix > 0 {
                Text("\(toFix) to fix").font(.syCaption.weight(.medium)).foregroundStyle(Color.syAmberInk).fixedSize()
            }
            if item.isPR { CIIcon(state: item.ciState).font(.syCaption) }
            Text(Fmt.rel(item.updatedAt))
                .font(.syCaption.monospacedDigit())
                .foregroundStyle(Color.syMuted)
                .lineLimit(1)
                .fixedSize()
        }
        .frame(minHeight: TextZoom.shared.size(22))
    }

    private var standardRow: some View {
        HStack(alignment: .top, spacing: 10) {
            StateBadge(state: item.visualState, compact: true)
                .overlay(alignment: .topTrailing) { newsDot.offset(x: 2, y: -1) }
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(item.title)
                        .font(.syBody.weight(.medium))
                        .foregroundStyle(Color.syText)
                        .lineLimit(narrow ? 2 : 1)
                        .truncationMode(.tail)
                        .fixedSize(horizontal: false, vertical: narrow)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text(Fmt.rel(item.updatedAt))
                        .font(.syCaption.monospacedDigit())
                        .foregroundStyle(Color.syMuted)
                        .lineLimit(1)
                        .fixedSize()
                        .layoutPriority(2)
                }
                metaLine
                    .font(.syCaption)
                    .foregroundStyle(Color.syMuted)
            }
        }
    }

    private var metaLine: some View {
        ViewThatFits(in: .horizontal) {
            metaVariant(repo: showRepo, author: true, labels: true, fullChips: true)
            if showRepo { metaVariant(repo: false, author: true, labels: true, fullChips: true) }
            metaVariant(repo: false, author: true, labels: false, fullChips: true)
            metaVariant(repo: false, author: false, labels: false, fullChips: true)
            metaVariant(repo: false, author: false, labels: false, fullChips: false)
        }
    }

    private func metaVariant(repo: Bool, author: Bool, labels: Bool, fullChips: Bool) -> some View {
        HStack(spacing: 6) {
            HStack(spacing: 0) {
                if repo {
                    if Theme.isFleet { RepoSwatch(repo: item.repository.nameWithOwner, size: 7).padding(.trailing, 5) }
                    Text(item.repo.name).lineLimit(1).fixedSize()
                }
                Text(verbatim: "\(numberPrefix)\(item.number)").foregroundStyle(item.isPR ? item.visualState.color : repoTint).fixedSize()
            }
            .font(.syCaption.monospaced())
            .foregroundStyle(repoTint)
            if author, let login = item.author?.login, !login.isEmpty {
                Text(login).lineLimit(1).fixedSize()
            }
            if labels, let nodes = item.labels?.nodes, let first = nodes.first {
                LabelChip(label: first).fixedSize()
                if nodes.count > 1 { Text("+\(nodes.count - 1)").foregroundStyle(Color.syDim).fixedSize() }
            }
            Spacer(minLength: 6)
            HStack(spacing: 6) {
                if fullChips {
                    trailingChips
                } else {
                    fixChip
                    if item.isPR {
                        ReviewIcon(decision: item.reviewDecision)
                        CIIcon(state: item.ciState)
                    }
                    if let comments = item.comments?.totalCount, comments > 0 {
                        Label("\(comments)", systemImage: "bubble.left").labelStyle(.titleAndIcon).monospacedDigit()
                    }
                }
            }
            .fixedSize()
        }
    }

    private var roomyRow: some View {
        HStack(alignment: .top, spacing: 10) {
            StateBadge(state: item.visualState, compact: true)
                .overlay(alignment: .topTrailing) { newsDot.offset(x: 2, y: -1) }
            VStack(alignment: .leading, spacing: 4) {
                Text(item.title)
                    .font(.syBody.weight(.medium))
                    .foregroundStyle(Color.syText)
                    .lineLimit(2)
                    .lineSpacing(0)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 5) {
                    (Text(showRepo ? item.repository.nameWithOwner : "") + Text(verbatim: "\(numberPrefix)\(item.number)").foregroundColor(item.isPR ? item.visualState.color : nil))
                        .lineLimit(1).truncationMode(.middle)
                    Text("·").foregroundStyle(Color.syDim)
                    Text(Fmt.rel(item.updatedAt)).lineLimit(1).fixedSize()
                    Spacer(minLength: 6)
                    if item.isPR, let a = item.additions, let d = item.deletions { DiffStat(additions: a, deletions: d) }
                }
                .font(.syCaption)
                .foregroundStyle(Color.syMuted)
                HStack(spacing: 6) {
                    Avatar(url: item.author?.avatarUrl, size: 18, ring: true)
                    Text(item.author?.login ?? "").lineLimit(1)
                    Spacer(minLength: 6)
                    HStack(spacing: 8) { trailingChips }
                        .fixedSize()
                }
                .font(.syCaption)
                .foregroundStyle(Color.syMuted)
                if let base = item.stackedOn {
                    Label("stacked on \(base)", systemImage: "square.stack.3d.up")
                        .font(.syCaption)
                        .foregroundStyle(Color.syIndigo)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(base)
                }
                if let labels = item.labels?.nodes, !labels.isEmpty {
                    HStack(spacing: 4) { ForEach(labels.prefix(4), id: \.name) { LabelChip(label: $0) } }
                }
            }
        }
    }
}

struct ReviewIcon: View {
    let decision: String?

    var body: some View {
        switch decision {
        case "APPROVED": Image(systemName: "checkmark.seal.fill").foregroundStyle(Color.ghGreen).help("Approved").accessibilityLabel("Approved")
        case "CHANGES_REQUESTED": Image(systemName: "exclamationmark.bubble.fill").foregroundStyle(Color.ghRed).help("Changes requested").accessibilityLabel("Changes requested")
        case "REVIEW_REQUIRED": Image(systemName: "eye").foregroundStyle(Color.syMuted).help("Review required").accessibilityLabel("Review required")
        default: EmptyView()
        }
    }
}

private struct NarrowListKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var narrowList: Bool {
        get { self[NarrowListKey.self] }
        set { self[NarrowListKey.self] = newValue }
    }
}

private struct NarrowListReader: ViewModifier {
    var threshold: CGFloat = 360
    @State private var narrow = false

    func body(content: Content) -> some View {
        content
            .environment(\.narrowList, narrow)
            .onGeometryChange(for: Bool.self) { $0.size.width < threshold } action: { narrow = $0 }
    }
}

extension View {
    func readsNarrowList() -> some View { modifier(NarrowListReader()) }
}

struct OpenItemInWindowButton: View {
    let route: Route
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Open in New Window") { openWindow(value: route) }
    }
}
