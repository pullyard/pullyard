import SwiftUI

struct ReposView: View {
    @Environment(AppModel.self) private var app
    @State private var repos: [RepoSummary] = []
    @State private var cursor: String?
    @State private var hasMore = false
    @State private var loading = false
    @State private var error: String?
    @State private var text = ""
    @State private var hideArchived = true
    @State private var refreshing = false
    @State private var lastUpdated: Date?
    @State private var rows = RowAppearTracker.shared("repos")
    @State private var loadedAccount: String?
    @State private var checkingCache = false
    @State private var loadingMore = false
    @State private var loadMoreError: String?

    private var visible: [RepoSummary] {
        let account = app.cacheAccount
        return repos.filter { RepoFocus.shared.includes($0.nameWithOwner, account: account) && (!hideArchived || !$0.isArchived) && (text.isEmpty || $0.nameWithOwner.localizedCaseInsensitiveContains(text) || ($0.description ?? "").localizedCaseInsensitiveContains(text)) }
    }

    var body: some View {
        VStack(spacing: 0) {
        if !Theme.usesGlass { FocusBanner() }
        ColumnList(selection: Binding(get: { app.detailRoot }, set: { app.select($0) }), items: visible, value: { Route.repo($0.ref ?? RepoRef(owner: "", name: "")) }) {
            if Theme.usesGlass, RepoFocus.shared.isActive(app.cacheAccount) {
                // Under glass the banner is the list's first row: it gets the same top inset as
                // the other columns and sits ~8pt above the first repository, not ~24pt.
                FocusBanner()
                    .padding(.bottom, -4)
                    .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
                    .selectionDisabled()
            }
            if let error, !repos.isEmpty { ListErrorNote(message: error) { await load() } }
            ForEach(visible) { r in
                RepoRow(repo: r)
                    .rowAppear(r.id, rows)
                    .tag(Route.repo(r.ref ?? RepoRef(owner: "", name: "")))
                    .glassListRow(selected: r.ref.map { app.detailRoot == Route.repo($0) } ?? false) { if let ref = r.ref { app.select(.repo(ref)) } }
                    .contextMenu {
                        Button("Open in Browser") { openInBrowser(r.url) }
                        Button("Copy Link") { copyToPasteboard(r.url) }
                        Button("Copy “gh repo clone”") { copyToPasteboard("gh repo clone \(r.nameWithOwner)") }
                    }
                    .onAppear { if r.id == repos.last?.id { Task { await loadMore() } } }
            }
            if let loadMoreError {
                LoadMoreErrorRow(message: loadMoreError) { await loadMore() }.listRowSeparator(.hidden)
            } else if loadingMore {
                LoadingMoreRow().listRowSeparator(.hidden)
            }
        }
        .overlay {
            if loading && !checkingCache && repos.isEmpty {
                SkeletonRows(avatar: false)
            } else if let error, repos.isEmpty {
                ListErrorNote(message: error, centered: true) { await load() }
            } else if visible.isEmpty, !loading, !checkingCache, error == nil {
                let archivedHidden = hideArchived && repos.contains(where: \.isArchived)
                ListEmptyNote(
                    title: archivedHidden ? "No active repositories" : "No repositories",
                    message: archivedHidden ? "Archived repositories are hidden." : "Repositories you can access show up here.",
                    filter: text
                ) { text = "" }
            }
        }
        }
        .liveRefresh(updated: lastUpdated, refreshing: refreshing, error: repos.isEmpty ? nil : error) { await load() }
        .toolbarSearch(text: $text, prompt: "Filter repositories")
        .columnTitle("Repositories", subtitle: visible.isEmpty ? "" : plural(visible.count, "repository", "repositories") + (hasMore ? "+" : ""))
        .panelToolbar {
            ToolbarItem {
                Toggle(isOn: $hideArchived) { Label("Hide archived", systemImage: "archivebox") }
                    .help("Hide archived")
            }
        }
        .task(id: "\(app.cacheAccount ?? "")|\(app.api != nil)") {
            if loadedAccount != app.cacheAccount {
                repos = []
                cursor = nil
                hasMore = false
                lastUpdated = nil
            }
            if repos.isEmpty { await load(first: true) }
        }
        .onChange(of: app.refreshTick) { Task { await load() } }
        .onChange(of: text) { _, t in
            if !t.isEmpty, hasMore { Task { await loadAll() } }
        }
    }

