import SwiftUI

struct PRDetailView: View {
    let ref: ItemRef
    @Environment(AppModel.self) private var app
    @State private var model: PRDetailModel?

    var body: some View {
        Group {
            if let model = model ?? app.cachedPRModel(ref) {
                if model.notPR {
                    IssueDetailView(ref: ref)
                } else if let pr = model.pr {
                    PRDetailContent(model: model, pr: pr)
                } else if let e = model.error {
                    ErrorStateView(title: "Couldn’t open \(app.provider.numberPrefix)\(ref.number)", message: e) { Task { await model.load() } }
                } else if model.tab == .stack, let tree = model.stackTree, let node = model.preview {
                    StackPreviewContent(model: model, node: node, tree: tree)
                } else {
                    LoadingView()
                }
            } else {
                LoadingView()
            }
        }
        .task(id: "\(ref.repo.full)#\(ref.number)|\(app.account?.id ?? app.user?.login ?? "")") {
            let m = app.prModel(ref)
            model = m
            await m?.load(live: m?.pr != nil)
        }
        .onChange(of: app.refreshTick) {
            Task { await model?.load(full: true) }
        }
        .onLiveTick { await model?.load(live: true) }
    }
}

enum PRConfirm: Identifiable {
    case approve, revokeApproval, close, deleteBranch, disableAutoMerge, rerunFailed, dequeue
    var id: Int { hashValue }
}

