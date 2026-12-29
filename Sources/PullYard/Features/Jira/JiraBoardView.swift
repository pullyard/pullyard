import SwiftUI
import UniformTypeIdentifiers

/// What one Jira account's board looked like the last time it was fetched.
struct JiraBoardSnapshot: Codable, Equatable {
    var boards: [JiraBoard] = []
    var board: JiraBoard?
    var columns: [JiraBoardColumn] = []
    var sprint: JiraSprint?
    var sprints: [JiraSprint]?
    var issues: [JiraIssue] = []
    var fetchedAt: Date?
    /// The connected Jira user, so "you" is in the people filter even with nothing assigned.
    var meName: String?
    var meAvatar: String?
}

/// Loads Jira boards per account. Every fetch is cached in memory and on disk, so switching
/// accounts or coming back to the section shows the last board at once while a fresh fetch runs.
@MainActor
@Observable
final class JiraBoardModel {
    static let shared = JiraBoardModel()
    static let connectionKey = "jira.board.connection"
    static func boardKey(_ connection: String) -> String { "jira.board.selected.\(connection)" }

    private(set) var connectionID: String?
    private(set) var snap = JiraBoardSnapshot()
    private(set) var loading = false
    var error: String?
    var moving: Set<String> = []
    private(set) var outcomes: [String: JiraMoveOutcome] = [:]

    @ObservationIgnored private var cache: [String: JiraBoardSnapshot] = [:]
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var preferredSprint: Int?
    @ObservationIgnored private var moves: [JiraBoardMove] = []
    private let directory: URL
    private let clients: @MainActor (String?) -> JiraClient?

    var boards: [JiraBoard] { snap.boards }
    var board: JiraBoard? { snap.board }
    var columns: [JiraBoardColumn] { snap.columns }
    var sprint: JiraSprint? { snap.sprint }
    var sprints: [JiraSprint] { snap.sprints ?? [] }
    var issues: [JiraIssue] { snap.issues }
    var loadedOnce: Bool { snap.fetchedAt != nil }
    var me: JiraPerson? {
        let name = snap.meName ?? JiraConnections.shared.connection(connectionID)?.displayName
        return name.map { JiraPerson(name: $0, avatar: snap.meAvatar) }
    }

    init(directory: URL? = nil, connection: String? = nil, clients: (@MainActor (String?) -> JiraClient?)? = nil) {
        self.directory = directory ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PullYard/jira-board", isDirectory: true)
        self.clients = clients ?? { JiraConnections.shared.client(for: $0) }
        if let connection {
            connectionID = connection
            snap = cached(connection)
            return
        }
        let saved = UserDefaults.standard.string(forKey: Self.connectionKey)
        let all = JiraConnections.shared.connections
        let id = all.contains { $0.id == saved } ? saved : all.first?.id
        connectionID = id
        if let id { snap = cached(id) }
    }

    private var client: JiraClient? { clients(connectionID) }

    /// Switches account: shows that account's cached board right away; the caller fetches fresh data.
    func select(_ id: String?) {
        guard id != connectionID else { return }
        if let current = connectionID { cache[current] = confirmedSnap }
        moves = []
        connectionID = id
        UserDefaults.standard.set(id, forKey: Self.connectionKey)
        snap = id.map(cached) ?? JiraBoardSnapshot()
        error = nil
        moving = []
    }

    /// Keeps the selected connection valid when connections are added or removed in Settings.
    func syncConnections() {
        let all = JiraConnections.shared.connections
        if connectionID == nil || !all.contains(where: { $0.id == connectionID }) {
            select(all.first?.id)
        }
    }

    func selectBoard(_ board: JiraBoard) async {
        guard let id = connectionID, board.id != snap.board?.id else { return }
        UserDefaults.standard.set(board.id, forKey: Self.boardKey(id))
        snap.board = board
        snap.columns = []
        snap.sprint = nil
        snap.sprints = nil
        preferredSprint = nil
        snap.issues = []
        moves = []
        await loadBoard()
    }

    func selectSprint(_ sprint: JiraSprint) async {
        guard sprint.id != snap.sprint?.id else { return }
        preferredSprint = sprint.id
        await loadBoard()
    }

    /// Fetches the board list and the selected board again. Cached data stays on screen meanwhile.
    func refresh() async {
        guard let client, let id = connectionID else { return }
        generation += 1
        let gen = generation
        loading = true
        defer { if gen == generation { loading = false } }
        do {
            async let who = try? client.me()
            let list = try await client.boards()
                .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            let me = await who
            guard id == connectionID else { return }
            if let me {
                snap.meName = me.name
                snap.meAvatar = me.avatar
            }
            snap.boards = list
            let saved = UserDefaults.standard.integer(forKey: Self.boardKey(id))
            let mine = Set(JiraConnections.shared.connection(id)?.projectKeys ?? [])
            snap.board = list.first { $0.id == snap.board?.id }
                ?? list.first { $0.id == saved }
                ?? list.first { $0.isScrum && $0.projectKey.map(mine.contains) == true }
                ?? list.first { $0.isScrum }
                ?? list.first
            if snap.board == nil { snap.fetchedAt = Date(); store(id) }
            error = nil
        } catch {
            if !(error is CancellationError), id == connectionID { self.error = error.localizedDescription }
            return
        }
        await loadBoard()
    }

    func loadBoard() async {
        guard let client, let board, let id = connectionID else { return }
        generation += 1
        let gen = generation
        loading = true
        defer { if gen == generation { loading = false } }
        do {
            async let cols = client.columns(board: board.id)
            let sprints: [JiraSprint] = board.isScrum ? try await client.activeSprints(board: board.id) : []
            let current = sprints.first { $0.id == preferredSprint } ?? sprints.first
            let list = board.isScrum && current == nil ? [] : try await client.boardIssues(board: board.id, sprint: current?.id)
            let loadedColumns = (try? await cols) ?? []
            guard gen == generation, id == connectionID, board.id == snap.board?.id else { return }
            if !loadedColumns.isEmpty || snap.columns.isEmpty {
                snap.columns = loadedColumns.filter { !$0.statusIDs.isEmpty }
            }
            snap.sprint = current
            snap.sprints = sprints
            var issues = list.map { var i = $0; i.connectionID = id; return i }
            moves.removeAll { $0.confirmed.map { $0 < gen } == true }
            for i in moves.indices { issues = moves[i].apply(to: issues) }
            snap.issues = issues
            snap.fetchedAt = Date()
            store(id)
            error = nil
        } catch {
            if !(error is CancellationError), gen == generation, id == connectionID { self.error = error.localizedDescription }
        }
    }

    /// Issues for each column; if the board config could not be read, columns fall back to status names.
    func grouped(_ visible: [JiraIssue]) -> [(column: JiraBoardColumn, issues: [JiraIssue])] {
        if columns.isEmpty {
            var order: [String] = []
            var byStatus: [String: [JiraIssue]] = [:]
            for issue in visible {
                if byStatus[issue.status] == nil { order.append(issue.status) }
                byStatus[issue.status, default: []].append(issue)
            }
            return order.map { (JiraBoardColumn(name: $0, statusIDs: []), byStatus[$0] ?? []) }
        }
        return columns.map { column in
            (column, visible.filter { $0.statusID.map(column.statusIDs.contains) == true })
        }
    }