    private func load(first: Bool = false) async {
        guard let api = app.api else { return }
        let account = app.cacheAccount
        var cached = false
        loading = true
        refreshing = true
        defer {
            loading = false
            refreshing = false
        }
        async let request = api.repos(after: nil)
        var snap: ListSnapshot<[RepoSummary]>?
        if first, repos.isEmpty {
            checkingCache = true
            snap = await ListCache.load([RepoSummary].self, account: account, key: "repos")
            checkingCache = false
        }
        if let snap, repos.isEmpty, app.api === api {
            cached = true
            rows.ingest(snap.value.map(\.id), mode: .silent)
            repos = snap.value
            loadedAccount = account
            lastUpdated = snap.saved
        }
        do {
            let r = try await request
            guard app.api === api else { return }
            let keep = !cached && loadedAccount == account && repos.count > r.nodes.count ? Array(repos.dropFirst(r.nodes.count)).filter { n in !r.nodes.contains { $0.id == n.id } } : []
            rows.ingest(r.nodes.map(\.id), mode: first && !cached ? .cascade : .refresh)
            repos = r.nodes + keep
            loadedAccount = account
            ListCache.save(r.nodes, account: account, key: "repos")
            if keep.isEmpty {
                cursor = r.pageInfo.endCursor
                hasMore = r.pageInfo.hasNextPage
            }
            lastUpdated = Date()
            error = nil
        } catch {
            if isCancellation(error) { return }
            self.error = error.localizedDescription
        }
    }

    private func loadMore() async {
        guard let api = app.api, hasMore, !loading, !loadingMore else { return }
        loadingMore = true
        loadMoreError = nil
        defer { loadingMore = false }
        do {
            let r = try await api.repos(after: cursor)
            guard app.api === api else { return }
            let known = Set(repos.map(\.id))
            let added = r.nodes.filter { !known.contains($0.id) }
            rows.ingest(added.map(\.id), mode: .append)
            repos += added
            cursor = r.pageInfo.endCursor
            hasMore = r.pageInfo.hasNextPage
        } catch {
            if !isCancellation(error), app.api === api { loadMoreError = error.localizedDescription }
        }
    }

    private func loadAll() async {
        var guardCount = 0
        while hasMore, loadMoreError == nil, guardCount < 20 {
            await loadMore()
            guardCount += 1
        }
    }
}