struct PRDetailContent: View {
    @Bindable var model: PRDetailModel
    let pr: PullRequestDetail
    @Environment(AppModel.self) private var app
    @Environment(\.liveFront) private var front
    @State private var showReview = false
    @State private var reviewEvent = "COMMENT"
    @State private var showMerge = false
    @State private var showEdit = false
    @State private var showReviewers = false
    @State private var confirm: PRConfirm?
    @State private var approving = false
    @State private var showFix = false
    @State private var closeLoop: CloseLoopRequest?
    @State private var showDrafts = false
    @State private var ciFix: CIFixRequest?
    @State private var showReviewPanel = false
    @Environment(\.glassShellToolbar) private var glassShell
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var glass: Bool { PRGlass.isOn(reduceTransparency) }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                PRHeaderView(model: model, pr: pr, onMerge: { showMerge = true }, onRequestReview: { showReviewers = true }, onFixChecks: pr.isOpen && model.features.claude ? { ciFix = CIFixRequest() } : nil, onRerun: canRerun ? { confirm = .rerunFailed } : nil)
                if model.features.requestReviewers {
                    ReReviewBanner(model: model, pr: pr) { showReviewers = true }
                }
                if model.features.claude {
                    ClaudeFixBanner(pr: pr) { showFix = true }
                    CloseLoopBanner(model: model, pr: pr) { closeLoop = CloseLoopRequest(preselected: $0) }
                }
                HStack(spacing: 0) {
                    TabStrip(items: tabItems, selection: $model.tab, shortcuts: true, glassInset: PRGlass.inset)
                    if model.tab == .conversation {
                        ConversationSortMenu().padding(.trailing, glass ? PRGlass.inset : 12)
                    }
                }
                .padding(.top, 6)
                .padding(.bottom, glass ? 4 : 0)
            }
            .background { PYBackdrop(tints: [pr.visualState.color, .syAccent], base: .clear, strength: 1.2).equatable() }
            if !glass { Divider() }
            PageDeck {
                ForEach(PRTab.allCases) { tab in
                    if model.visitedTabs.contains(tab), tab != .stack || model.tab == .stack {
                        tabContent(tab)
                            .deckPage(tab, active: model.tab == tab)
                            .opacity(model.tab == tab ? 1 : 0)
                            .allowsHitTesting(model.tab == tab)
                            .disabled(model.tab != tab)
                            .accessibilityHidden(model.tab != tab)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
        }
        .detailTitle("\(model.ref.repo.name) \(model.provider.numberPrefix)\(pr.number)", subtitle: "\(pr.baseRefName) ← \(pr.headRefName)")
        .task(id: pr.url) {
            app.noteCanonical(model.ref, url: pr.url)
            QueueStore.shared.markSeen(model.ref)
        }
        .onDisappear { QueueStore.shared.markSeen(model.ref) }
        .onChange(of: "\(pr.headRefOid)|\(pr.rollup?.state ?? "")", initial: true) {
            app.claude.evaluateFix(model.ref, head: pr.headRefOid, ci: pr.rollup?.state, failed: pr.checks.filter { $0.outcome == .failure }.count)
        }
        .onChange(of: model.pendingIntent, initial: true) { _, intent in
            guard let intent else { return }
            model.pendingIntent = nil
            guard pr.isOpen else { return }
            switch intent {
            case .merge: showMerge = true
            case .fixChecks: if model.features.claude { ciFix = CIFixRequest() }
            case .fixComments: if model.features.claude { showFix = true }
            }
        }
        .focusedSceneValue(\.prActions, front ? actions : nil)
        .background {
            Button { showReviewPanel.toggle() } label: { EmptyView() }
                .keyboardShortcut("i", modifiers: [.command, .option])
                .opacity(0)
                .frame(width: 0, height: 0)
                .disabled(!pr.isOpen)
                .accessibilityHidden(true)
        }
        .panelToolbar(id: "pr-detail") { toolbar }
        .modifier(ReviewPanelHost(isPresented: $showReviewPanel) {
            ReviewPanel(model: model, pr: pr) { showReviewPanel = false }
        })
        .sheet(isPresented: $showReview) { ReviewSheet(model: model, pr: pr, initialEvent: reviewEvent) }
        .sheet(isPresented: $showMerge) { MergeSheet(model: model, pr: pr) }
        .sheet(isPresented: $showEdit) { EditPRSheet(model: model, pr: pr) }
        .onChange(of: model.reviewNudge) {
            reviewEvent = "COMMENT"
            showReview = true
        }
        .sheet(isPresented: $showReviewers) { ReviewersSheet(model: model) }
        .sheet(isPresented: $showFix) { FixWithClaudeSheet(model: model, pr: pr) }
        .sheet(item: $closeLoop) { CloseLoopSheet(model: model, pr: pr, preselected: $0.preselected) }
        .sheet(isPresented: $showDrafts) { ReviewDraftsSheet(model: model, pr: pr) }
        .sheet(item: $ciFix) { FixWithClaudeSheet(model: model, pr: pr, ci: $0) }
        .sheet(isPresented: $model.showResolveConflicts) { ResolveConflictsSheet(model: model, pr: pr) }
        .sheet(item: $model.replyThread) { ReplySheet(model: model, thread: $0) }
        .alert(model.actionErrorTitle ?? "Couldn’t finish that", isPresented: Binding(get: { model.actionError != nil && model.sheetDepth == 0 }, set: { if !$0 { model.actionError = nil } })) {
            Button("OK") {}
        } message: {
            Text(model.actionError ?? "")
        }
        .confirmationDialog(confirmTitle, isPresented: Binding(get: { confirm != nil }, set: { if !$0 { confirm = nil } }), presenting: confirm) { c in
            Button(confirmButton(c), role: c == .approve || c == .rerunFailed || c == .revokeApproval ? nil : .destructive) { perform(c) }
            Button("Cancel", role: .cancel) {}
        }
    }

    private var actions: PRActions {
        let failing = pr.checks.contains { $0.outcome == .failure }
        return PRActions(
            ref: model.ref,
            number: pr.number,
            isOpen: pr.isOpen,
            canReview: pr.viewerCanApprove ?? !pr.viewerDidAuthor,
            canMerge: canMerge,
            hasFailing: failing,
            unviewed: model.unviewedCount,
            writeReview: { reviewEvent = "COMMENT"; showReview = true },
            approve: { confirm = .approve },
            requestChanges: { reviewEvent = "REQUEST_CHANGES"; showReview = true },
            merge: { showMerge = true },
            fixWithAgent: { if model.features.claude { showFix = true } },
            fixChecks: { if model.features.claude { ciFix = CIFixRequest() } },
            rerunFailed: { if canRerun { confirm = .rerunFailed } },
            markAllViewed: {
                guard model.features.viewedFiles else { return }
                Task {
                    await model.markAllViewed()
                    app.showToast("Marked all files viewed")
                }
            },
            openInBrowser: { openInBrowser(pr.url) },
            copyLink: { copy(pr.url, "Copied link") },
            copyCheckout: { copy(checkoutCommand, "Copied checkout command") }
        )
    }

    @ViewBuilder
    private func tabContent(_ tab: PRTab) -> some View {
        switch tab {
        case .conversation: ConversationTab(model: model, pr: pr)
        case .commits: CommitsTab(model: model, pr: pr)
        case .checks: ChecksTab(model: model, pr: pr, onFix: { ciFix = $0 }, onRerun: { confirm = .rerunFailed })
        case .files: FilesTab(model: model)
        case .stack:
            if let tree = model.stackTree {
                StackTab(model: model, tree: tree)
            } else {
                LoadingView()
            }
        case .jira: JiraTab(pr: pr, repo: model.ref.repo)
        }
    }

    private var tabItems: [TabItem<PRTab>] {
        var items = [
            TabItem(id: PRTab.conversation, title: "Conversation", icon: "bubble.left.and.bubble.right", badge: commentsBadge),
            TabItem(id: PRTab.commits, title: "Commits", icon: "point.3.connected.trianglepath.dotted", badge: "\(pr.allCommits.totalCount ?? pr.allCommits.nodes.count)"),
            TabItem(id: PRTab.checks, title: model.features.checksTitle, icon: "checklist", badge: checksSummary, badgeColor: checksColor, badgeLabel: checksSpoken),
            TabItem(id: PRTab.files, title: "Files changed", icon: "doc.text", badge: "\(pr.changedFiles)")
        ]
        if let tree = model.stackTree {
            items.append(TabItem(id: PRTab.stack, title: "Stack", icon: "square.stack.3d.up", badge: "\(tree.count)"))
        }
        let jiraKeys = JiraTab.keys(for: pr)
        if JiraConnections.shared.isConfigured || !jiraKeys.isEmpty {
            items.append(TabItem(id: PRTab.jira, title: "Jira", icon: "ticket", badge: jiraKeys.first))
        }
        return items
    }

    private var commentsBadge: String? {
        let unresolved = pr.reviewThreads.nodes.filter { !$0.isResolved && !$0.isOutdated }.count
        let more = model.hiddenThreadCount > 0 ? "+" : ""
        return unresolved > 0 || !more.isEmpty ? "\(unresolved)\(more)" : nil
    }

    private var checksColor: Color {
        let checks = pr.checks
        if checks.contains(where: { $0.outcome == .failure }) { return .ghRed }
        if checks.contains(where: { $0.outcome == .pending }) { return .ghYellow }
        return checks.isEmpty ? .secondary : .ghGreen
    }

    private var checksSpoken: String {
        let checks = pr.checks
        let failed = checks.filter { $0.outcome == .failure }.count
        let pending = checks.filter { $0.outcome == .pending }.count
        if checks.isEmpty { return "no checks" }
        if failed > 0 { return "\(failed) failing" }
        if pending > 0 { return "\(pending) running" }
        return "all \(checks.count) passed"
    }

    private var checksSummary: String {
        let checks = pr.checks
        if checks.isEmpty { return "0" }
        let failed = checks.filter { $0.outcome == .failure }.count
        let pending = checks.filter { $0.outcome == .pending }.count
        if failed > 0 { return "\(failed) failing" }
        if pending > 0 { return "\(pending) running" }
        return "\(checks.count)"
    }

    private var confirmTitle: String {
        switch confirm {
        case .approve: return model.pending.isEmpty ? "Approve this \(model.provider.requestTitle)?" : "Approve and submit \(plural(model.pending.count, "pending comment", "pending comments"))?"
        case .revokeApproval: return "Revoke your approval?"
        case .close: return "Close \(model.provider.requestTitle) without merging?"
        case .deleteBranch: return "Delete branch \(pr.headRefName)?"
        case .disableAutoMerge: return "Disable auto-merge?"
        case .dequeue: return "Remove from the \(model.features.queueTitle)?"
        case .rerunFailed:
            let runs = Set(pr.checks.filter { $0.outcome == .failure }.compactMap(\.runId)).count
            return "Re-run failed jobs in \(plural(runs, "workflow run", "workflow runs"))?"
        case nil: return ""
        }
    }

    private func confirmButton(_ c: PRConfirm) -> String {
        switch c {
        case .approve: return model.pending.isEmpty ? "Approve" : "Approve and submit"
        case .revokeApproval: return "Revoke approval"
        case .close: return "Close \(model.provider.requestTitle)"
        case .deleteBranch: return "Delete branch"
        case .disableAutoMerge: return "Disable"
        case .dequeue: return "Remove"
        case .rerunFailed: return "Re-run failed jobs"
        }
    }

    private func perform(_ c: PRConfirm) {
        Task {
            switch c {
            case .approve:
                approving = true
                defer { approving = false }
                if await model.submitReview(event: "APPROVE", body: "") {
                    app.announceReview("APPROVE", ref: model.ref, number: "\(model.provider.numberPrefix)\(pr.number)")
                }
            case .revokeApproval: await model.revokeApproval()
            case .close: await model.simple(.close)
            case .deleteBranch: await model.deleteBranch()
            case .disableAutoMerge: await model.simple(.disableAutoMerge)
            case .dequeue: if await model.simple(.dequeue) { app.showToast("Removed from the \(model.features.queueTitle)") }
            case .rerunFailed: await model.rerunFailed()
            }
        }
    }

    private var checkoutCommand: String {
        switch model.provider {
        case .gitlab: return "glab mr checkout \(pr.number) -R \(model.ref.repo.full)"
        case .github, .githubEnterprise: return "gh pr checkout \(pr.number) -R \(model.ref.repo.full)"
        default: return "git fetch origin \(pr.headRefName) && git checkout \(pr.headRefName)"
        }
    }

    private var canMerge: Bool {
        pr.isOpen && !pr.isDraft && model.canWrite
    }

    private var canRerun: Bool {
        model.features.rerunChecks && model.canWrite && pr.checks.contains { $0.outcome == .failure && $0.runId != nil }
    }

    private var hasFailingChecks: Bool {
        pr.checks.contains { $0.outcome == .failure }
    }

    @ToolbarContentBuilder
    private var toolbar: some CustomizableToolbarContent {
        if pr.isOpen {
            ToolbarItem(id: "pr.review", placement: .primaryAction) {
                if glassShell {
                    PRToolbarSplitMenu(title: reviewTitle, systemImage: "checkmark.bubble", primary: {
                        reviewEvent = "COMMENT"
                        showReview = true
                    }) { reviewMenuItems }
                    .help(reviewHelp)
                } else {
                    Menu {
                        reviewMenuItems
                    } label: {
                        Label(reviewTitle, systemImage: "checkmark.bubble")
                    } primaryAction: {
                        reviewEvent = "COMMENT"
                        showReview = true
                    }
                    .labelStyle(.titleAndIcon)
                    .help(reviewHelp)
                }
            }
        }
        if pr.isOpen, model.features.claude, let job = fixJob {
            ToolbarItem(id: "pr.fix", placement: .primaryAction) {
                if glassShell {
                    PRToolbarSplitMenu(title: job.title, systemImage: "wrench.and.screwdriver", primary: { runFix(job) }) { fixMenuItems }
                        .help(job.help)
                } else {
                    Menu {
                        fixMenuItems
                    } label: {
                        Label(job.title, systemImage: "wrench.and.screwdriver")
                    } primaryAction: {
                        runFix(job)
                    }
                    .labelStyle(.titleAndIcon)
                    .help(job.help)
                }
            }
        }
        ToolbarItem(id: "pr.more", placement: .primaryAction) {
            Menu {
                Button(model.provider.isGitHub && model.provider != .githubEnterprise ? "Open on GitHub" : "Open on \(model.features.serviceTitle)") { openInBrowser(pr.url) }
                Button(model.loading || model.busy ? "Refreshing…" : "Refresh") { Task { await model.load(full: true) } }
                    .disabled(model.loading || model.busy)
                if pr.isOpen {
                    Button(showReviewPanel ? "Hide Review Panel" : "Show Review Panel") { showReviewPanel.toggle() }
                    if model.features.requestReviewers {
                        Button("Request Review…") { showReviewers = true }
                    }
                }
                if pr.isOpen, model.features.claude, fixJob == nil {
                    Menu("Fix with Agent") { fixMenuItems }
                }
                Divider()
                moreMenu
            } label: {
                Label("More", systemImage: "ellipsis.circle")
            }
            .menuIndicator(.hidden)
            .help(moreHelp)
        }
    }

    private var reviewTitle: String {
        approving ? "Approving…" : model.pending.isEmpty ? "Review" : "Review (\(model.pending.count))"
    }

    private var reviewHelp: String {
        model.pending.isEmpty ? "Write a review (⇧⌘R)" : "Submit review with \(plural(model.pending.count, "pending comment", "pending comments")) (⇧⌘R)"
    }

    @ViewBuilder
    private var reviewMenuItems: some View {
        Button("Write Review…") { reviewEvent = "COMMENT"; showReview = true }
        Button(showReviewPanel ? "Hide Review Panel" : "Review in Side Panel") { showReviewPanel.toggle() }
        if ClaudeLauncher.claudeBinary != nil {
            Button("Draft Comments with Agent…") { showDrafts = true }
        }
        if pr.reviewThreads.nodes.contains(where: { !$0.isResolved && $0.viewerCanReply }) {
            Button("Reply and Resolve Threads…") {
                closeLoop = CloseLoopRequest(preselected: app.claude.reviewFixes[model.ref]?.threadIDs ?? [])
            }
        }
        if pr.viewerCanApprove ?? !pr.viewerDidAuthor, pr.viewerApproved != true {
            Button("Approve") { confirm = .approve }
        }
        if pr.viewerCanApprove ?? !pr.viewerDidAuthor {
            Button("Request Changes…") { reviewEvent = "REQUEST_CHANGES"; showReview = true }
        }
        if model.features.revokeApproval, pr.viewerApproved == true {
            Button("Revoke Approval") { confirm = .revokeApproval }
        }
        if model.features.requestReviewers {
            Divider()
            Button("Request Review…") { showReviewers = true }
        }
    }

    private var fixJob: AgentFixJob? {
        AgentFixJob.pick(unresolved: pr.reviewThreads.nodes.filter { !$0.isResolved && !$0.isOutdated }.count, failing: pr.checks.filter { $0.outcome == .failure }.count, conflicts: model.features.localConflicts && MergeConflicts.applies(pr))
    }

    @ViewBuilder
    private var fixMenuItems: some View {
        Button("Review Comments…") { showFix = true }
        Button("Failing Checks…") { ciFix = CIFixRequest() }
            .disabled(!hasFailingChecks)
        Button("Conflicts…") { model.showResolveConflicts = true }
            .disabled(!MergeConflicts.applies(pr))
    }

    private func runFix(_ job: AgentFixJob) {
        switch job {
        case .comments: showFix = true
        case .checks: ciFix = CIFixRequest()
        case .conflicts: model.showResolveConflicts = true
        }
    }

    private var moreHelp: String {
        if let error = model.refreshError { return "More actions · last refresh failed: \(error)" }
        guard let updated = model.lastUpdated else { return "Open in browser, refresh and more" }
        return "Open in browser, refresh and more · updated \(RefreshText.ago(updated, now: Date()))"
    }

    @ViewBuilder
    private var moreMenu: some View {
        Button("Copy Link") { copy(pr.url, "Copied link") }
        if model.provider.isGitHub {
            Button("Copy Short Link") { app.copyShortLink(ShortLink.ref(url: pr.url) ?? model.ref) }
            Button("Copy “gh pr checkout \(pr.number)”" as String) { copy("gh pr checkout \(pr.number) -R \(model.ref.repo.full)", "Copied checkout command") }
        } else if model.provider == .gitlab {
            Button("Copy “glab mr checkout \(pr.number)”" as String) { copy("glab mr checkout \(pr.number) -R \(model.ref.repo.full)", "Copied checkout command") }
        }
        Button("Copy Branch Name") { copy(pr.headRefName, "Copied \(pr.headRefName)") }
        Divider()
        if pr.viewerCanUpdate, model.features.editing {
            Button("Edit Title and Description…") { showEdit = true }
        }
        if pr.isOpen {
            if pr.viewerCanUpdate, model.features.draftToggle {
                if pr.isDraft {
                    Button(model.provider == .gitlab ? "Mark as ready" : "Ready for review") { Task { if await model.simple(.readyForReview) { app.showToast("Marked ready for review") } } }
                } else {
                    Button(model.provider == .gitlab ? "Mark as draft" : "Convert to draft") { Task { if await model.simple(.convertToDraft) { app.showToast("Converted to draft") } } }
                }
            }
            if model.features.claude, model.features.localConflicts, MergeConflicts.applies(pr) {
                Button("Resolve Conflicts with Agent…") { model.showResolveConflicts = true }
            }
            if model.features.updateBranch, model.provider == .gitlab ? pr.mergeStateStatus == "BEHIND" : pr.mergeStateStatus == "BEHIND" || pr.mergeStateStatus == "BLOCKED" || pr.mergeStateStatus == "UNSTABLE" {
                Button(model.provider == .gitlab ? "Rebase onto \(pr.baseRefName)" : "Update branch from \(pr.baseRefName)") { Task { if await model.simple(.updateBranch) { app.showToast(model.provider == .gitlab ? "Rebase started" : "Branch updated from \(pr.baseRefName)") } } }
            }
            if pr.autoMergeRequest != nil {
                Button("Disable Auto-Merge") { confirm = .disableAutoMerge }
            }
            if model.features.mergeQueue, pr.mergeQueueEntry != nil, pr.viewerCanUpdate {
                Button("Remove from \(model.features.queueTitle)…") { confirm = .dequeue }
            }
            Divider()
            if pr.viewerCanUpdate {
                Button("Close \(model.provider.requestTitle)…") { confirm = .close }
            }
        } else if !pr.merged, pr.viewerCanUpdate, model.features.reopen {
            Button("Reopen \(model.provider.requestTitle)") { Task { if await model.simple(.reopen) { app.showToast(model.provider == .gitlab ? "Merge request reopened" : "Pull request reopened") } } }
        }
        if model.features.deleteBranch, !pr.isOpen, pr.headRef != nil, model.canWrite {
            Button("Delete Branch \(pr.headRefName)…") { confirm = .deleteBranch }
        }
    }
}