    /// Drops an issue on a column, before another card (`before`) or at the end of the column.
    /// A new column runs the first workflow transition that lands in it; the place in the column
    /// is saved as the issue's rank in Jira.
    func move(_ key: String, to column: JiraBoardColumn, before: String? = nil) async {
        guard let client, let id = connectionID, !moving.contains(key), let issue = issues.first(where: { $0.key == key }), before != key else { return }
        let sameColumn = issue.statusID.map(column.statusIDs.contains) == true
        let shown = issues.filter { $0.statusID.map(column.statusIDs.contains) == true }.map(\.key)
        if sameColumn, JiraBoardMove.changesNothing(key, before: before, column: shown) { return }
        let after = before == nil ? shown.last { $0 != key } : nil
        outcomes[key] = nil
        let home = columns.first { c in issue.statusID.map(c.statusIDs.contains) == true }?.statusIDs ?? issue.statusID.map { [$0] } ?? []
        var move = JiraBoardMove(key: key, before: before, after: after,
                                 status: sameColumn ? nil : column.statusIDs.first.map { .init(name: column.name, category: issue.statusCategory, id: $0) },
                                 home: Set(home))
        // Optimistic: the card lands in its new column and place at once, with a spinner,
        // and goes back only if Jira refuses.
        withAnimation(Motion.smooth) { snap.issues = move.apply(to: snap.issues) }
        moves.append(move)
        moving.insert(key)
        defer { moving.remove(key) }
        do {
            if !sameColumn {
                let transitions = try await client.transitions(key)
                guard let t = transitions.first(where: { $0.toID.map(column.statusIDs.contains) == true }) else {
                    throw APIError(message: "\(key) can’t move from \(issue.status) to \(column.name). The Jira workflow doesn’t allow that step.")
                }
                try await client.transition(key, to: t.id)
                guard id == connectionID, let at = moves.firstIndex(where: { $0.id == move.id }) else { return }
                let status = JiraBoardMove.Status(name: t.to, category: t.toCategory, id: t.toID)
                moves[at].status = status
                if let i = snap.issues.firstIndex(where: { $0.key == key }) { snap.issues[i] = snap.issues[i].copy(status: status, updated: Date()) }
            }
            do {
                try await client.rank(key, before: before, after: after)
            } catch where !sameColumn {
                // The status changed; a board that isn't ranked just keeps Jira's order.
            }
            guard id == connectionID, let at = moves.firstIndex(where: { $0.id == move.id }) else { return }
            if loading { moves[at].confirmed = generation } else { moves.remove(at: at) }
            store(id)
            settle(key, .landed)
            error = nil
        } catch {
            guard id == connectionID, let at = moves.firstIndex(where: { $0.id == move.id }) else { return }
            let refused = moves.remove(at: at)
            withAnimation(Motion.smooth) { snap.issues = refused.undo(in: snap.issues) }
            settle(key, .bounced)
            self.error = error.localizedDescription
        }
    }

    private func settle(_ key: String, _ outcome: JiraMoveOutcome) {
        outcomes[key] = outcome
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(Motion.Dur.arrive * 2))
            if outcomes[key] == outcome { outcomes[key] = nil }
        }
    }

    func replace(_ issue: JiraIssue) {
        guard let id = connectionID, let i = snap.issues.firstIndex(where: { $0.key == issue.key }) else { return }
        var merged = issue
        merged.connectionID = id
        if merged.labels.isEmpty { merged.labels = snap.issues[i].labels }
        if merged.statusID == nil { merged.statusID = snap.issues[i].statusID }
        snap.issues[i] = merged
        store(id)
    }

    var boardURL: String? {
        guard let board, let base = JiraConnections.shared.connection(connectionID)?.baseURL else { return nil }
        return base.absoluteString + "/secure/RapidBoard.jspa?rapidView=\(board.id)"
    }

    // MARK: Cache

    private func file(_ id: String) -> URL {
        directory.appendingPathComponent("\(id.filter { $0.isLetter || $0.isNumber || $0 == "-" }).json")
    }

    private func cached(_ id: String) -> JiraBoardSnapshot {
        if let hit = cache[id] { return hit }
        guard let data = try? Data(contentsOf: file(id)),
              let snapshot = try? JSONDecoder().decode(JiraBoardSnapshot.self, from: data) else { return JiraBoardSnapshot() }
        cache[id] = snapshot
        return snapshot
    }

    private var confirmedSnap: JiraBoardSnapshot {
        var out = snap
        for move in moves.reversed() where move.confirmed == nil { out.issues = move.undo(in: out.issues) }
        return out
    }

    private func store(_ id: String) {
        let snapshot = confirmedSnap
        cache[id] = snapshot
        let url = file(id)
        let dir = directory
        Task.detached(priority: .utility) {
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
    }
}