struct RepoRow: View {
    let repo: RepoSummary

    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Text(repo.nameWithOwner).font(.syBody).fontWeight(.medium).foregroundStyle(Color.syText).lineLimit(1).help(repo.nameWithOwner)
                    if repo.isPrivate { Image(systemName: "lock.fill").font(.syIcon(10, weight: .medium)).foregroundStyle(Color.syDim).accessibilityLabel("Private") }
                    if repo.isArchived { ChipView(text: "archived", color: .syAmber) }
                    if repo.isFork { Image(systemName: "tuningfork").font(.syCaption2).foregroundStyle(Color.syDim).accessibilityLabel("Fork") }
                    JiraRepoBadge(full: repo.nameWithOwner)
                }
                if let d = repo.description, !d.isEmpty {
                    Text(d).font(.syCaption).foregroundStyle(Color.syMuted).lineLimit(2)
                }
                HStack(spacing: 10) {
                    if let lang = repo.primaryLanguage {
                        HStack(spacing: 3) {
                            Circle().fill(Color(hex: lang.color ?? "#888")).frame(width: 8, height: 8)
                            Text(lang.name).foregroundStyle(Color.syMuted).lineLimit(1)
                        }
                        .layoutPriority(-1)
                    }
                    if repo.pullRequests.totalCount > 0 { Label("\(repo.pullRequests.totalCount)", systemImage: "arrow.triangle.pull").labelStyle(RepoMetaLabelStyle()).accessibilityLabel(plural(repo.pullRequests.totalCount, "pull request", "pull requests")) }
                    if repo.issues.totalCount > 0 { Label("\(repo.issues.totalCount)", systemImage: "smallcircle.filled.circle").labelStyle(RepoMetaLabelStyle()).accessibilityLabel(plural(repo.issues.totalCount, "issue", "issues")) }
                    if repo.stargazerCount > 0 { Label("\(repo.stargazerCount)", systemImage: "star").labelStyle(RepoMetaLabelStyle()).accessibilityLabel(plural(repo.stargazerCount, "star", "stars")) }
                    Spacer(minLength: 4)
                    Text(Fmt.rel(repo.pushedAt)).foregroundStyle(Color.syDim).lineLimit(1).fixedSize()
                }
                .font(.syCaption)
                .lineLimit(1)
            }
        }
        .padding(.vertical, 4)
    }
}

private struct RepoMetaLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 3) {
            configuration.icon
            configuration.title.monospacedDigit()
        }
        .foregroundStyle(Color.syMuted)
        .lineLimit(1)
        .fixedSize()
    }
}

enum RepoTab: String, CaseIterable, Identifiable {
    case code, pr, issue
    var id: String { rawValue }
}

struct RepoDetailView: View {
    let repo: RepoRef
    @Environment(AppModel.self) private var app
    @State private var info: RepoInfoResponse.R?
    @State private var tab: RepoTab = .code
    @State private var feedback = CopyFeedback()
    @State private var stateFilter: StateFilter = .open
    @State private var model: SearchListModel
    @State private var code: RepoCodeModel?
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    init(repo: RepoRef) {
        self.repo = repo
        _model = State(initialValue: SearchListModel(rows: .shared("repo|\(repo.full)")))
    }