extension PRDetailContent {
    fileprivate func copy(_ value: String, _ message: String) {
        copyToPasteboard(value, announce: false)
        app.showToast(message)
    }
}

struct StackPreviewContent: View {
    let model: PRDetailModel
    let node: StackNode
    let tree: StackTree

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(node.title).font(.syTitle2.weight(.semibold)).lineLimit(1)
                    Text(verbatim: "#\(node.number)").font(.syTitle2).foregroundStyle(Color.syDim)
                    PYLoader(size: 12, label: "Loading pull request")
                }
                HStack(spacing: 8) {
                    StateBadge(state: node.visualState)
                    Text(node.author ?? "").fontWeight(.semibold)
                    BranchChip(name: node.baseRefName)
                    Image(systemName: "arrow.left").font(.syCaption).foregroundStyle(Color.syDim)
                    BranchChip(name: node.headRefName)
                    Spacer(minLength: 0)
                    ShimmerBar(width: 70, height: 12)
                }
                .font(.syCallout)
                .lineLimit(1)
                StackStrip(tree: tree, repo: model.ref.repo) {}
                ShimmerBar(height: 30, radius: 9)
                ShimmerBar(height: 30, radius: 9)
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            HStack(spacing: 14) {
                ForEach([96, 80, 70, 110], id: \.self) { ShimmerBar(width: CGFloat($0), height: 14) }
                Label("Stack", systemImage: "square.stack.3d.up").font(.syCallout.weight(.semibold))
                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
            .padding(.top, 6)
            Divider()
            StackTab(model: model, tree: tree)
        }
        .detailTitle("\(model.ref.repo.name) \(model.provider.numberPrefix)\(node.number)", subtitle: "\(node.baseRefName) ← \(node.headRefName)")
    }
}