struct JiraBoardView: View {
    @State private var model = JiraBoardModel.shared
    @State private var search = ""
    @State private var assignees: Set<String> = []
    @State private var showPeople = false
    @State private var opened: JiraIssue?
    @State private var work = JiraWorkModel.shared
    @AppStorage(JiraBoardTab.storageKey) private var tab: JiraBoardTab = .sprint
    @Environment(\.openSettings) private var openSettings
    @Environment(AppModel.self) private var app
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorScheme) private var scheme

    private var connections: JiraConnections { .shared }

    var body: some View {
        Group {
            if !connections.isConfigured {
                notConnected
            } else {
                VStack(spacing: 0) {
                    header
                    switch tab {
                    case .sprint: content
                    case .backlog: backlogContent
                    case .list: listContent
                    }
                }
                .background {
                    // Under glass the shell's content layer is the page; an opaque window fill would hide it.
                    if !GlassChrome.isActive(reduceTransparency: reduceTransparency) {
                        PYBackdrop(tints: boardTints).equatable()
                    }
                }
            }
        }
        .columnTitle("Jira", subtitle: toolbarSubtitle)
        .panelToolbar {
            if connections.isConfigured {
                ToolbarItem(placement: .primaryAction) {
                    RefreshPill(updated: lastUpdated, refreshing: loading, error: work.error ?? model.error) {
                        Task { await refreshTab() }
                    }
                }
            }
        }
        .onChange(of: app.refreshTick) { Task { await refreshTab() } }
        .task(id: model.connectionID) { await model.refresh() }
        .task(id: workTaskID) { await loadWork() }
        .onChange(of: connections.connections.map(\.id)) { _, _ in model.syncConnections() }
        .onAppear { assignees = JiraBoardFilter.load(model.connectionID, me: model.me?.name) }
        .onChange(of: model.connectionID) { _, id in assignees = JiraBoardFilter.load(id, me: model.me?.name) }
        .onChange(of: model.me?.name) { _, name in
            // "Only me" by default, as soon as we know who "me" is; a saved choice wins.
            if !JiraBoardFilter.hasSaved(model.connectionID), let name { assignees = [name] }
        }
        .overlay {
            if let issue = opened {
                JiraIssueOverlay(issue: issue) {
                    withAnimation(Motion.fade) { opened = nil }
                } onChange: { model.replace($0); work.replace($0) }
                .id(issue.key)
                .transition(.opacity)
            }
        }
        .animation(Motion.fade, value: opened?.key)
    }

    // MARK: Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            if connections.hasSeveral {
                JiraAccountTabs(selection: model.connectionID) { model.select($0) }
                    .frame(maxWidth: 480, alignment: .leading)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    boardMenu
                    JiraBoardTabsBar(selection: $tab)
                    if tab == .sprint { sprintMenu }
                    Spacer(minLength: 8)
                    peoplePill
                    searchField
                }
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 10) {
                        boardMenu
                        Spacer(minLength: 8)
                        JiraBoardTabsBar(selection: $tab)
                    }
                    HStack(spacing: 10) {
                        if tab == .sprint { sprintMenu }
                        Spacer(minLength: 8)
                        peoplePill
                        searchField
                    }
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 14)
        .padding(.bottom, 6)
    }

    private var peoplePill: some View {
        assigneeFilter
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .jiraPill()
    }

    private var sprintProgress: (done: Int, total: Int) {
        (model.issues.filter { $0.statusCategory == "done" }.count, model.issues.count)
    }

    private var sprintMenu: some View {
        let (done, total) = sprintProgress
        let progress = total == 0 ? 0 : Double(done) / Double(total)
        return Menu {
            if model.sprints.count > 1 {
                Section("Active Sprints") {
                    ForEach(model.sprints) { sprint in
                        Button {
                            Task { await model.selectSprint(sprint) }
                        } label: {
                            if sprint.id == model.sprint?.id {
                                Label(sprint.name, systemImage: "checkmark")
                            } else {
                                Text(sprint.name)
                            }
                        }
                    }
                }
            }
            if let end = model.sprint?.endDate {
                Text("Ends \(end.formatted(date: .abbreviated, time: .omitted))")
            }
            if let url = model.boardURL {
                Button("Open Board in Jira") { openInBrowser(url) }
            }
            Button("Refresh") { Task { await model.refresh() } }
                .disabled(model.loading)
        } label: {
            HStack(spacing: 8) {
                Text(model.sprint?.name ?? "No active sprint")
                    .foregroundStyle(Color.syText)
                    .lineLimit(1)
                if total > 0 {
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.syText.opacity(0.10))
                        Capsule().fill(Color.syGreen)
                            .frame(width: max(4, 48 * progress))
                    }
                    .frame(width: 48, height: 4)
                    .animation(Motion.smooth, value: progress)
                    Text("\(done) of \(total) done")
                        .monospacedDigit()
                        .foregroundStyle(Color.syMuted)
                        .contentTransition(.numericText())
                }
                Image(systemName: "chevron.down")
                    .font(.syIcon(9))
                    .foregroundStyle(Color.syDim)
            }
            .font(.syCaption.weight(.medium))
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .contentShape(Capsule())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .jiraPill()
        .help(sprintHelp)
        .accessibilityLabel(model.sprint.map { "\($0.name), \(done) of \(total) done" } ?? "No active sprint")
    }

    private var lastUpdated: Date? {
        switch tab {
        case .sprint: return model.snap.fetchedAt
        case .backlog: return work.backlog.fetchedAt
        case .list: return work.list.fetchedAt
        }
    }

    private var toolbarSubtitle: String {
        guard connections.isConfigured else { return "Not connected" }
        let board = model.board?.name
        switch tab {
        case .sprint:
            let (done, total) = sprintProgress
            let sprint = model.sprint.map { total > 0 ? "\($0.name) · \(done) of \(total) done" : $0.name }
            return [board, sprint].compactMap { $0 }.joined(separator: " · ")
        case .backlog:
            let count = work.backlog.allIssues.count
            return [board, count > 0 ? plural(count, "backlog item", "backlog items") : "Backlog"].compactMap { $0 }.joined(separator: " · ")
        case .list:
            let count = work.list.issues.count
            return [board, count > 0 ? plural(count, "work item", "work items") : "Work items"].compactMap { $0 }.joined(separator: " · ")
        }
    }

    private var searchField: some View {
        WorkSearchField(text: $search, prompt: searchPrompt)
    }

    private var boardTints: [Color] {
        let count = max(model.columns.count, 1)
        return (0..<min(count, 4)).map { JiraStyle.columnTint(index: $0, count: count, issues: []) }
    }

    private var searchPrompt: String {
        switch tab {
        case .sprint: return "Search board"
        case .backlog: return "Search backlog"
        case .list: return "Search work"
        }
    }

    private var loading: Bool {
        switch tab {
        case .sprint: return model.loading
        case .backlog: return model.loading || work.loadingBacklog
        case .list: return model.loading || work.loadingList
        }
    }

    // MARK: Backlog and List

    private struct WorkTaskID: Equatable {
        let tab: JiraBoardTab
        let connection: String?
        let board: Int?
    }

    private var workTaskID: WorkTaskID { WorkTaskID(tab: tab, connection: model.connectionID, board: model.board?.id) }

    /// Shows the tab's cached data for this account and board at once, then fetches it fresh.
    private func loadWork() async {
        work.show(connection: model.connectionID, board: model.board)
        switch tab {
        case .sprint: break
        case .backlog: await work.loadBacklog()
        case .list: await work.loadList()
        }
    }

    private func refreshTab() async {
        switch tab {
        case .sprint: await model.refresh()
        case .backlog: await work.loadBacklog()
        case .list: await work.loadList()
        }
    }

    @ViewBuilder
    private var errorBanner: some View {
        if let error = work.error ?? model.error {
            Label(error, systemImage: "exclamationmark.triangle.fill")
                .font(.syCaption)
                .foregroundStyle(Color.syRed)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
                .onTapGesture { work.error = nil; model.error = nil }
        }
    }

    @ViewBuilder
    private var backlogContent: some View {
        if work.backlog.fetchedAt == nil, work.error == nil, model.board != nil || !model.loadedOnce {
            JiraBacklogSkeleton()
        } else if let error = work.error, work.backlog.fetchedAt == nil {
            PYEmptyState(title: "Couldn’t load the backlog", message: error, aurora: false)
        } else if model.loadedOnce, model.boards.isEmpty {
            PYEmptyState(title: "No boards", message: "This Jira account has no boards you can see.", aurora: false)
        } else {
            VStack(spacing: 0) {
                errorBanner
                JiraBacklogView(
                    snapshot: work.backlog,
                    isScrum: model.board?.isScrum == true,
                    moving: work.moving,
                    assignees: assignees,
                    query: search,
                    onOpen: { opened = $0 },
                    onMove: { key, sprint in Task { await work.move(key, toSprint: sprint) } }
                )
                .equatable()
            }
        }
    }

    @ViewBuilder
    private var listContent: some View {
        if work.list.fetchedAt == nil, work.error == nil, model.board != nil || !model.loadedOnce {
            JiraListSkeleton()
        } else if let error = work.error, work.list.fetchedAt == nil {
            PYEmptyState(title: "Couldn’t load work items", message: error, aurora: false)
        } else if model.loadedOnce, model.boards.isEmpty {
            PYEmptyState(title: "No boards", message: "This Jira account has no boards you can see.", aurora: false)
        } else if work.list.issues.isEmpty {
            PYEmptyState(title: "No work items", message: "This project has no work items yet.", aurora: false)
        } else {
            VStack(spacing: 0) {
                errorBanner
                JiraIssueListView(
                    issues: JiraIssueFilter.filter(work.list.issues, assignees: assignees, query: search),
                    total: work.list.issues.count,
                    hasMore: work.list.next != nil,
                    loadingMore: work.loadingMore,
                    onOpen: { opened = $0 },
                    onLoadMore: { Task { await work.loadMore() } }
                )
                .equatable()
            }
        }
    }

    private var boardMenu: some View {
        Menu {
            ForEach(model.boards) { board in
                Button {
                    Task { await model.selectBoard(board) }
                } label: {
                    if board.id == model.board?.id {
                        Label(boardLabel(board), systemImage: "checkmark")
                    } else {
                        Text(boardLabel(board))
                    }
                }
            }
            if let url = model.boardURL {
                Divider()
                Button("Open Board in Jira") { openInBrowser(url) }
            }
        } label: {
            Text(model.board?.name ?? (model.loadedOnce ? "No boards" : "Loading…"))
                .font(.syTitle2.weight(.semibold))
                .foregroundStyle(Color.syText)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .disabled(model.boards.isEmpty)
        .help("Choose a board")
    }

    private var sprintHelp: String {
        var parts: [String] = []
        if let end = model.sprint?.endDate { parts.append("Sprint ends \(end.formatted(date: .abbreviated, time: .omitted))") }
        if let at = model.snap.fetchedAt { parts.append("Updated \(at.formatted(.relative(presentation: .named)))") }
        return parts.isEmpty ? "Sprint" : parts.joined(separator: " · ")
    }

    private func boardLabel(_ board: JiraBoard) -> String {
        [board.name, board.projectKey, board.type.capitalized].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// Everyone with an issue on the board, you first (even with nothing assigned), then by name.
    private var people: [JiraPerson] {
        var seen = Set<String>()
        var list = filterSource.compactMap { i -> JiraPerson? in
            guard let n = i.assignee, seen.insert(n).inserted else { return nil }
            return JiraPerson(name: n, avatar: i.assigneeAvatar)
        }
        for name in assignees where name != JiraPeopleFilter.unassigned && !seen.contains(name) && name != model.me?.name {
            list.append(JiraPerson(name: name, avatar: nil))
        }
        list.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        if let me = model.me {
            let mine = list.first { $0.name == me.name }
            list.removeAll { $0.name == me.name }
            list.insert(JiraPerson(name: me.name, avatar: me.avatar ?? mine?.avatar), at: 0)
        }
        return list
    }

    private var hasUnassigned: Bool { filterSource.contains { $0.assignee == nil } }

    /// The issues the current tab shows, whose assignees make up the people filter.
    private var filterSource: [JiraIssue] {
        switch tab {
        case .sprint: return model.issues
        case .backlog: return work.backlog.allIssues
        case .list: return work.list.issues
        }
    }

    private var assigneeFilter: some View {
        let all = people
        // Selected people come first so a choice made in the list stays visible.
        let ordered = all.filter { assignees.contains($0.name) } + all.filter { !assignees.contains($0.name) }
        let shown = Array(ordered.prefix(JiraPeopleFilter.inline))
        let hidden = all.count - shown.count
        let hiddenSelected = assignees.subtracting(shown.map(\.name)).count
        return HStack(spacing: -6) {
            ForEach(Array(shown.enumerated()), id: \.element.id) { index, person in
                let on = assignees.contains(person.name)
                Button {
                    withAnimation(Motion.fade) { toggle(person.name) }
                } label: {
                    AvatarStackItem(selected: on) { JiraPersonAvatar(person: person, size: 26) }
                }
                .buttonStyle(PYPress())
                .zIndex(on ? 100 : Double(shown.count - index))
                .help(on ? "Show everyone" : "Only \(person.name)")
                .accessibilityLabel(person.name)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
            if hidden > 0 || hasUnassigned {
                Button { showPeople.toggle() } label: {
                    AvatarStackItem(selected: hiddenSelected > 0 || showPeople) {
                        Group {
                            if hidden > 0 {
                                Text("+\(hidden)")
                                    .font(.system(size: hidden >= 10 ? 10 : 11, weight: .semibold).monospacedDigit())
                                    .minimumScaleFactor(0.7)
                                    .lineLimit(1)
                            } else {
                                Image(systemName: "ellipsis").font(.syIcon(11))
                            }
                        }
                        .foregroundStyle(Color.syText)
                        .frame(width: 26, height: 26)
                        .background(Circle().fill(reduceTransparency || !Theme.usesGlass ? Color.syRaised : GlassChrome.contentColor(dark: scheme == .dark)))
                        .overlay(Circle().strokeBorder(Color.syLineStrong))
                    }
                }
                .buttonStyle(PYPress())
                .padding(.leading, 10)
                .help("All assignees")
                .accessibilityLabel("All assignees")
                .popover(isPresented: $showPeople, arrowEdge: .bottom) {
                    JiraPeopleFilter(people: all, me: model.me?.name, unassigned: hasUnassigned, selection: Binding(
                        get: { assignees },
                        set: { setAssignees($0) }
                    ))
                }
            }
            if !assignees.isEmpty {
                Button { withAnimation(Motion.fade) { setAssignees([]) } } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(Color.syDim)
                }
                .buttonStyle(PYPress())
                .padding(.leading, 12)
                .help("Clear assignee filter")
                .accessibilityLabel("Clear assignee filter")
            }
        }
    }

    private func toggle(_ name: String) {
        var next = assignees
        if next.contains(name) { next.remove(name) } else { next.insert(name) }
        setAssignees(next)
    }

    /// A choice the user made: applied and remembered for this Jira account.
    private func setAssignees(_ value: Set<String>) {
        assignees = value
        JiraBoardFilter.save(value, for: model.connectionID)
    }

    // MARK: Columns

    private var onlyMe: String? {
        guard let me = model.me?.name, assignees == [me] else { return nil }
        return me
    }

    private var visibleIssues: [JiraIssue] {
        JiraIssueFilter.filter(model.issues, assignees: assignees, query: search)
    }

    @ViewBuilder
    private var content: some View {
        if model.issues.isEmpty, model.error == nil, model.loading || !model.loadedOnce {
            JiraBoardSkeleton(columns: model.columns.map(\.name))
        } else if let error = model.error, model.issues.isEmpty {
            PYEmptyState(title: "Couldn’t load the board", message: error, aurora: false)
        } else if model.loadedOnce, model.boards.isEmpty {
            PYEmptyState(title: "No boards", message: "This Jira account has no boards you can see.", aurora: false)
        } else if model.issues.isEmpty, model.board?.isScrum == true, model.sprint == nil {
            PYEmptyState(title: "No active sprint", message: "Start one in Jira, or check Backlog for what’s planned.", aurora: false)
        } else if model.issues.isEmpty, model.columns.isEmpty {
            PYEmptyState(title: "Nothing on this board", message: model.board?.isScrum == true ? "No active sprint, or it has no work items yet. Check Backlog for what’s planned." : "This board has no open work items.", aurora: false)
        } else {
            VStack(spacing: 0) {
                if let error = model.error {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.syCaption)
                        .foregroundStyle(Color.syRed)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 6)
                        .onTapGesture { model.error = nil }
                }
                PYScrollView(.horizontal, showsIndicators: !GlassChrome.isActive(reduceTransparency: reduceTransparency)) {
                    let groups = model.grouped(visibleIssues)
                    let progress = JiraChildProgress.map(model.issues)
                    HStack(alignment: .top, spacing: 14) {
                        ForEach(Array(groups.enumerated()), id: \.element.column.id) { index, entry in
                            JiraBoardColumnView(column: entry.column, issues: entry.issues, tint: JiraStyle.columnTint(index: index, count: groups.count, issues: entry.issues), moving: model.moving, outcomes: model.outcomes, canDrop: !model.columns.isEmpty, hiddenAssignee: onlyMe, childProgress: progress.filter { item in entry.issues.contains { $0.key == item.key } }) { opened = $0 } onDrop: { key, before in
                                Task { await model.move(key, to: entry.column, before: before) }
                            }
                            .equatable()
                        }
                    }
                    .padding(18)
                    .frame(maxHeight: .infinity, alignment: .top)
                }
            }
        }
    }

    private var notConnected: some View {
        VStack(spacing: 14) {
            PYEmptyState(title: "Connect Jira", message: "Add a Jira account in Settings → Integrations to see your boards here.", aurora: false)
                .frame(maxHeight: 260)
            Button("Open settings") {
                UserDefaults.standard.set("integrations", forKey: "settings.tab")
                openSettings()
            }
            .controlSize(.large)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// One tab per Jira connection, like the Claude account tabs in Agents.
struct JiraAccountTabs: View {
    let selection: String?
    let onSelect: (String) -> Void

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        if GlassChrome.isActive(reduceTransparency: reduceTransparency) {
            GlassSegmented(selection: binding, options: JiraConnections.shared.connections.map { (value: $0.id, title: $0.name) })
                .fixedSize()
                .accessibilityLabel("Jira accounts")
        } else {
            picker
        }
    }

    private var binding: Binding<String> {
        Binding(get: { selection ?? "" }, set: { id in
            withAnimation(Motion.smooth) { onSelect(id) }
        })
    }

    private var picker: some View {
        Picker("Jira account", selection: binding) {
            ForEach(JiraConnections.shared.connections) { c in
                Text(c.name).tag(c.id).help(c.email.isEmpty ? c.host : "\(c.host) · \(c.email)")
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .accessibilityLabel("Jira accounts")
    }
}

/// Drop handling for a column's card list: finds the card under the pointer from the measured
/// card frames, shows the insertion mark on it, and drops the dragged key before that card.
private struct CardListDropDelegate: DropDelegate {
    let order: [String]
    let frames: [String: CGRect]
    let enabled: Bool
    @Binding var target: String?
    let onDrop: (String, String?) -> Void

    /// The card the pointer is over; a gap between cards belongs to the card below it.
    private func card(at point: CGPoint) -> String? {
        order.first { key in frames[key].map { point.y <= $0.maxY } ?? false }
    }

    func validateDrop(info: DropInfo) -> Bool { enabled && info.hasItemsConforming(to: [.text]) }

    func dropEntered(info: DropInfo) { target = card(at: info.location) }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        let key = card(at: info.location)
        if key != target { target = key }
        return DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) { target = nil }

    func performDrop(info: DropInfo) -> Bool {
        let before = card(at: info.location)
        target = nil
        guard enabled, let provider = info.itemProviders(for: [.text]).first else { return false }
        _ = provider.loadTransferable(type: String.self) { result in
            guard case .success(let key) = result else { return }
            DispatchQueue.main.async {
                guard key != before else { return }
                onDrop(key, before)
            }
        }
        return true
    }
}

struct JiraBoardColumnView: View, Equatable {
    let column: JiraBoardColumn
    let issues: [JiraIssue]
    var tint: Color = .sySky
    let moving: Set<String>
    var outcomes: [String: JiraMoveOutcome] = [:]
    let canDrop: Bool
    var hiddenAssignee: String?
    var childProgress: [String: JiraChildProgress] = [:]
    let onOpen: (JiraIssue) -> Void
    /// Dragged key, and the card it was dropped on (nil: the column's empty space, i.e. the end).
    let onDrop: (String, String?) -> Void
    @State private var targeted = false
    @State private var targetCard: String?
    @State private var cardFrames: [String: CGRect] = [:]
    @Environment(\.colorScheme) private var scheme
    private static let cardSpace = "jira.board.cards"

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 14, style: .continuous) }

    static func == (a: Self, b: Self) -> Bool {
        a.column == b.column && a.issues == b.issues && a.tint == b.tint && a.canDrop == b.canDrop && a.hiddenAssignee == b.hiddenAssignee
            && a.childProgress == b.childProgress
            && a.moving.filter { key in a.issues.contains { $0.key == key } } == b.moving.filter { key in b.issues.contains { $0.key == key } }
            && a.outcomes.filter { entry in a.issues.contains { $0.key == entry.key } } == b.outcomes.filter { entry in b.issues.contains { $0.key == entry.key } }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                PYGlowDot(color: tint)
                Text(column.name)
                    .font(.syCallout.weight(.semibold))
                    .foregroundStyle(Color.syText)
                    .lineLimit(1)
                Spacer(minLength: 4)
                PYCountBadge(count: issues.count, tint: tint)
            }
            .padding(.horizontal, 14)
            .padding(.top, 14)
            .padding(.bottom, 10)
            .accessibilityElement(children: .combine)
            PYScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 10) {
                    if issues.isEmpty { emptySlot }
                    ForEach(issues) { issue in
                        if targetCard == issue.key { dropPlaceholder }
                        JiraBoardCard(issue: issue, busy: moving.contains(issue.key), hidesAssignee: issue.assignee != nil && issue.assignee == hiddenAssignee, children: childProgress[issue.key]) { onOpen(issue) }
                            .draggable(issue.key) {
                                JiraBoardCard(issue: issue) {}.frame(width: 268)
                            }
                            .overlay { outcomeEdge(outcomes[issue.key]) }
                            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(Self.cardSpace)) } action: { cardFrames[issue.key] = $0 }
                    }
                    if targeted, targetCard == nil, !issues.isEmpty { dropPlaceholder }
                }
                .padding(.horizontal, 10)
                .padding(.top, 2)
                .padding(.bottom, 10)
                .coordinateSpace(.named(Self.cardSpace))
                // One drop target for the whole list instead of one per card: each per-card
                // `dropDestination` adds an AppKit view, and AppKit walks every view on each scroll
                // frame (measured on a ~100-card board: ~7 ms → ~2 ms of main thread per frame).
                .onDrop(of: [.text], delegate: CardListDropDelegate(
                    order: issues.map(\.key), frames: cardFrames, enabled: canDrop, target: $targetCard, onDrop: onDrop))
                .animation(Motion.fade, value: targetCard)
            }
        }
        .frame(width: 292)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(alignment: .top) {
            tint.opacity(targeted ? 0.08 : 0)
                .allowsHitTesting(false)
        }
        .workContainer(shape, plainFill: Color.syPanel.opacity(scheme == .dark ? 0.55 : 0.6), highlight: targeted ? tint : nil)
        .clipShape(shape)
        .animation(Motion.fade, value: targeted)
        .dropDestination(for: String.self) { keys, _ in
            guard canDrop, let key = keys.first else { return false }
            onDrop(key, nil)
            return true
        } isTargeted: { targeted = canDrop && $0 }
    }

    private var emptySlot: some View {
        WorkEmptySlot(title: "Nothing here", active: targeted, activeTitle: "Drop to move here", tint: tint)
    }

    private var dropPlaceholder: some View {
        RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(tint.opacity(0.06))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(tint.opacity(0.55), style: StrokeStyle(lineWidth: 1.5, dash: [5, 4])))
            .frame(height: 44)
            .allowsHitTesting(false)
            .transition(.opacity)
            .accessibilityHidden(true)
    }

    @ViewBuilder
    private func outcomeEdge(_ outcome: JiraMoveOutcome?) -> some View {
        switch outcome {
        case .landed?: Color.clear.arrivedEdge(true, radius: 12)
        case .bounced?: Color.clear.arrivedEdge(true, radius: 12, color: .syAmber)
        case nil: EmptyView()
        }
    }
}