    private var query: String {
        ["repo:\(repo.full)", "is:\(tab == .issue ? "issue" : "pr")", stateFilter.query, "sort:updated-desc"].filter { !$0.isEmpty }.joined(separator: " ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Rectangle().fill(Color.syLine).frame(height: 1)
            switch tab {
            case .code:
                if let code {
                    RepoCodeView(model: code, defaultBranch: info?.defaultBranchRef?.name ?? (info == nil ? nil : "HEAD"))
                } else {
                    LoadingView()
                }
            case .pr, .issue:
                itemsList
            }
        }
        .detailTitle(repo.name, subtitle: repo.owner)
        .panelToolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    feedback.copy("gh repo clone \(repo.full)")
                } label: { Label("Copy clone", systemImage: feedback.copied ? "checkmark" : "terminal").contentTransition(.symbolEffect(.replace)) }
                    .help("Copy “gh repo clone”")
                Button { openInBrowser(code?.webURL ?? "https://github.com/\(repo.full)") } label: { Label("Open in browser", systemImage: "safari") }
                    .help("Open in browser")
            }
        }
        .task(id: repo) {
            if code == nil, let api = app.api {
                let model = RepoCodeModel(repo: repo, api: api)
                code = model
                if let request = app.pendingCode, request.repo == repo {
                    app.pendingCode = nil
                    tab = .code
                    model.ref = request.ref
                    Task { await model.start(at: request) }
                }
            }
            info = try? await app.api?.repoInfo(repo)
            if info == nil { info = nil }
        }
        .task(id: query) {
            if tab != .code { await model.load(api: app.api, account: app.cacheAccount, query: query) }
        }
        .onChange(of: app.refreshTick) {
            Task {
                if tab != .code { await model.load(api: app.api, account: app.cacheAccount, query: query) }
                else if let code { await code.refresh() }
            }
        }
        .onLiveTick {
            if tab != .code { await model.load(api: app.api, account: app.cacheAccount, query: query, silent: true) }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 12) {
                IconTile(systemImage: info?.isPrivate == true ? "lock.fill" : "book.closed.fill", color: .syMuted, size: 36)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(repo.full).font(.syTitle2.weight(.semibold)).foregroundStyle(Color.syText).textSelection(.enabled)
                        if info?.isPrivate == true { ChipView(text: "private", color: .syMuted, icon: "lock.fill") }
                    }
                    if let d = info?.description, !d.isEmpty { Text(d).foregroundStyle(Color.syMuted).lineLimit(2) }
                    if let info {
                        HStack(spacing: 6) {
                            ChipView(text: "\(info.stargazerCount)", color: .syAmber, icon: "star.fill")
                            ChipView(text: "\(info.forkCount)", color: .sySky, icon: "tuningfork")
                            if let branch = info.defaultBranchRef?.name { ChipView(text: branch, color: .syTeal, icon: "arrow.branch", mono: true) }
                            JiraRepoChip(repo: repo)
                        }
                        .padding(.top, 2)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .workCardFill(radius: 12, plain: .syRaised)
            HStack {
                TabStrip(items: [
                    TabItem(id: RepoTab.code, title: "Code", icon: "chevron.left.forwardslash.chevron.right"),
                    TabItem(id: RepoTab.pr, title: "Pull requests", icon: "arrow.triangle.pull", badge: info.map { "\($0.pullRequests.totalCount)" }),
                    TabItem(id: RepoTab.issue, title: "Issues", icon: "smallcircle.filled.circle", badge: info.map { "\($0.issues.totalCount)" })
                ], selection: $tab)
                .padding(.leading, -16)
                if tab != .code {
                    Picker("", selection: $stateFilter) {
                        ForEach(StateFilter.allCases) { Text($0.title).tag($0) }
                    }
                    .labelsHidden()
                    .frame(width: 130)
                }
            }
            .padding(.top, 2)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var itemsList: some View {
        List {
            if let e = model.error, !model.items.isEmpty { ListErrorNote(message: e) { await model.load(api: app.api, account: app.cacheAccount, query: query) } }
            ForEach(model.items) { item in
                NavigationLink(value: item.route) { ItemRow(item: item, showRepo: false).rowAppear(item.id, model.rows) }
                    .contextMenu { ItemContextMenu(item: item) }
                    .onAppear { if item.id == model.items.last?.id { Task { await model.loadMore(api: app.api) } } }
            }
            if let e = model.loadMoreError {
                LoadMoreErrorRow(message: e) { await model.loadMore(api: app.api) }.listRowSeparator(.hidden)
            } else if model.loadingMore {
                LoadingMoreRow().listRowSeparator(.hidden)
            }
        }
        // Under glass the list sits on the shell's content layer, not on its own opaque table background.
        .scrollContentBackground(GlassChrome.isActive(reduceTransparency: reduceTransparency) ? .hidden : .automatic)
        .overlay {
            if model.loading && model.items.isEmpty {
                SkeletonRows()
            } else if let e = model.error, model.items.isEmpty {
                ListErrorNote(message: e, centered: true) { await model.load(api: app.api, account: app.cacheAccount, query: query) }
            } else if model.items.isEmpty, !model.loading {
                let noun = tab == .issue ? "issues" : "pull requests"
                ListEmptyNote(title: stateFilter == .all ? "No \(noun)" : "No \(stateFilter.title.lowercased()) \(noun)", message: "\(noun.prefix(1).uppercased() + noun.dropFirst()) in \(repo.full) show up here.")
            }
        }
        .liveRefresh(updated: model.lastUpdated, refreshing: model.refreshing, error: model.items.isEmpty ? nil : model.error) {
            await model.load(api: app.api, account: app.cacheAccount, query: query, silent: true)
        }
    }
}