struct PRHeaderView: View {
    let model: PRDetailModel
    let pr: PullRequestDetail
    let onMerge: () -> Void
    var onRequestReview: () -> Void = {}
    var onFixChecks: (() -> Void)?
    var onRerun: (() -> Void)?
    @State private var jiraFollowUp = JiraFollowUpLoader()

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(pr.title).font(.syTitle2.weight(.semibold)).textSelection(.enabled)
                Text(verbatim: "\(model.provider.numberPrefix)\(pr.number)").font(.syTitle2).foregroundStyle(Color.syDim)
                if model.provider.isGitHub {
                    ShortLinkButton(ref: ShortLink.ref(url: pr.url) ?? model.ref)
                }
                Spacer(minLength: 8)
                AgentRunChip(ref: model.ref, open: pr.isOpen, onFixAgain: onFixChecks)
            }
            HStack(spacing: 8) {
                StateBadge(state: pr.visualState)
                Avatar(url: pr.author?.avatarUrl, size: 18)
                Text(pr.author?.login ?? "ghost").fontWeight(.semibold)
                BranchChip(name: pr.baseRefName)
                Image(systemName: "arrow.left").font(.syCaption).foregroundStyle(Color.syDim)
                BranchChip(name: pr.headRefName)
                if let stat = model.diffStat {
                    DiffStat(additions: stat.additions, deletions: stat.deletions)
                }
                Spacer(minLength: 0)
                Text(Fmt.rel(pr.createdAt)).foregroundStyle(Color.syMuted).help(Fmt.full.string(from: pr.createdAt))
            }
            .font(.syCallout)
            .lineLimit(1)
            if !pr.labels.nodes.isEmpty || !model.reviewers.isEmpty || !pr.assignees.nodes.isEmpty {
                FlowLayout(spacing: 6, lineSpacing: 6) {
                    ForEach(pr.labels.nodes, id: \.name) { LabelChip(label: $0) }
                    if !model.reviewers.isEmpty {
                        Text("Reviewers:").font(.syCaption).foregroundStyle(Color.syMuted).padding(.leading, pr.labels.nodes.isEmpty ? 0 : 6)
                        ForEach(model.reviewers, id: \.login) { r in
                            ReviewerBadge(login: r.login, avatar: r.avatar, state: r.state)
                        }
                    }
                    if !pr.assignees.nodes.isEmpty {
                        Text("Assignees:").font(.syCaption).foregroundStyle(Color.syMuted).padding(.leading, 6)
                        ForEach(pr.assignees.nodes, id: \.login) { a in
                            Avatar(url: a.avatarUrl, size: 18).help(a.login)
                        }
                    }
                }
            }
            if let tree = model.stackTree {
                StackStrip(tree: tree, repo: model.ref.repo) { model.tab = .stack }
                    .transition(.opacity)
            }
            if pr.isOpen {
                RiskStrip(model: model, risks: model.risks)
            }
            JiraMergeFollowUp(pr: pr, loader: jiraFollowUp)
            MergeStatusBar(model: model, pr: pr, onMerge: onMerge, onRequestReview: onRequestReview, onFixChecks: onFixChecks, onRerun: onRerun)
        }
        .animation(Motion.smooth, value: model.stackTree)
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .task(id: "\(pr.url)|\(pr.merged)") { await jiraFollowUp.load(pr, repo: model.ref.repo) }
    }
}

struct StackStrip: View {
    let tree: StackTree
    let repo: RepoRef
    let onShow: () -> Void
    @Environment(AppModel.self) private var app

    var body: some View {
        let line = tree.line
        let index = line.firstIndex { $0.number == tree.current } ?? 0
        let ups = (tree.children[tree.current] ?? []).compactMap { tree.nodes[$0] }
        HStack(spacing: 8) {
            Button(action: onShow) {
                HStack(spacing: 8) {
                    Image(systemName: "square.stack.3d.up.fill").foregroundStyle(Color.syIndigo)
                    Text("Stack").fontWeight(.semibold)
                    Text("\(index + 1) of \(line.count)").foregroundStyle(Color.syMuted)
                    HStack(spacing: 3) {
                        ForEach(line) { s in
                            Capsule()
                                .fill(s.number == tree.current ? Color.syIndigo : s.visualState.color.opacity(0.55))
                                .frame(width: s.number == tree.current ? 18 : 10, height: 5)
                        }
                    }
                    if tree.count > line.count {
                        Text("+\(tree.count - line.count)").font(.syCaption).foregroundStyle(Color.syMuted)
                            .help(plural(tree.count - line.count, "more pull request on another branch of the stack", "more pull requests on other branches of the stack"))
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(PYPress())
            .help("Show the whole stack")
            if let down = tree.parent[tree.current].flatMap({ tree.nodes[$0] }) {
                navButton(down, icon: "chevron.down", help: "Down the stack")
            }
            if ups.count == 1, let up = ups.first {
                navButton(up, icon: "chevron.up", help: "Up the stack")
            } else if ups.count > 1 {
                Menu {
                    ForEach(ups) { s in
                        Button("#\(s.number) \(s.title)" as String) { app.open(.pr(ItemRef(repo: repo, number: s.number))) }
                    }
                } label: {
                    Label("\(ups.count)", systemImage: "chevron.up").labelStyle(.titleAndIcon).font(.syCaption.weight(.medium))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("Up the stack: \(ups.count) pull requests are stacked on this one")
                .accessibilityLabel("Up the stack: \(ups.count) pull requests are stacked on this one")
            }
            Button(action: onShow) {
                Image(systemName: "chevron.right").font(.syCaption2).foregroundStyle(Color.syDim)
            }
            .buttonStyle(PYPress())
            .help("Show stack")
            .accessibilityLabel("Show stack")
        }
        .font(.syCallout)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 9).fill(Color.syIndigo.opacity(0.06)))
    }

    private func navButton(_ s: StackNode, icon: String, help: String) -> some View {
        Button {
            app.open(.pr(ItemRef(repo: repo, number: s.number)))
        } label: {
            Label("#\(s.number)" as String, systemImage: icon).labelStyle(.titleAndIcon).font(.syCaption.weight(.medium))
        }
        .buttonStyle(.borderless)
        .help("\(help): #\(s.number) \(s.title)" as String)
        .accessibilityLabel(Text(verbatim: "\(help): #\(s.number) \(s.title)"))
    }
}

struct BranchChip: View {
    let name: String
    var color: Color = .sySky
    @State private var feedback = CopyFeedback()

    var body: some View {
        Button {
            feedback.copy(name)
        } label: {
            HStack(spacing: 4) {
                if feedback.copied {
                    DrawOnCheck(size: 9, color: color, ring: false)
                        .transition(.opacity)
                }
                Text(name)
            }
                .font(.syCaption.monospaced())
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Capsule().fill(color.opacity(0.12)))
                .foregroundStyle(color)
                .contentShape(Capsule())
        }
        .buttonStyle(PYPress())
        .help("Copy branch name")
        .accessibilityLabel("Branch \(name)")
        .accessibilityHint("Copies the branch name")
    }
}

struct ReviewerBadge: View {
    let login: String
    let avatar: String?
    let state: String

    var body: some View {
        HStack(spacing: 3) {
            Avatar(url: avatar, size: 18)
            Group {
                switch state {
                case "APPROVED": Image(systemName: "checkmark").foregroundStyle(Color.ghGreen)
                case "CHANGES_REQUESTED": Image(systemName: "plusminus").foregroundStyle(Color.ghRed)
                case "COMMENTED": Image(systemName: "text.bubble").foregroundStyle(Color.syMuted)
                default: Image(systemName: "circle.fill").font(.system(size: 6)).foregroundStyle(Color.ghYellow)
                }
            }
            .font(.syCaption.weight(.semibold))
        }
        .help("\(login): \(stateTitle)")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(login): \(stateTitle)")
    }

    private var stateTitle: String {
        switch state {
        case "APPROVED": return "approved"
        case "CHANGES_REQUESTED": return "changes requested"
        case "COMMENTED": return "commented"
        case "DISMISSED": return "dismissed"
        default: return "review pending"
        }
    }
}

struct MergeStatusBar: View {
    let model: PRDetailModel
    let pr: PullRequestDetail
    let onMerge: () -> Void
    var onRequestReview: () -> Void = {}
    var onFixChecks: (() -> Void)?
    var onRerun: (() -> Void)?
    @Environment(AppModel.self) private var app
    @AppStorage("pr.mergeRequirementsExpanded") private var expanded = true
    @State private var showConflicts = false
    @State private var showMet = false
    @State private var readyMoment = false
    private static var celebrated: Set<String> = []