struct JiraBoardCard: View {
    let issue: JiraIssue
    var busy = false
    var hidesAssignee = false
    var children: JiraChildProgress?
    let onOpen: () -> Void
    @State private var hover = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    private var glass: Bool { GlassChrome.isActive(reduceTransparency: reduceTransparency) }

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 12, style: .continuous) }
    private var done: Bool { issue.statusCategory == "done" }

    var body: some View {
        let typeColor = JiraStyle.typeColor(issue.type)
        let parsed = JiraTitle.split(issue.summary)
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: JiraStyle.typeIcon(issue.type))
                    .font(.syIcon(10))
                    .foregroundStyle(typeColor)
                    .frame(width: 20, height: 20)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(typeColor.opacity(0.15)))
                    .help(issue.type ?? "Work item")
                Text(issue.key)
                    .font(.syCaption.weight(.semibold).monospaced())
                    .foregroundStyle(done ? Color.syDim : Color.syMuted)
                    .strikethrough(done)
                    .layoutPriority(1)
                ForEach(parsed.tags.prefix(3), id: \.self) { tag in
                    if glass {
                        // Title tags ("Mobile", "Withdraw") as capsule chips under glass.
                        Text(tag)
                            .font(.syCaption2.weight(.medium))
                            .foregroundStyle(Color.syMuted)
                            .lineLimit(1)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .glassPillStyle()
                    } else {
                        Text(tag)
                            .font(.syCaption2.weight(.medium))
                            .foregroundStyle(Color.syMuted)
                            .lineLimit(1)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .overlay(RoundedRectangle(cornerRadius: 4, style: .continuous).strokeBorder(Color.syLine, lineWidth: 1))
                    }
                }
                Spacer(minLength: 4)
                if busy { WakeLoader() }
                if let p = issue.priority {
                    Image(systemName: priorityIcon(p))
                        .font(.syIcon(10))
                        .foregroundStyle(JiraStyle.priorityColor(p))
                        .frame(width: 20, height: 20)
                        .background(Circle().fill(JiraStyle.priorityColor(p).opacity(0.12)))
                        .help("Priority: \(p)")
                }
            }
            Text(parsed.title)
                .font(.syBody.weight(.medium))
                .foregroundStyle(done ? Color.syMuted : Color.syText)
                .lineLimit(3)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            if let parent = issue.parentKey {
                HStack(spacing: 4) {
                    Image(systemName: JiraStyle.typeIcon(issue.parentType)).foregroundStyle(JiraStyle.typeColor(issue.parentType))
                    Text(parent).font(.syCaption2.weight(.semibold).monospaced())
                    if let summary = issue.parentSummary { Text(summary).lineLimit(1) }
                }
                .font(.syCaption2)
                .foregroundStyle(Color.syDim)
                .help("Parent: \(parent)\(issue.parentSummary.map { " · \($0)" } ?? "")")
            }
            HStack(alignment: .bottom, spacing: 6) {
                if !issue.labels.isEmpty {
                    FlowLabels(labels: issue.labels)
                }
                Spacer(minLength: 4)
                if let children, children.total > 0 {
                    HStack(spacing: 3) {
                        Image(systemName: "list.bullet.indent")
                        Text("\(children.done)/\(children.total)").monospacedDigit()
                    }
                    .font(.syCaption2.weight(.medium))
                    .foregroundStyle(children.done == children.total ? Color.syGreen : Color.syMuted)
                    .help("\(children.done) of \(children.total) subtasks done")
                }
                if hidesAssignee {
                    EmptyView()
                } else if issue.assignee != nil {
                    Avatar(url: issue.assigneeAvatar, size: 22)
                        .overlay(Circle().strokeBorder(Color.white.opacity(scheme == .dark ? 0.18 : 0.9), lineWidth: 1.5))
                        .help(issue.assignee ?? "")
                } else {
                    Image(systemName: "person.crop.circle.dashed")
                        .font(.syIcon(18, weight: .regular))
                        .foregroundStyle(Color.syDim)
                        .help("Unassigned")
                }
            }
        }
        .padding(12)
        .workCard(hover: hover, accent: typeColor)
        .opacity(busy ? 0.6 : 1)
        .contentShape(shape)
        // A tap gesture, not a Button: a Button swallows the mouse-down and the card could not be dragged.
        .onTapGesture(perform: onOpen)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(named: "Open", onOpen)
        .onScrollSafeHover { h in
            withAnimation(Motion.fade) { hover = h }
        }
        .help("\(issue.key) · \(issue.summary) · \(issue.status)")
        .contextMenu {
            Button("Open in Jira") { openInBrowser(issue.url) }
            Button("Copy Key") { copyToPasteboard(issue.key) }
            Button("Copy Link") { copyToPasteboard(issue.url) }
        }
        .accessibilityLabel("\(issue.key), \(issue.summary), \(issue.status)")
    }

    private func priorityIcon(_ p: String) -> String {
        switch p.lowercased() {
        case "highest", "blocker", "critical": return "chevron.up.2"
        case "high", "major": return "chevron.up"
        case "medium": return "equal"
        case "low", "minor": return "chevron.down"
        default: return "chevron.down.2"
        }
    }
}