    var body: some View {
        if pr.isOpen {
            let requirements = model.requirements
            let s = Self.status(pr, requirements: requirements)
            let clean = isClean(s, requirements: requirements)
            let open = clean ? showMet : expanded
            VStack(alignment: .leading, spacing: 6) {
                if clean {
                    readyLine(requirements: requirements, open: open)
                        .transition(.opacity)
                } else {
                    blockedLine(s, requirements: requirements, open: open)
                        .transition(.opacity)
                }
                if open, !requirements.isEmpty {
                    MergeRequirementsList(requirements: requirements, ownership: model.ownership, canPerform: canPerform, perform: perform, agentFix: agentFix, rerun: onRerun)
                        .padding(.bottom, clean ? 6 : 0)
                        .transition(.opacity)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, clean ? 0 : 8)
            .modifier(MergeBarBackground(color: s.color, ready: clean))
            .animation(Motion.settle, value: clean)
            .animation(Motion.settle, value: s.text)
            .accessibilityElement(children: .contain)
            .onChange(of: clean) { was, now in
                guard !was, now, Self.celebrated.insert(pr.url).inserted else { return }
                readyMoment = true
            }
        }
    }

    private func isClean(_ s: (icon: String, color: Color, text: String, ready: Bool), requirements: [MergeRequirement]) -> Bool {
        guard s.ready, s.icon == "checkmark.circle.fill", pr.autoMergeRequest == nil, model.canWrite, !pr.isDraft else { return false }
        if model.features.localConflicts, MergeConflicts.applies(pr) { return false }
        return !requirements.contains { $0.state.blocks || $0.state == .advisory }
    }

    private var readyFacts: [String] {
        var parts: [String] = []
        if pr.reviewDecision == "APPROVED" { parts.append("approved") }
        let checks = pr.checks
        if !checks.isEmpty, !checks.contains(where: { $0.outcome == .failure || $0.outcome == .pending }) { parts.append("checks passed") }
        if pr.mergeable != "CONFLICTING" { parts.append("no conflicts") }
        return parts
    }

    private func readyLine(requirements: [MergeRequirement], open: Bool) -> some View {
        let facts = readyFacts
        return HStack(spacing: 8) {
            CompletionMark(size: 13, color: .ghGreen, play: readyMoment).accessibilityHidden(true)
            Text("Ready to merge").font(.syCallout.weight(.medium)).foregroundStyle(Color.syText)
            if !facts.isEmpty {
                Text("· " + facts.joined(separator: " · "))
                    .font(.syCallout)
                    .foregroundStyle(Color.syMuted)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 8)
            Button("Merge…", action: onMerge)
                .prGlassPrimary(.syGreenFill)
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
                .tint(Color.syGreenFill)
                .help("Ready to merge (⇧⌘M)")
            if !requirements.isEmpty {
                expandToggle(open: open) { showMet.toggle() }
            }
        }
        .frame(minHeight: 32)
    }

    private func blockedLine(_ s: (icon: String, color: Color, text: String, ready: Bool), requirements: [MergeRequirement], open: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: s.icon).foregroundStyle(s.color).contentTransition(.symbolEffect(.replace)).accessibilityHidden(true)
            Text(s.text).font(.syCallout).lineLimit(2)
            if let auto = pr.autoMergeRequest {
                Text("· auto-merge enabled" + (auto.mergeMethod.map { " (\(MergeMethod(rawValue: $0)?.title ?? $0))" } ?? ""))
                    .font(.syCallout).foregroundStyle(Color.ghGreen)
            }
            checksBadge
            Spacer()
            if model.features.localConflicts, MergeConflicts.applies(pr) {
                Button(conflictsTitle) { showConflicts = true }
                    .prGlassSecondary()
                    .controlSize(.small)
                    .help("Show the conflicting files")
                    .popover(isPresented: $showConflicts, arrowEdge: .bottom) { conflictsPopover }
            }
            if !open || requirements.isEmpty, model.features.updateBranch, pr.mergeStateStatus == "BEHIND", model.canWrite || pr.viewerCanUpdate {
                Button(model.features.updateBranchTitle) {
                    Task { if await model.simple(.updateBranch) { app.showToast(model.provider == .gitlab ? "Rebase started" : "Branch updated from \(pr.baseRefName)") } }
                }
                .prGlassSecondary()
                .controlSize(.small)
            }
            if !open || requirements.isEmpty, pr.isDraft, pr.viewerCanUpdate, model.features.draftToggle {
                Button(model.provider == .gitlab ? "Mark as ready" : "Ready for review") {
                    Task { if await model.simple(.readyForReview) { app.showToast("Marked ready for review") } }
                }
                .prGlassSecondary()
                .controlSize(.small)
                .help("Mark this draft as ready for review")
            }
            if model.canWrite, !pr.isDraft {
                if s.ready {
                    Button("Merge…", action: onMerge)
                        .prGlassPrimary(.syGreenFill)
                        .controlSize(.small)
                        .buttonStyle(.borderedProminent)
                        .tint(Color.syGreenFill)
                        .help("\(s.text) (⇧⌘M)")
                } else {
                    Button("Merge…", action: onMerge)
                        .prGlassSecondary()
                        .controlSize(.small)
                        .help("Not ready to merge: \(s.text) (⇧⌘M)")
                }
            }
            if !requirements.isEmpty {
                expandToggle(open: open) { expanded.toggle() }
            }
        }
    }

    private func expandToggle(open: Bool, toggle: @escaping () -> Void) -> some View {
        Button {
            withAnimation(Motion.smooth) { toggle() }
        } label: {
            Image(systemName: "chevron.down")
                .rotationEffect(.degrees(open ? 0 : -90))
                .font(.syCaption.weight(.semibold))
                .foregroundStyle(Color.syMuted)
                .frame(width: 18, height: 18)
                .contentShape(Rectangle())
        }
        .buttonStyle(PYPress())
        .help(open ? "Hide merge requirements" : "Show merge requirements")
        .accessibilityLabel(open ? "Hide merge requirements" : "Show merge requirements")
    }

    private func canPerform(_ action: RequirementAction) -> Bool {
        switch action {
        case .requestReview: return model.features.requestReviewers && (model.canWrite || pr.viewerDidAuthor)
        case .updateBranch: return model.features.updateBranch && (model.canWrite || pr.viewerCanUpdate)
        case .readyForReview: return model.features.draftToggle && pr.viewerCanUpdate
        case .showConflicts: return !MergeConflicts.applies(pr)
        case .showChecks, .showConversation: return true
        }
    }

    private func agentFix(_ kind: RequirementKind) -> (() -> Void)? {
        switch kind {
        case .conflicts where model.features.claude && model.features.localConflicts && MergeConflicts.applies(pr): return { model.showResolveConflicts = true }
        case .checks, .optionalChecks: return onFixChecks
        default: return nil
        }
    }

    private var conflictsPopover: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Conflicts with \(pr.baseRefName)").font(.syHeadline)
            switch model.conflicts {
            case .files(let files)?:
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(files, id: \.self) { file in
                            Label(file, systemImage: "exclamationmark.triangle")
                                .font(.syCallout.monospaced())
                                .foregroundStyle(Color.syText)
                                .lineLimit(1)
                                .truncationMode(.head)
                                .help(file)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 220)
            case .checking?:
                HStack(spacing: 6) {
                    PYLoader(size: 12)
                    Text("Checking which files conflict…").font(.syCallout).foregroundStyle(Color.syMuted)
                }
            case .noClone?:
                Text("Choose a local clone to see which files conflict.").font(.syCallout).foregroundStyle(Color.syMuted)
            case .unavailable(let reason)?:
                Text(reason).font(.syCallout).foregroundStyle(Color.syMuted)
            case nil:
                Text("\(model.features.serviceTitle) reports conflicts with the base branch.").font(.syCallout).foregroundStyle(Color.syMuted)
            }
            HStack {
                Button("Show in conversation") {
                    showConflicts = false
                    model.tab = .conversation
                    model.scrollToLatestToken += 1
                }
                .prGlassSecondary()
                Spacer()
                Button("Resolve with agent…") {
                    showConflicts = false
                    model.showResolveConflicts = true
                }
                .prGlassPrimary(.syAgentFill)
                .buttonStyle(.borderedProminent)
                .tint(Color.syAgentFill)
            }
            .controlSize(.small)
        }
        .padding(14)
        .frame(width: 380)
        .glassSheetRoot()
    }

    private func perform(_ action: RequirementAction) {
        switch action {
        case .requestReview: onRequestReview()
        case .showChecks: model.tab = .checks
        case .showConversation: model.nextUnresolvedThread()
        case .showConflicts:
            model.tab = .conversation
            model.scrollToLatestToken += 1
        case .updateBranch:
            Task { if await model.simple(.updateBranch) { app.showToast("Branch updated from \(pr.baseRefName)") } }
        case .readyForReview:
            Task { if await model.simple(.readyForReview) { app.showToast("Marked ready for review") } }
        }
    }

    @ViewBuilder
    private var checksBadge: some View {
        let checks = pr.checks
        if !checks.isEmpty {
            let failed = checks.filter { $0.outcome == .failure }.count
            let pending = checks.filter { $0.outcome == .pending }.count
            let ok = checks.filter { $0.outcome == .success }.count
            Button {
                model.tab = .checks
            } label: {
                HStack(spacing: 4) {
                    if failed > 0 { StatusChip(text: "\(failed) failing", icon: "xmark.circle.fill", color: .ghRed) }
                    if pending > 0 { StatusChip(text: "\(pending) running", icon: "circle.dashed", color: .syAmberInk) }
                    if ok > 0 || (failed == 0 && pending == 0) { StatusChip(text: "\(ok) passing", icon: "checkmark.circle.fill", color: .ghGreen) }
                }
            }
            .buttonStyle(PYPress())
            .help(model.features.checksTitle)
            .accessibilityLabel(model.features.checksTitle)
            .accessibilityValue("\(failed) failed, \(pending) pending, \(ok) passed")
        }
    }

    private var conflictsTitle: String {
        let count = model.conflicts?.files.count ?? 0
        return count > 0 ? "View \(plural(count, "conflict", "conflicts"))" : "View conflicts"
    }

    static func status(_ pr: PullRequestDetail, requirements: [MergeRequirement] = []) -> (icon: String, color: Color, text: String, ready: Bool) {
        let breakdown = MergeReadiness.checks(pr.checks, rules: nil)
        let noun = breakdown.requiredKnown ? "required check" : "check"
        let failedChecks = breakdown.failedRequired.count
        let pendingChecks = breakdown.runningRequired.count
        let failedChecksText = failedChecks == 1 ? "1 \(noun) failed" : "\(failedChecks) \(noun)s failed"
        let pendingChecksText = pendingChecks == 1 ? "1 \(noun) is still running" : "\(pendingChecks) \(noun)s are still running"
        let unstableFailed = pr.checks.filter { $0.outcome == .failure }.count
        let unstablePending = pr.checks.filter { $0.outcome == .pending }.count
        if pr.isDraft { return ("pencil.circle", .sySlate, "Draft — mark it ready for review to merge", false) }
        if let entry = pr.mergeQueueEntry {
            let text = pr.forgeMerge == nil ? entry.summary : entry.summary.replacingOccurrences(of: "Merge queue", with: "Merge train").replacingOccurrences(of: "Queued to merge", with: "In the merge train")
            return (entry.failing ? "exclamationmark.triangle.fill" : "tray.full", entry.failing ? .ghRed : .ghGreen, text, false)
        }
        if pr.mergeable == "CONFLICTING" || pr.mergeStateStatus == "DIRTY" {
            return ("exclamationmark.triangle.fill", .ghRed, "Has conflicts with \(pr.baseRefName)", false)
        }
        switch pr.mergeStateStatus {
        case "BEHIND": return ("arrow.down.circle", .ghYellow, "Branch is behind \(pr.baseRefName)", false)
        case "BLOCKED":
            if let blocker = pr.mergeBlocker {
                let pipeline = blocker.hasPrefix("Pipeline")
                return (pipeline && failedChecks == 0 ? "clock" : "lock.circle", .ghYellow, pipeline && failedChecks > 0 ? failedChecksText : blocker, false)
            }
            switch pr.reviewDecision {
            case "CHANGES_REQUESTED": return ("plusminus.circle.fill", .ghRed, "Changes requested", false)
            case "REVIEW_REQUIRED": return ("eye.circle", .ghYellow, "Review required", false)
            default:
                if failedChecks > 0 { return ("xmark.circle.fill", .ghRed, failedChecksText, false) }
                if let first = requirements.first(where: { $0.state == .missing }) { return ("lock.circle", .ghYellow, first.title, false) }
                if pendingChecks > 0 { return ("clock", .ghYellow, pendingChecksText, false) }
                if let first = requirements.first(where: { $0.state == .pending }) { return ("clock", .ghYellow, first.title, false) }
                return ("lock.circle", .ghYellow, "Blocked by branch protection", false)
            }
        case "UNSTABLE":
            let text = unstableFailed == 1 ? "1 check failed" : "\(unstableFailed) checks failed"
            if unstableFailed > 0 { return ("exclamationmark.circle", .ghYellow, "Can be merged, but " + text, true) }
            if unstablePending > 0 { return ("clock", .ghYellow, unstablePending == 1 ? "1 check is still running" : "\(unstablePending) checks are still running", true) }
            return ("checkmark.circle.fill", .ghGreen, "Ready to merge", true)
        case "CLEAN", "HAS_HOOKS": return ("checkmark.circle.fill", .ghGreen, "Ready to merge", true)
        default: return ("hourglass", .sySlate, "Checking mergeability…", false)
        }
    }
}

/// "N unresolved · Next": bordered button with glass off, a floating glass capsule under glass.
private struct NextThreadButtonStyle: ViewModifier {
    let glass: Bool
    func body(content: Content) -> some View {
        if glass {
            content.buttonStyle(PYPress())
        } else {
            content.buttonStyle(.bordered).controlSize(.small)
        }
    }
}

private struct PRNextPillLabel: ViewModifier {
    let on: Bool
    func body(content: Content) -> some View {
        if on {
            content
                .foregroundStyle(Color.syText)
                .padding(.horizontal, 11)
                .frame(height: 26)
                .pyGlassCapsule(outline: false)
                .environment(\.glassOverScroll, true)
        } else {
            content
        }
    }
}

/// Merge-readiness banner: classic tinted card with glass off; the design's rounded tinted
/// banner (colour @ .12, 0.5pt ring @ .25) under glass.
private struct MergeBarBackground: ViewModifier {
    let color: Color
    var ready = false
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        if PRGlass.isOn(reduceTransparency) {
            // Green @ .12 over the blue/violet content layer mixes to grey; the ready banner
            // gets a stronger wash so it reads green.
            content.prGlassBanner(color, fill: ready ? 0.18 : 0.12)
        } else {
            content
                .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(color.opacity(Tint.subtle)))
                .overlay(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).strokeBorder(color.opacity(Tint.strong), lineWidth: 1))
        }
    }
}

struct ConversationTab: View {
    let model: PRDetailModel
    let pr: PullRequestDetail
    @Environment(AppModel.self) private var app
    @AppStorage(ConversationOrder.key) private var newestFirst = true
    @AppStorage(ConversationBots.key) private var hideBots = false
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var text: String { model.commentDraft }

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 0) {
            HTMLView(html: model.html, scrollToLatestToken: model.scrollToLatestToken, focusThreadToken: model.threadFocusToken, onAction: handle, onLink: openLink)
                .liveRefresh(updated: model.lastUpdated, refreshing: model.loading, footer: false, web: true, button: false) { await model.load(full: true) }
                .task(id: "\(newestFirst)|\(hideBots)") { model.renderHTML() }
                .overlay(alignment: .bottomTrailing) {
                    let open = pr.reviewThreads.nodes.filter { !$0.isResolved }.count
                    if open > 0 {
                        Button { model.nextUnresolvedThread() } label: {
                            Label(open == 1 ? "1 unresolved · Next" : "\(open) unresolved · Next", systemImage: "arrow.down.circle")
                                .font(.syCaption.weight(.medium))
                                .modifier(PRNextPillLabel(on: glass))
                        }
                        .modifier(NextThreadButtonStyle(glass: glass))
                        .keyboardShortcut(.downArrow, modifiers: [.command, .option])
                        .help("Jump to the next unresolved thread (⌥⌘↓)")
                        .padding(10)
                    }
                }
            if glass {
                PRGlassComposer(text: $model.commentDraft, placeholder: "Comment (Markdown) — ⌘↩ to send", minHeight: 38, raised: true) {
                    PRRoundSendButton(text: text, busy: model.busy, action: send)
                }
                .padding(.horizontal, PRGlass.inset)
                .padding(.top, 6)
                .padding(.bottom, 12)
            } else {
                Divider()
                HStack(alignment: .bottom, spacing: 8) {
                    ComposerBox(text: $model.commentDraft, placeholder: "Comment (Markdown) — ⌘↩ to send", minHeight: 56).frame(height: 64)
                    VStack(spacing: 6) {
                        CommentSendButton(text: text, busy: model.busy, action: send)
                    }
                }
                .padding(10)
            }
        }
    }

    private var glass: Bool { PRGlass.isOn(reduceTransparency) }

    private func send() {
        let body = text
        Task {
            if await model.comment(body) { model.commentDraft = "" }
        }
    }

    private func handle(_ type: String, _ id: String) {
        switch type {
        case "reply":
            model.replyThread = pr.reviewThreads.nodes.first { $0.id == id }
        case "resolve":
            Task { await model.setResolved(id, true) }
        case "unresolve":
            Task { await model.setResolved(id, false) }
        case "file":
            model.revealFile(id)
            Task { await model.loadFiles() }
        case "resolveConflicts":
            model.showResolveConflicts = true
        case "chooseClone":
            model.chooseLocalClone()
        case "rescanConflicts":
            model.rescanConflicts()
        case "toggleBots":
            hideBots.toggle()
        default:
            break
        }
    }

    private func openLink(_ url: URL) {
        if url.host == "github.com", url.path == "/" || url.path.isEmpty { return }
        if let route = GitHubURL.parse(url.absoluteString, allowShort: false) {
            app.open(route, push: true)
        } else {
            LinkBrowser.open(url)
        }
    }
}

struct CommitsTab: View {
    let model: PRDetailModel
    let pr: PullRequestDetail
    @Environment(AppModel.self) private var app