enum JiraMoveOutcome: Equatable {
    case landed, bounced
}

enum JiraTitle {
    static func split(_ summary: String) -> (tags: [String], title: String) {
        let separators: Set<Character> = ["_", "-", ":", "|", "–", "—", "/", " "]
        var rest = Substring(summary)
        var tags: [String] = []
        while true {
            rest = rest.drop { separators.contains($0) }
            guard rest.first == "[", let close = rest.firstIndex(of: "]") else { break }
            let tag = rest[rest.index(after: rest.startIndex)..<close].trimmingCharacters(in: .whitespaces)
            guard !tag.isEmpty, tag.count <= 24 else { break }
            tags.append(tag)
            rest = rest[rest.index(after: close)...]
        }
        let title = unwrap(rest.drop { separators.contains($0) }.trimmingCharacters(in: .whitespaces))
        guard !title.isEmpty else { return ([], unwrap(summary.trimmingCharacters(in: .whitespaces))) }
        return (tags, title)
    }

    static func unwrap(_ text: String) -> String {
        guard text.count > 2, text.first == "[", text.last == "]" else { return text }
        var depth = 0
        for (i, c) in text.enumerated() {
            if c == "[" { depth += 1 }
            if c == "]" {
                depth -= 1
                if depth == 0 && i < text.count - 1 { return text }
            }
        }
        guard depth == 0 else { return text }
        let inner = text.dropFirst().dropLast().trimmingCharacters(in: .whitespaces)
        return inner.isEmpty ? text : inner
    }
}