    private var days: [(title: String, commits: [CommitInfoNode])] {
        let cal = Calendar.current
        var order: [String] = []
        var map: [String: [CommitInfoNode]] = [:]
        for node in pr.allCommits.nodes.reversed() {
            let date = node.commit.committedDate
            let title: String
            if cal.isDateInToday(date) { title = "Today" }
            else if cal.isDateInYesterday(date) { title = "Yesterday" }
            else { title = date.formatted(.dateTime.weekday(.wide).month(.abbreviated).day()) }
            if map[title] == nil { order.append(title) }
            map[title, default: []].append(node)
        }
        return order.map { ($0, map[$0] ?? []) }
    }

    var body: some View {
        let reviewed = model.lastReviewed?.oid
        List {
            if (pr.allCommits.totalCount ?? 0) > pr.allCommits.nodes.count {
                Label("Showing the latest \(pr.allCommits.nodes.count) of \(pr.allCommits.totalCount ?? 0) commits", systemImage: "clock.arrow.circlepath")
                    .font(.syCaption)
                    .foregroundStyle(Color.syMuted)
            }
            ForEach(days, id: \.title) { day in
                Section {
                    ForEach(Array(day.commits.enumerated()), id: \.element.commit.oid) { index, node in
                        let c = node.commit
                        if c.oid == reviewed {
                            reviewMarker
                        }
                        NavigationLink(value: Route.commit(model.ref.repo, c.oid)) {
                            CommitTimelineRow(commit: node, first: index == 0, last: index == day.commits.count - 1, tint: .syDim)
                                .rowAppear(c.oid, model.commitRows)
                        }
                        .listRowSeparator(.hidden)
                        .listRowInsets(EdgeInsets(top: 0, leading: 14, bottom: 0, trailing: 14))
                        .contextMenu {
                            Button("Copy SHA") {
                                copyToPasteboard(c.oid, announce: false)
                                app.showToast("Copied \(c.abbreviatedOid)")
                            }
                            Button("Open in Browser") { openInBrowser(c.url) }
                        }
                    }
                } header: {
                    Text(day.title)
                        .font(.sySubheadline.weight(.medium))
                        .foregroundStyle(Color.syMuted)
                }
            }
            if (pr.allCommits.totalCount ?? 0) > pr.allCommits.nodes.count {
                Button("Show all \(pr.allCommits.totalCount ?? 0) commits in browser") { openInBrowser(pr.url + "/commits") }
            }
        }
        .prGlassList()
        .liveRefresh(updated: model.lastUpdated, refreshing: model.loading, footer: false, button: false) { await model.load(full: true) }
    }

    private var reviewMarker: some View {
        HStack(spacing: 8) {
            Rectangle().fill(Color.syAccent.opacity(0.5)).frame(height: 1)
            Text("Your last review")
                .font(.sy(size: 10, weight: .semibold))
                .foregroundStyle(Color.syAccent)
                .fixedSize()
            Rectangle().fill(Color.syAccent.opacity(0.5)).frame(height: 1)
        }
        .listRowSeparator(.hidden)
        .padding(.vertical, 2)
    }
}

private struct CommitTimelineRow: View {
    let commit: CommitInfoNode
    let first: Bool
    let last: Bool
    let tint: Color
    @Environment(AppModel.self) private var app
    @State private var hovering = false
    @State private var feedback = CopyFeedback()
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var glass: Bool { PRGlass.isOn(reduceTransparency) }

    var body: some View {
        let c = commit.commit
        HStack(alignment: .top, spacing: 12) {
            ZStack {
                VStack(spacing: 0) {
                    Rectangle().fill(first ? Color.clear : Color.syLineStrong).frame(width: 2)
                    Rectangle().fill(last ? Color.clear : Color.syLineStrong).frame(width: 2)
                }
                Circle()
                    .strokeBorder(tint, lineWidth: 2.5)
                    .background(Circle().fill(glass ? GlassChrome.contentColor(dark: scheme == .dark) : Color.syPanel))
                    .frame(width: 12, height: 12)
            }
            .frame(width: 14)
            Avatar(url: c.author?.avatarUrl, size: 24, ring: true)
            VStack(alignment: .leading, spacing: 3) {
                Text(c.messageHeadline).font(.syBody.weight(.medium)).foregroundStyle(Color.syText).lineLimit(2)
                Text("\(c.author?.user?.login ?? c.author?.name ?? "") · \(Fmt.rel(c.committedDate))")
                    .font(.syCaption).foregroundStyle(Color.syMuted)
            }
            Spacer(minLength: 8)
            CIChip(state: c.statusCheckRollup?.state)
            Button {
                feedback.copy(c.oid)
            } label: {
                HStack(spacing: 4) {
                    Text(c.abbreviatedOid).font(.syCaption.monospaced())
                    CopyGlyph(copied: feedback.copied, size: 9)
                        .opacity(hovering || feedback.copied ? 1 : 0)
                }
                .foregroundStyle(Color.syMuted)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Capsule().fill(Color.syText.opacity(hovering ? 0.07 : 0.04)))
            }
            .buttonStyle(PYPress())
            .help("Copy full SHA")
        }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
        .onScrollSafeHover { hovering = $0 }
    }
}

struct ChecksTab: View {
    let model: PRDetailModel
    let pr: PullRequestDetail
    let onFix: (CIFixRequest) -> Void
    let onRerun: () -> Void
    @State private var logTarget: CheckContext?
    @State private var fixAfterLog: CIFixRequest?
    @State private var expanded: [String: Bool] = [:]

    var body: some View {
        let checks = pr.checks.sorted { ($0.outcome.rawValue, $0.title) < ($1.outcome.rawValue, $1.title) }
        let failedRuns = Set(checks.filter { $0.outcome == .failure }.compactMap(\.runId))
        let groups = Self.groups(checks)
        List {
            if checks.isEmpty {
                Text(model.provider == .gitlab ? "No pipeline for the latest commit" : "No checks for the latest commit").font(.syBody).foregroundStyle(Color.syMuted)
            } else {
                summary(checks, failedRuns: failedRuns)
                    .listRowSeparator(.hidden)
            }
            ForEach(groups, id: \.name) { group in
                Section(isExpanded: binding(for: group, total: checks.count)) {
                    ForEach(group.checks) { c in row(c) }
                } header: {
                    groupHeader(group)
                }
            }
            if model.hiddenCheckCount > 0 {
                Button("\(model.hiddenCheckCount) more checks are not shown — open in browser") { openInBrowser(pr.url + "/checks") }
                    .buttonStyle(.link)
                    .font(.syCaption)
            }
        }
        .prGlassList()
        .liveRefresh(updated: model.lastUpdated, refreshing: model.loading, footer: false, button: false) { await model.load(full: true) }
        .sheet(item: $logTarget, onDismiss: {
            guard let request = fixAfterLog else { return }
            fixAfterLog = nil
            onFix(request)
        }) { c in
            JobLogSheet(load: { try await model.backend.jobLog(model.ref, check: c) }, check: c,
                        onFix: model.features.claude && CIFailureCollector.isFixable(c) && pr.isOpen ? { log in fixAfterLog = CIFixRequest(focus: c.id, log: log); logTarget = nil } : nil)
        }
    }

    struct CheckGroup {
        let name: String
        let checks: [CheckContext]
        var failed: Int { checks.filter { $0.outcome == .failure }.count }
        var running: Int { checks.filter { $0.outcome == .pending }.count }
        var passed: Int { checks.filter { $0.outcome == .success }.count }
        var skipped: Int { checks.count - failed - running - passed }
        var outcome: CheckOutcome { failed > 0 ? .failure : running > 0 ? .pending : passed > 0 ? .success : .neutral }
    }

    static func groups(_ checks: [CheckContext]) -> [CheckGroup] {
        var order: [String] = []
        var map: [String: [CheckContext]] = [:]
        for c in checks {
            let name = c.workflowName ?? "Other checks"
            if map[name] == nil { order.append(name) }
            map[name, default: []].append(c)
        }
        let groups = order.map { CheckGroup(name: $0, checks: map[$0] ?? []) }
        return groups.sorted { a, b in
            let rank: (CheckGroup) -> Int = { $0.failed > 0 ? 0 : $0.running > 0 ? 1 : 2 }
            return (rank(a), a.name) < (rank(b), b.name)
        }
    }

    private func binding(for group: CheckGroup, total: Int) -> Binding<Bool> {
        Binding(
            get: { expanded[group.name] ?? (total <= 8 || group.failed > 0 || group.running > 0) },
            set: { expanded[group.name] = $0 }
        )
    }