extension View {
    func jiraPill() -> some View { workPill() }
}

private struct FlowLabels: View {
    let labels: [String]

    var body: some View {
        ChipFlow(spacing: 4) { chips(labels) }
    }

    @ViewBuilder
    private func chips(_ list: [String]) -> some View {
        ForEach(list, id: \.self) { label in
            Text(label)
                .font(.syCaption2.weight(.medium))
                .foregroundStyle(Color.syIndigo)
                .lineLimit(1)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Capsule().fill(Color.syIndigo.opacity(0.12)))
        }
    }
}

private struct ChipFlow: Layout {
    var spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(subviews, width: proposal.width ?? .infinity)
        let width = rows.map(\.width).max() ?? 0
        let height = rows.map(\.height).reduce(0, +) + spacing * CGFloat(max(rows.count - 1, 0))
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in arrange(subviews, width: bounds.width) {
            var x = bounds.minX
            for (index, size) in zip(row.indices, row.sizes) {
                subviews[index].place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            y += row.height + spacing
        }
    }

    private struct Row {
        var indices: [Int] = []
        var sizes: [CGSize] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func arrange(_ subviews: Subviews, width: CGFloat) -> [Row] {
        var rows: [Row] = []
        var row = Row()
        for (index, subview) in subviews.enumerated() {
            var size = subview.sizeThatFits(.unspecified)
            size.width = min(size.width, width)
            let next = row.indices.isEmpty ? size.width : row.width + spacing + size.width
            if !row.indices.isEmpty, next > width {
                rows.append(row)
                row = Row()
            }
            row.width = row.indices.isEmpty ? size.width : row.width + spacing + size.width
            row.height = max(row.height, size.height)
            row.indices.append(index)
            row.sizes.append(size)
        }
        if !row.indices.isEmpty { rows.append(row) }
        return rows
    }
}

/// Full ticket for a board card, shown over the board. Clicking outside or pressing Esc closes it.
struct JiraIssueOverlay: View {
    let issue: JiraIssue
    let onClose: () -> Void
    let onChange: (JiraIssue) -> Void
    // The caches below are keyed by the work item's address: two Jira sites can share a key.
    @State private var trail: [JiraIssue] = []
    @State private var current: JiraIssue?
    @State private var details: [String: JiraIssue] = [:]
    @State private var parents: [String: JiraIssue] = [:]
    @State private var children: [String: [JiraIssue]] = [:]
    @State private var errors: [String: String] = [:]
    @State private var denied: Set<String> = []
    @State private var implementing = false
    @State private var prompts: [String: JiraImplementPrompt] = [:]
    @State private var description: JiraDescriptionDraft?
    @State private var leaving: (() -> Void)?
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorScheme) private var scheme

    /// Under glass the sheet is the content layer's colour (same hue as the panels), not the raised grey.
    private var glass: Bool { GlassChrome.isActive(reduceTransparency: reduceTransparency) }

    private var shown: JiraIssue { current ?? issue }

    private func leave(_ action: @escaping () -> Void) {
        if description?.changed == true { leaving = action } else { action() }
    }

    private func close() { leave(onClose) }

    private var full: JiraIssue? { details[shown.url] }
    /// The ticket is scrolled past its own header: shows the pinned title bar (glass only).
    @State private var scrolled = false

    /// Under glass the sheet sits one step above the content layer (same hue, a little lighter).
    private var sheetColor: Color {
        GlassChrome.contentColor(dark: scheme == .dark)
    }

    private var sheetLift: Color { Color.white.opacity(scheme == .dark ? 0.045 : 0.35) }