    private func summary(_ checks: [CheckContext], failedRuns: Set<Int>) -> some View {
        let failed = checks.filter { $0.outcome == .failure }.count
        let running = checks.filter { $0.outcome == .pending }.count
        let passed = checks.filter { $0.outcome == .success }.count
        let skipped = checks.count - failed - running - passed
        let required = checks.filter { $0.isRequired == true }
        return HStack(spacing: 6) {
            if failed > 0 { StatusChip(text: "\(failed) failing", icon: "xmark.circle.fill", color: .ghRed) }
            if running > 0 { StatusChip(text: "\(running) running", icon: "circle.dashed", color: .syAmberInk) }
            if passed > 0 || skipped == 0 { StatusChip(text: "\(passed) passed", icon: "checkmark.circle.fill", color: .ghGreen) }
            if skipped > 0 { StatusChip(text: "\(skipped) skipped", icon: "minus.circle", color: .syDim) }
            if !required.isEmpty {
                let ok = required.filter { $0.outcome == .success }.count
                Text("Required \(ok)/\(required.count)")
                    .font(.syCaption.weight(.medium))
                    .foregroundStyle(ok == required.count ? Color.ghGreen : Color.syMuted)
                    .padding(.leading, 4)
            }
            Spacer()
            if model.features.rerunChecks, !failedRuns.isEmpty, model.canWrite {
                Button(action: onRerun) {
                    Label("Re-run failed (\(plural(failedRuns.count, "workflow", "workflows")))", systemImage: "arrow.clockwise")
                }
                .controlSize(.small)
                .disabled(model.busy)
            }
        }
        .padding(.vertical, 4)
    }

    private func groupHeader(_ group: CheckGroup) -> some View {
        HStack(spacing: 8) {
            OutcomeIcon(outcome: group.outcome)
            Text(group.name).font(.syCallout.weight(.semibold)).foregroundStyle(Color.syText).lineLimit(1)
            Text(groupCounts(group)).font(.syCaption).foregroundStyle(Color.syMuted)
            Spacer()
        }
    }

    private func groupCounts(_ group: CheckGroup) -> String {
        var parts: [String] = []
        if group.failed > 0 { parts.append("\(group.failed) failed") }
        if group.running > 0 { parts.append("\(group.running) running") }
        if group.passed > 0 { parts.append("\(group.passed) passed") }
        if group.skipped > 0 { parts.append("\(group.skipped) skipped") }
        return parts.joined(separator: " · ")
    }

    private func row(_ c: CheckContext) -> some View {
        HStack(spacing: 10) {
            if c.outcome == .pending, c.status == "QUEUED" {
                Image(systemName: "clock").foregroundStyle(Color.syMuted).accessibilityLabel("Queued")
            } else {
                OutcomeIcon(outcome: c.outcome)
            }
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(c.title).font(.syBody).lineLimit(1)
                    if c.isRequired == true {
                        Text("Required")
                            .font(.sy(size: 10, weight: .semibold))
                            .foregroundStyle(Color.syMuted)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .overlay(Capsule().strokeBorder(Color.syLineStrong))
                    }
                }
                if c.outcome == .pending, c.status != "QUEUED", let started = c.startedAt {
                    HStack(spacing: 4) {
                        Text("Running for")
                        ElapsedText(since: started)
                        if let desc = c.description, !desc.isEmpty { Text("· " + desc).lineLimit(1) }
                    }
                    .font(.syCaption)
                    .foregroundStyle(Color.syMuted)
                    .lineLimit(1)
                } else {
                    Text(subtitle(c)).font(.syCaption).foregroundStyle(Color.syMuted).lineLimit(1)
                }
            }
            Spacer()
            if model.features.claude, CIFailureCollector.isFixable(c), pr.isOpen {
                Button("Fix with agent") { onFix(CIFixRequest(focus: c.id)) }
                    .controlSize(.small)
                    .tint(Color.syCoralFill)
            }
            if model.features.jobLogs, model.backend.canShowLog(c), c.outcome != .pending, c.outcome != .skipped {
                Button("Log") { logTarget = c }.controlSize(.small)
            }
            if let link = c.link {
                Button { openInBrowser(link) } label: { Image(systemName: "arrow.up.right.square") }
                    .buttonStyle(.borderless)
                    .help("Open in browser")
                    .accessibilityLabel("Open in browser")
            }
        }
        .padding(.vertical, 2)
        .rowAppear(c.id, model.checkRows)
    }

    private func subtitle(_ c: CheckContext) -> String {
        var parts: [String] = []
        switch c.outcome {
        case .success: parts.append("Successful")
        case .failure: parts.append("Failed")
        case .pending: parts.append(c.status == "QUEUED" ? "Queued" : "In progress")
        case .neutral: parts.append(c.conclusion == "CANCELLED" ? "Cancelled" : "Neutral")
        case .skipped: parts.append("Skipped")
        }
        if let d = c.duration { parts.append(d) }
        if let desc = c.description, !desc.isEmpty { parts.append(desc) }
        return parts.joined(separator: " · ")
    }
}

struct AgentRunChip: View {
    let ref: ItemRef
    var open = true
    var onFixAgain: (() -> Void)?
    @Environment(AppModel.self) private var app

    var body: some View {
        if let launch = app.claude.fixLaunch(for: ref) {
            let tab = app.claude.fixTab(launch)
            Group {
                switch launch.outcome {
                case .landed(_, let at)? where open && Date().timeIntervalSince(at) < 86_400:
                    chip(tint: .syGreen, ink: .syGreen, label: "Fix landed · \(Self.span(from: launch.at, to: at))", help: "The agent’s fix passed checks", tab: tab) {
                        CompletionMark(size: 11, color: .syGreen, play: Date().timeIntervalSince(at) < 8)
                    }
                    .transition(.opacity)
                case .failed(_, let count)? where open:
                    HStack(spacing: 6) {
                        chip(tint: .syAmber, ink: .syAmberInk, label: "Agent’s fix didn’t pass" + (count.map { $0 > 0 ? " · " + plural($0, "check", "checks") + " failed" : "" } ?? ""), help: "The agent’s last push still fails checks", tab: tab) {
                            Image(systemName: "exclamationmark.triangle.fill").font(.syIcon(10))
                        }
                        if let onFixAgain {
                            Button("Fix again", action: onFixAgain)
                                .controlSize(.small)
                                .help("Ask an agent to fix the failing checks again")
                        }
                    }
                    .transition(.opacity)
                case nil:
                    if let tab {
                        let state = tab.state
                        chip(tint: .syCoral, ink: .syCoralInk, label: nil, help: "Open the agent session", tab: tab) {
                            if state == .working {
                                PYLoader(size: 11, label: "Agent working")
                            } else {
                                Image(systemName: state == .waiting ? "hand.raised.fill" : "checkmark.circle.fill").font(.syIcon(10))
                            }
                        } timed: { now in label(state, since: launch.at, now: now) }
                        .accessibilityLabel("Agent session: \(state.title)")
                        .transition(.opacity)
                    }
                default:
                    EmptyView()
                }
            }
            .animation(Motion.settle, value: launch.outcome)
        }
    }

    private func chip<Icon: View>(tint: Color, ink: Color, label: String?, help: String, tab: ClaudeTab?, @ViewBuilder icon: () -> Icon, timed: ((Date) -> String)? = nil) -> some View {
        Button {
            guard let tab else { return }
            app.claude.selectedTabID = tab.id
            app.section = .claude
        } label: {
            HStack(spacing: 5) {
                icon()
                if let timed {
                    TimelineView(.periodic(from: .now, by: 30)) { context in
                        Text(timed(context.date)).lineLimit(1)
                    }
                } else if let label {
                    Text(label).lineLimit(1)
                }
            }
            .font(.sy(size: 11, weight: .semibold))
            .foregroundStyle(ink)
            .padding(.horizontal, 8)
            .frame(height: TextZoom.shared.size(20))
            .background(Capsule().fill(tint.opacity(0.12)))
            .fixedSize()
        }
        .buttonStyle(PYPress())
        .disabled(tab == nil)
        .help(tab == nil ? help : help + " · open the agent session")
    }

    static func span(from: Date, to: Date) -> String {
        let minutes = max(1, Int(to.timeIntervalSince(from) / 60))
        return minutes < 60 ? "\(minutes)m" : "\(minutes / 60)h \(minutes % 60)m"
    }

    private func label(_ state: ClaudeTabState, since: Date, now: Date) -> String {
        let minutes = max(0, Int(now.timeIntervalSince(since) / 60))
        let age = minutes < 1 ? "just now" : "\(minutes)m"
        switch state {
        case .working: return "Agent working · \(age)"
        case .waiting: return "Agent needs you"
        default: return "Agent session · \(age)"
        }
    }
}