    /// Title, key and close, pinned to the top of the sheet once the ticket scrolls.
    private var pinnedHeader: some View {
        let ticket = full ?? shown
        return HStack(spacing: 10) {
            Text(ticket.key)
                .font(.system(size: 11.5, weight: .semibold).monospaced())
                .foregroundStyle(Color.syMuted)
            Text(ticket.summary)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color.syText)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 8)
            Button(action: close) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.syMuted)
                    .frame(width: 26, height: 26)
                    .glassPillStyle()
                    .contentShape(Circle())
            }
            .buttonStyle(PYPress())
            .accessibilityLabel("Close")
            .help("Close (Esc)")
        }
        .padding(.horizontal, 18)
        .frame(height: 46)
        .background(sheetColor.overlay(sheetLift))
        .overlay(alignment: .bottom) { Rectangle().fill(GlassChrome.cardRing(dark: scheme == .dark)).frame(height: 0.5) }
        .transition(.opacity)
    }

    var body: some View {
        GeometryReader { geo in
            let maxHeight = max(320, geo.size.height - 64)
            let radius: CGFloat = glass ? GlassChrome.panelRadius : 16
            ZStack {
                // Under glass a light scrim, so the board stays in the theme's colours behind the sheet.
                Color.black.opacity(glass ? 0.22 : 0.45)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture(perform: close)
                    .accessibilityLabel("Close")
                    .accessibilityAddTraits(.isButton)
                panel(maxHeight: maxHeight)
                    .overlay(alignment: .top) {
                        if glass, scrolled, !implementing { pinnedHeader }
                    }
                    .frame(width: min(920, geo.size.width - 64))
                    .background {
                        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
                        shape.fill(glass ? sheetColor : Color.syRaised)
                            .overlay { if glass { shape.fill(sheetLift) } }
                    }
                    .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(glass ? Color.white.opacity(scheme == .dark ? 0.12 : 0.6) : Color.syLineStrong, lineWidth: glass ? 0.5 : 1))
                    .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
                    .shadow(color: .black.opacity(glass ? 0.35 : 0.45), radius: 30, y: 12)
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .background {
            Button("Close") {
                if implementing {
                    withAnimation(Motion.fade) { implementing = false }
                } else if trail.isEmpty {
                    close()
                } else {
                    back()
                }
            }.keyboardShortcut(.cancelAction).hidden()
        }
        .task(id: shown.url) { await load(shown) }
        .confirmationDialog("Discard your changes?", isPresented: Binding(get: { leaving != nil }, set: { if !$0 { leaving = nil } }), presenting: leaving) { action in
            Button("Discard", role: .destructive, action: action)
            Button("Keep Editing", role: .cancel) {}
        } message: { _ in
            Text("The description of \(shown.key) has changes that aren’t saved to Jira.")
        }
    }

    private func load(_ target: JiraIssue) async {
        let id = target.url
        guard details[id] == nil || children[id] == nil else { return }
        errors[id] = nil
        denied.remove(id)
        let store = JiraConnections.shared
        var failure: String?
        for connection in JiraLinks.connections(for: target, preferred: issue.connectionID, in: store.connections) {
            guard let client = store.client(for: connection.id) else {
                failure = "\(connection.name) has no token. Reconnect it in Settings → Integrations."
                continue
            }
            do {
                try await load(target, from: client, connection: connection.id)
                return
            } catch {
                if Task.isCancelled { return }
                // No access with this account: another one on the same site may have it.
                if let status = (error as? APIError)?.status, status == 403 || status == 404 { continue }
                failure = error.localizedDescription
            }
        }
        if let failure { errors[id] = failure } else { denied.insert(id) }
    }

    private func load(_ target: JiraIssue, from client: JiraClient, connection: String) async throws {
        let id = target.url
        async let detail = client.issueWithParent(target.key)
        async let kids = client.children(of: target.key)
        var (loaded, parent) = try await detail
        loaded.connectionID = connection
        details[id] = loaded
        if var parent {
            parent.connectionID = connection
            parents[id] = parent
        }
        var merged = (try? await kids) ?? []
        for sub in loaded.subtasks ?? [] where !merged.contains(where: { $0.key == sub.key }) { merged.append(sub) }
        withAnimation(Motion.fade) {
            children[id] = merged.map { child in
                var c = child
                c.connectionID = connection
                return c
            }
        }
    }

    private func open(_ key: String) {
        guard key != shown.key else { return }
        let connection = full?.connectionID ?? shown.connectionID ?? issue.connectionID
        let target = details[shown.siteBase + "/browse/" + key]
            ?? children[shown.url]?.first { $0.key == key }
            ?? parents[shown.url].flatMap { $0.key == key ? $0 : nil }
            ?? details[shown.url]?.links?.first { $0.issue.key == key }?.issue
            ?? JiraBoardModel.shared.snap.issues.first { $0.key == key && $0.connectionID == connection }
            ?? JiraIssue(key: key, summary: shown.parentKey == key ? shown.parentSummary ?? "" : "", status: "", statusCategory: "",
                         type: shown.parentKey == key ? shown.parentType : nil, priority: nil, assignee: nil, assigneeAvatar: nil,
                         reporter: nil, description: "", url: shown.siteBase + "/browse/" + key, updated: nil)
        var next = target
        next.connectionID = connection
        show(next)
    }

    private func openLink(_ linked: JiraIssue) {
        guard linked.url != shown.url else { return }
        show(details[linked.url] ?? linked)
    }

    private func show(_ next: JiraIssue) {
        leave {
            trail.append(full ?? shown)
            current = next
        }
    }

    private func back() {
        leave {
            guard let previous = trail.popLast() else { return }
            current = trail.isEmpty && previous.url == issue.url ? nil : previous
        }
    }

    @ViewBuilder
    private func panel(maxHeight: CGFloat) -> some View {
        if implementing {
            let id = shown.url
            JiraImplementForm(issue: full ?? shown, kept: Binding(get: { prompts[id] ?? JiraImplementPrompt() }, set: { prompts[id] = $0 })) {
                withAnimation(Motion.fade) { implementing = false }
            } onStarted: {
                onClose()
            }
            .frame(height: min(maxHeight, 860))
        } else {
            // Sized to the ticket, scrolling only when it is taller than the window.
            FitHeightLayout(maxHeight: maxHeight) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        if let previous = trail.last {
                            JiraBackLink(issue: previous, action: back)
                                .padding(.horizontal, 18)
                                .padding(.top, 12)
                        }
                        if denied.contains(shown.url) {
                            JiraNoAccessView(issue: shown, onClose: onClose)
                        } else {
                            JiraIssueCard(
                                issue: full ?? shown,
                                flat: true,
                                onImplement: { leave { withAnimation(Motion.fade) { implementing = true } } },
                                onClose: close,
                                loadingDetails: full == nil && errors[shown.url] == nil,
                                editable: true,
                                onOpenRelated: open,
                                children: children[shown.url],
                                onDraft: { description = $0 }
                            ) { updated in
                                details[updated.url] = updated
                                if updated.siteBase == issue.siteBase { onChange(updated) }
                            }
                            .opensJiraLinks(openLink)
                            .id(shown.url)
                        }
                        if let error = errors[shown.url] {
                            Label(error, systemImage: "exclamationmark.triangle.fill").font(.syCaption).foregroundStyle(Color.syRed)
                                .padding(.horizontal, 18).padding(.bottom, 12)
                        }
                    }
                    .padding(6)
                }
                .modifier(ScrolledPastTop(scrolled: $scrolled.animation(Motion.fade)))
            }
        }
    }
}

/// Flips `scrolled` once the scroll view moves past its first ~40pt. A Bool transform, so it
/// updates only when the threshold is crossed, never per frame. No-op before macOS 15.
private struct ScrolledPastTop: ViewModifier {
    @Binding var scrolled: Bool

    func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            content.onScrollGeometryChange(for: Bool.self) { geo in
                geo.contentOffset.y + geo.contentInsets.top > 40
            } action: { _, past in
                scrolled = past
            }
        } else {
            content
        }
    }
}

private struct JiraBackLink: View {
    let issue: JiraIssue
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: "chevron.left").font(.syCaption.weight(.semibold))
                Text("Back to")
                Text(issue.key).font(.syCaption.weight(.semibold).monospaced())
                if !issue.summary.isEmpty { Text(issue.summary).lineLimit(1) }
            }
            .font(.syCaption)
            .foregroundStyle(hover ? Color.syText : Color.syMuted)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Capsule().fill(Color.syText.opacity(hover ? 0.08 : 0.05)))
            .contentShape(Capsule())
        }
        .buttonStyle(PYPress())
        .onScrollSafeHover { hover = $0 }
        .help("Back to \(issue.key) (Esc)")
    }
}

/// Gives its one child (a ScrollView) the child's natural height, capped at `maxHeight`,
/// so a short ticket gets a short panel and a long one scrolls.
private struct FitHeightLayout: Layout {
    let maxHeight: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let width = proposal.width
        let natural = child.sizeThatFits(ProposedViewSize(width: width, height: nil))
        return CGSize(width: width ?? natural.width, height: min(natural.height, maxHeight))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(width: bounds.width, height: bounds.height))
    }
}


struct JiraPerson: Identifiable, Hashable {
    let name: String
    let avatar: String?
    var id: String { name }

    var initials: String {
        let parts = name.split(whereSeparator: { $0 == " " || $0 == "." }).prefix(2)
        return parts.compactMap(\.first).map { String($0).uppercased() }.joined()
    }
}

struct JiraPersonAvatar: View {
    let person: JiraPerson
    var size: CGFloat = 24

    var body: some View {
        if person.avatar != nil {
            Avatar(url: person.avatar, size: size)
        } else {
            Text(person.initials)
                .font(.system(size: size * 0.4, weight: .semibold))
                .foregroundStyle(Color.white)
                .frame(width: size, height: size)
                .background(Circle().fill(Color.syIndigo))
        }
    }
}

/// The full assignee list behind the "+N" button: tick people to show only their issues.
struct JiraPeopleFilter: View {
    static let inline = 5
    static let unassigned = "\u{0}unassigned"

    let people: [JiraPerson]
    var me: String?
    let unassigned: Bool
    @Binding var selection: Set<String>
    @State private var query = ""
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    private var glass: Bool { GlassChrome.isActive(reduceTransparency: reduceTransparency) }

    private var filtered: [JiraPerson] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        return q.isEmpty ? people : people.filter { $0.name.lowercased().contains(q) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if people.count > 8 {
                TextField("Filter people", text: $query)
                    .glassSheetTextField()
                    .padding(10)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(filtered) { person in
                        row(key: person.name, title: person.name, note: person.name == me ? "you" : nil) { JiraPersonAvatar(person: person, size: 26) }
                    }
                    if unassigned, query.isEmpty {
                        row(key: Self.unassigned, title: "Unassigned") {
                            Image(systemName: "person.crop.circle")
                                .font(.system(size: 22))
                                .foregroundStyle(Color.syMuted)
                                .frame(width: 26, height: 26)
                        }
                    }
                }
                .padding(.vertical, 6)
            }
            .frame(maxHeight: 420)
            if !selection.isEmpty {
                Divider()
                Button("Clear") { selection = [] }
                    .glassSwitch { $0.buttonStyle(GlassPillButtonStyle()) } plain: { $0.buttonStyle(.borderless) }
                    .padding(10)
            }
        }
        .frame(width: 300)
        .glassSheetRoot()
    }

    private func row<Icon: View>(key: String, title: String, note: String? = nil, @ViewBuilder icon: () -> Icon) -> some View {
        let on = selection.contains(key)
        return Button {
            if on { selection.remove(key) } else { selection.insert(key) }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: on ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(on ? (glass ? Color.syText : Color.syAccent) : Color.syDim)
                    .font(.system(size: 16))
                icon()
                Text(title).font(.syBody).foregroundStyle(Color.syText).lineLimit(1)
                if let note {
                    Text(note)
                        .font(.syCaption2.weight(.semibold))
                        .foregroundStyle(Color.syAccent)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.syAccent.opacity(0.14)))
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background {
                if glass {
                    if on { GlassSelection() }
                } else {
                    RoundedRectangle(cornerRadius: 8).fill(on ? Color.syAccent.opacity(0.12) : Color.clear)
                }
            }
            .padding(.horizontal, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(JiraPeopleRowStyle())
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

private struct JiraPeopleRowStyle: ButtonStyle {
    @State private var hover = false
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorScheme) private var scheme

    func makeBody(configuration: Configuration) -> some View {
        let glass = GlassChrome.isActive(reduceTransparency: reduceTransparency)
        configuration.label
            .background(glass ? (hover || configuration.isPressed ? GlassChrome.hoverFill(dark: scheme == .dark) : Color.clear) : Color.syText.opacity(configuration.isPressed ? 0.1 : hover ? 0.06 : 0))
            .onScrollSafeHover { hover = $0 }
    }
}

/// Placeholder columns and cards shown while a board loads for the first time.
struct JiraBoardSkeleton: View {
    var columns: [String] = []

    var body: some View {
        let names = columns.isEmpty ? Array(repeating: "", count: 5) : columns
        ScrollView(.horizontal) {
            HStack(alignment: .top, spacing: 14) {
                    ForEach(Array(names.enumerated()), id: \.offset) { index, name in
                        VStack(alignment: .leading, spacing: 10) {
                            Group {
                                if name.isEmpty {
                                    ShimmerBar(width: 90, height: 12)
                                } else {
                                    Text(name).font(.syCallout.weight(.semibold)).foregroundStyle(Color.syMuted)
                                }
                            }
                            .padding(.horizontal, 4)
                            .padding(.top, 4)
                            .padding(.bottom, 2)
                            ForEach(0..<max(1, 4 - index % 3), id: \.self) { card in
                                VStack(alignment: .leading, spacing: 8) {
                                    ShimmerBar(width: 64, height: 10)
                                    ShimmerBar(height: 11)
                                    ShimmerBar(width: card % 2 == 0 ? 170 : 120, height: 11)
                                    HStack {
                                        Spacer()
                                        Circle().fill(Color.syLine).frame(width: 22, height: 22)
                                    }
                                }
                                .padding(12)
                                .workContainer(RoundedRectangle(cornerRadius: 14, style: .continuous), plainFill: Color.syRaised.opacity(0.8))
                            }
                        }
                        .padding(10)
                        .frame(width: 292, alignment: .top)
                        .frame(maxHeight: .infinity, alignment: .top)
                        .workContainer(RoundedRectangle(cornerRadius: 14, style: .continuous), plainFill: Color.syPanel.opacity(0.55))
                    }
            }
            .padding(18)
            .frame(maxHeight: .infinity, alignment: .top)
        }
        .scrollDisabled(true)
        .scrollIndicators(.hidden)
        .accessibilityElement()
        .accessibilityLabel("Loading board")
    }
}

extension JiraStyle {
    static func columnTint(index: Int, count: Int, issues: [JiraIssue]) -> Color {
        if !issues.isEmpty {
            var tally: [String: Int] = [:]
            for i in issues { tally[i.statusCategory, default: 0] += 1 }
            switch tally.max(by: { $0.value < $1.value })?.key {
            case "done": return .syGreen
            case "indeterminate": return .syAccent
            default: return .sySlate
            }
        }
        if index == 0 { return .sySlate }
        if index == count - 1 { return .syGreen }
        return .syAccent
    }
}

/// One circle in an overlapping avatar stack: a clean gap ring around the picture, accent when selected.
struct AvatarStackItem<Content: View>: View {
    var selected = false
    var size: CGFloat = 26
    @ViewBuilder let content: Content
    @State private var hover = false
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorScheme) private var scheme

    /// Gap ring: under glass it matches the content layer (not near-black) and a selected
    /// person gets a neutral text-coloured ring instead of the accent, per the one-selection rule.
    private var ring: Color {
        guard GlassChrome.isActive(reduceTransparency: reduceTransparency) else { return selected ? Color.syAccent : Color.syPanel }
        return selected ? Color.syText.opacity(0.85) : GlassChrome.contentColor(dark: scheme == .dark)
    }

    var body: some View {
        content
            .frame(width: size, height: size)
            .clipShape(Circle())
            .padding(2)
            .background(Circle().fill(ring))
            .animation(Motion.fade, value: hover)
            .onScrollSafeHover { hover = $0 }
            .contentShape(Circle())
    }
}

/// The board's assignee filter per Jira account. With nothing saved it starts as "only me" —
/// the user the account was connected with — and after that it remembers the last choice.
enum JiraBoardFilter {
    static func key(_ connection: String) -> String { "jira.board.assignees.v2.\(connection)" }

    static func load(_ connection: String?, me: String?, defaults: UserDefaults = .standard) -> Set<String> {
        guard let connection else { return [] }
        if let saved = defaults.stringArray(forKey: key(connection)) { return Set(saved) }
        guard let me, !me.isEmpty else { return [] }
        return [me]
    }

    static func hasSaved(_ connection: String?, defaults: UserDefaults = .standard) -> Bool {
        guard let connection else { return false }
        return defaults.object(forKey: key(connection)) != nil
    }

    static func save(_ value: Set<String>, for connection: String?, defaults: UserDefaults = .standard) {
        guard let connection else { return }
        defaults.set(value.sorted(), forKey: key(connection))
    }
}
