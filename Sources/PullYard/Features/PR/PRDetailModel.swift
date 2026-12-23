import Foundation
import StackNotesKit
import SwiftUI

enum PRTab: String, CaseIterable, Identifiable {
    case conversation, commits, checks, files, stack, jira
    var id: String { rawValue }
}

enum FlatDiffRow: Identifiable {
    case header(DiffFile)
    case row(DiffFile, DiffRow)

    var id: String {
        switch self {
        case .header(let f): return "h:" + f.id
        case .row(let f, let r): return "r:" + f.id + ":" + r.id
        }
    }
}

enum DiffRow: Identifiable {
    case line(DiffLine)
    case thread(ReviewThread)
    case pending(PendingComment)
    case composer(DiffAnchor)
    case note(String)

    var id: String {
        switch self {
        case .line(let l): return "l\(l.id)"
        case .thread(let t): return "t\(t.id)"
        case .pending(let p): return "p\(p.id)"
        case .composer(let a): return "c\(a.side)\(a.line)"
        case .note(let s): return "n\(s)"
        }
    }
}

struct PRReviewer: Hashable {
    let login: String
    let avatar: String?
    let state: String
    var isTeam = false
    var codeOwner = false
}

@Observable
@MainActor
final class PRDetailModel {
    let ref: ItemRef
    let backend: PRBackend

    var repo: PRRepository?
    var pr: PullRequestDetail?
    var viewerLogin = ""
    var notPR = false
    var loading = false
    var lastUpdated: Date?
    var refreshError: String?
    var error: String?
    var actionError: String?
    var actionErrorTitle: String?
    var sheetDepth = 0
    var deferredError: String?
    var busy = false
    var tab: PRTab = .conversation {
        didSet {
            visitedTabs.insert(tab)
            ensureFiles()
        }
    }
    var visitedTabs: Set<PRTab> = [.conversation]
    let commitRows = RowAppearTracker()
    let checkRows = RowAppearTracker()
    let fileRows = RowAppearTracker()
    var stackTree: StackTree?
    var preview: StackNode?
    @ObservationIgnored var cacheAccount: String?
    @ObservationIgnored private var activeLoad: Task<Void, Never>?
    @ObservationIgnored private var queuedLoad: Task<Void, Never>?
    @ObservationIgnored private var reloadFiles = false
    @ObservationIgnored private var stackRequest: Bool?
    @ObservationIgnored private var stackKey: String?
    @ObservationIgnored private(set) var filesOid: String?
    @ObservationIgnored private var filesStale = false
    @ObservationIgnored private var filesStaleMark = 0
    @ObservationIgnored private var filesPending = false
    @ObservationIgnored var inspectorFilesVisible = false {
        didSet { ensureFiles() }
    }
    @ObservationIgnored private var pulse: PRPulseToken?
    @ObservationIgnored private var needsFull = false
    @ObservationIgnored private var fullReason: String?
    @ObservationIgnored private var manualRefresh = false
    @ObservationIgnored private var lastFullFetch: Date?
    private static let fullFetchInterval: TimeInterval = 900
    private static let manualRefreshGrace: TimeInterval = 20
    @ObservationIgnored private var mergeRecheck: Task<Void, Never>?
    @ObservationIgnored private var mergeRechecks = 0
    var branchRules: RulesStatus = .loading
    var codeOwners: CodeOwnersStatus = .loading
    var changedPaths: [String] = []
    @ObservationIgnored private var ownersKey: String?
    @ObservationIgnored private var rulesKey: String?
    @ObservationIgnored private var rulesFetched: Date?
    @ObservationIgnored private var viewedLoad: Task<Void, Never>?
    var diffScope: DiffScope = .all {
        didSet {
            guard diffScope != oldValue else { return }
            filesVersion += 1
            if diffScope == .sinceReview { Task { await loadInterdiff() } }
        }
    }
    var interdiffFiles: [DiffFile] = []
    var interdiffLoading = false
    var interdiffError: String?
    var interdiffRebased = false
    @ObservationIgnored private var interdiffKey: String?
    var html = ""
    var scrollToLatestToken = 0
    var reviewNudge = 0
    var pendingIntent: ActivityIntent?
    var threadFocusToken = 0
    var conflicts: ConflictState?
    @ObservationIgnored private var htmlGeneration = 0
    var showResolveConflicts = false
    @ObservationIgnored private var conflictsKey: String?
    @ObservationIgnored private var conflictScan: Task<Void, Never>?

    var files: [DiffFile] = []
    var expandedFiles: [String: [DiffLine]] = [:]
    var expandingFiles: Set<String> = []
    var filesLoaded = false
    var filesLoading = false
    var filesError: String?
    var viewedPaths: Set<String> = []
    var collapsed: Set<String> = []
    var scrollTarget: String?
    var scrollToken = 0
    var pending: [PendingComment] = [] { didSet { draftsChanged() } }
    var composer: DiffAnchor? { didSet { draftsChanged() } }
    var composerDraft = "" { didSet { draftsChanged() } }
    var replyDrafts: [String: String] = [:] { didSet { draftsChanged() } }
    var commentDraft = "" { didSet { draftsChanged() } }
    var summaryDraft = "" { didSet { draftsChanged() } }
    var restoredDrafts = false
    @ObservationIgnored var drafts: DraftStore = .shared
    @ObservationIgnored private var draftsLoaded = false
    @ObservationIgnored private var draftSave: DispatchWorkItem?

    private var draftKey: String {
        DraftStore.key(account: cacheAccount, host: api?.host ?? "\(provider)", repo: ref.repo.full, number: ref.number)
    }

    var currentDraft: SavedReviewDraft {
        SavedReviewDraft(
            pending: pending.map { .init(path: $0.path, line: $0.line, side: $0.side, body: $0.body) },
            composer: composer.map { .init(path: $0.path, line: $0.line, side: $0.side, body: composerDraft) },
            replies: replyDrafts.filter { !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty },
            comment: commentDraft,
            summary: summaryDraft
        )
    }

    func restoreDrafts() {
        guard !draftsLoaded else { return }
        if let saved = drafts.review(draftKey) {
            pending = saved.pending.map { PendingComment(path: $0.path, line: $0.line, side: $0.side, body: $0.body) }
            if let open = saved.composer {
                composer = DiffAnchor(path: open.path, line: open.line, side: open.side)
                composerDraft = open.body
            }
            replyDrafts = saved.replies
            commentDraft = saved.comment
            summaryDraft = saved.summary
            restoredDrafts = !saved.pending.isEmpty
        }
        draftsLoaded = true
    }

    func saveDraftsNow() {
        draftSave?.cancel()
        draftSave = nil
        guard draftsLoaded else { return }
        drafts.save(currentDraft, key: draftKey)
    }

    private func draftsChanged() {
        guard draftsLoaded else { return }
        draftSave?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.saveDraftsNow() }
        draftSave = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }
    var replyThread: ReviewThread?

    @ObservationIgnored private(set) var flatCacheKey = ""
    @ObservationIgnored private var flatCache: [FlatDiffRow] = []
    private var threadsVersion = 0
    @ObservationIgnored private var threadsSignature = 0
    private var filesVersion = 0
    private var threadIndex: [String: [ReviewThread]] = [:]
    private var outdatedByPath: [String: [ReviewThread]] = [:]

    init(ref: ItemRef, backend: PRBackend) {
        self.ref = ref
        self.backend = backend
    }

    convenience init(ref: ItemRef, api: GitHubAPI) {
        self.init(ref: ref, backend: GitHubPRBackend(api: api))
    }

    var api: GitHubAPI? { backend.github }
    var features: PRFeatures { backend.features }
    var provider: GitProvider { backend.features.provider }

    var canWrite: Bool { repo?.canWrite ?? false }

    var diffStat: (additions: Int, deletions: Int)? {
        guard let pr else { return nil }
        if provider.isGitHub || pr.additions + pr.deletions > 0 { return (pr.additions, pr.deletions) }
        guard filesLoaded else { return nil }
        return (files.reduce(0) { $0 + $1.additions }, files.reduce(0) { $0 + $1.deletions })
    }

    var reviewers: [PRReviewer] {
        guard let pr else { return [] }
        var result: [PRReviewer] = pr.latestOpinionatedReviews.nodes.compactMap { r in
            guard let a = r.author else { return nil }
            return PRReviewer(login: a.login, avatar: a.avatarUrl, state: r.state)
        }
        let done = Set(result.map(\.login))
        for req in pr.reviewRequests.nodes {
            guard let r = req.requestedReviewer, !done.contains(r.display) else { continue }
            result.append(PRReviewer(login: r.display, avatar: r.avatarUrl, state: "PENDING", isTeam: r.isTeam, codeOwner: req.asCodeOwner == true))
        }
        return result
    }

    var ownership: OwnershipSummary? {
        guard let pr, case .loaded(let owners) = codeOwners else { return nil }
        let paths = changedPaths.isEmpty ? files.map(\.id) : changedPaths
        return OwnershipSummary.build(owners: owners, files: paths, pr: pr)
    }

    var lastReviewed: ReviewedCommit? {
        guard let pr else { return nil }
        return Interdiff.lastReviewed(pr, viewer: viewerLogin)
    }

    var displayedFiles: [DiffFile] { diffScope == .sinceReview ? interdiffFiles : files }

    func loadInterdiff(force: Bool = false) async {
        guard let pr, let reviewed = lastReviewed, let api else {
            diffScope = .all
            return
        }
        let key = "\(reviewed.oid)...\(pr.headRefOid)"
        guard force || key != interdiffKey, !interdiffLoading else { return }
        interdiffLoading = true
        defer { interdiffLoading = false }
        do {
            let result = try await api.compare(ref.repo, base: reviewed.oid, head: pr.headRefOid)
            let raw = result.files ?? []
            let parsed = await Task.detached(priority: .userInitiated) { raw.map(DiffFile.init) }.value
            interdiffFiles = parsed
            interdiffKey = key
            interdiffError = nil
            interdiffRebased = reviewed.rewritten || (result.behindBy ?? 0) > 0
            collapsed.subtract(parsed.map { $0.id })
            filesVersion += 1
        } catch {
            if isCancellation(error) { return }
            interdiffError = error.localizedDescription
        }
    }

    func publishContext() {
        guard let pr, let api else { return }
        let key = StackNotesFile.key(account: cacheAccount, host: api.host, repo: ref.repo.full, number: ref.number)
        let snapshot = PRContextPublisher.snapshot(ref: ref, pr: pr, requirements: requirements, ownership: ownership, files: changedPaths, reviewed: lastReviewed)
        Task.detached(priority: .utility) { try? PRContextStore.write(snapshot, key: key) }
    }

    func nextUnresolvedThread() {
        tab = .conversation
        threadFocusToken += 1
    }

    var risks: [RiskLabel] {
        guard let pr else { return [] }
        let list: [RiskFile] = filesLoaded && !files.isEmpty
            ? files.map { RiskFile(path: $0.id, additions: $0.additions, deletions: $0.deletions) }
            : changedPaths.map { RiskFile(path: $0, additions: 0, deletions: 0) }
        return PRRisk.labels(files: list, additions: pr.additions, deletions: pr.deletions, changedFiles: pr.changedFiles, unowned: ownership?.unowned)
    }

    var requirements: [MergeRequirement] {
        guard let pr else { return [] }
        return MergeReadiness.requirements(pr, rules: branchRules)
    }

    var lastCommitDate: Date? { pr?.lastCommit.nodes.first?.commit.committedDate }

    var staleReviews: [(login: String, commits: Int?)] {
        guard let pr, pr.isOpen else { return [] }
        let pending = Set(pr.reviewRequests.nodes.compactMap { $0.requestedReviewer?.display })
        let oids = pr.allCommits.nodes.map(\.commit.oid)
        return pr.latestOpinionatedReviews.nodes.compactMap { r in
            guard let login = r.author?.login, login != viewerLogin, !login.hasSuffix("[bot]"),
                  !pending.contains(login), let oid = r.commit?.oid, oid != pr.headRefOid else { return nil }
            let after = oids.lastIndex(of: oid).map { oids.count - 1 - $0 }
            return (login, after.flatMap { $0 > 0 ? $0 : nil })
        }
    }

    var reviewersToReRequest: [String] { staleReviews.map(\.login) }

    func load(full: Bool = false, live: Bool = false, file: String = #fileID, line: Int = #line) async {
        if full {
            reloadFiles = true
            stackRequest = true
        }
        manualRefresh = full
        if !live {
            needsFull = true
            fullReason = "\(full ? "refresh" : "load") \(file.split(separator: "/").last ?? ""):\(line)"
        }
        if let queuedLoad {
            await queuedLoad.value
            return
        }
        if let activeLoad {
            let next = Task { [weak self] () -> Void in
                await activeLoad.value
                await self?.startLoad()
            }
            queuedLoad = next
            await next.value
            return
        }
        await startLoad()
    }

    private func startLoad() async {
        queuedLoad = nil
        let task = Task { [weak self] () -> Void in await self?.fetch() }
        activeLoad = task
        await task.value
        if activeLoad == task { activeLoad = nil }
    }

    private func fetch() async {
        loading = true
        defer { loading = false }
        let recent = lastFullFetch.map { Date().timeIntervalSince($0) < Self.fullFetchInterval } ?? false
        let justFetched = lastFullFetch.map { Date().timeIntervalSince($0) < Self.manualRefreshGrace } ?? false
        let forced = needsFull && !(manualRefresh && justFetched && pulse != nil) ? fullReason : nil
        manualRefresh = false
        needsFull = false
        fullReason = nil
        let reason: String
        if pr == nil {
            reason = "first"
        } else if let forced {
            reason = forced
        } else if !recent {
            reason = "stale"
        } else if pulse == nil {
            reason = "no baseline"
        } else {
            switch await pulseCheck() {
            case .same: return
            case .changed: reason = "changed"
            case .failed: reason = "pulse error"
            }
        }
        do {
            let r = try await Diagnostics.$note.withValue("full: \(reason)") { try await backend.load(ref) }
            viewerLogin = r.viewer
            guard let repo = r.repository, let pr = repo.pullRequest else {
                notPR = true
                return
            }
            self.repo = repo
            pulse = r.pulse
            lastFullFetch = Date()
            commitRows.seed(pr.allCommits.nodes.map(\.commit.oid))
            checkRows.seed(pr.checks.map(\.id))
            self.pr = pr
            if !pr.isOpen {
                SearchListModel.forgetOpen(pr.url)
                NotificationCenter.default.post(name: .pullRequestLeftOpen, object: pr.url)
            }
            updateConflicts(pr)
            renderHTML()
            viewedPaths = pr.files?.viewedPaths ?? []
            changedPaths = pr.files?.nodes.map(\.path) ?? []
            loadMoreViewed(after: pr.files?.nextCursor)
            loadRules(pr, force: forced != nil && reason.hasPrefix("refresh"))
            loadCodeOwners(pr)
            if diffScope == .sinceReview {
                if lastReviewed == nil { diffScope = .all } else { Task { await loadInterdiff() } }
            }
            indexThreads(pr.reviewThreads.nodes)
            error = nil
            refreshError = nil
            lastUpdated = Date()
            if let force = stackRequest {
                stackRequest = nil
                Task(priority: .utility) { await self.loadStack(force: force) }
            } else if stackKey != stackCacheKey(pr) {
                Task(priority: .utility) { await self.loadStack() }
            }
            scheduleMergeRecheck(pr)
            publishContext()
            if reloadFiles, filesLoaded { markFilesStale() }
            reloadFiles = false
            ensureFiles()
        } catch {
            if isCancellation(error) { return }
            if pr == nil { self.error = error.localizedDescription } else { refreshError = error.localizedDescription }
        }
    }

    private func loadMoreViewed(after cursor: String?) {
        viewedLoad?.cancel()
        guard let cursor else { return }
        viewedLoad = Task { [weak self] in
            var next: String? = cursor
            var pages = 0
            while let after = next, pages < 30 {
                guard let self, !Task.isCancelled else { return }
                guard let api = self.api, let page = try? await api.pullRequestFilesPage(self.ref, after: after), !Task.isCancelled else { return }
                self.viewedPaths.formUnion(page.viewedPaths)
                self.changedPaths += page.nodes.map(\.path)
                next = page.nextCursor
                pages += 1
            }
            self?.publishContext()
        }
    }

    private func loadCodeOwners(_ pr: PullRequestDetail) {
        guard let base = pr.baseTipOid, !base.isEmpty else { return }
        let key = "\(ref.repo.full)|\(base)"
        guard key != ownersKey else { return }
        ownersKey = key
        Task(priority: .utility) { [weak self] in
            guard let self else { return }
            do {
                let owners = try await self.backend.codeOwners(self.ref, base: base)
                guard self.ownersKey == key else { return }
                self.codeOwners = owners.map { .loaded($0) } ?? .missing
                self.publishContext()
            } catch {
                guard self.ownersKey == key, !isCancellation(error) else { return }
                self.ownersKey = nil
                self.codeOwners = .failed
            }
        }
    }

    private func loadRules(_ pr: PullRequestDetail, force: Bool) {
        guard api != nil else { return }
        let key = "\(ref.repo.full)|\(pr.baseRefName)"
        let fresh = rulesFetched.map { Date().timeIntervalSince($0) < 300 } ?? false
        if !force, key == rulesKey, fresh || branchRules == .loading { return }
        if key != rulesKey { branchRules = .loading }
        rulesKey = key
        rulesFetched = Date()
        let admin = repo?.viewerPermission == "ADMIN"
        Task(priority: .utility) { [weak self] in
            guard let self else { return }
            do {
                guard let api = self.api else { return }
                let rules = try await api.branchRules(self.ref.repo, branch: pr.baseRefName, admin: admin)
                guard self.rulesKey == key else { return }
                self.branchRules = .loaded(rules)
                self.publishContext()
            } catch {
                guard self.rulesKey == key, !isCancellation(error) else { return }
                self.rulesFetched = nil
                if self.branchRules.rules == nil { self.branchRules = .failed }
            }
        }
    }

    private enum PulseResult { case same, changed, failed }

    private func pulseCheck() async -> PulseResult {
        guard let known = pulse else { return .changed }
        do {
            guard let current = try await backend.pulse(ref) else { return .changed }
            guard current == known else { return .changed }
            refreshError = nil
            lastUpdated = Date()
            if let pr { scheduleMergeRecheck(pr) }
            ensureFiles()
            return .same
        } catch {
            return isCancellation(error) ? .same : .failed
        }
    }

    func renderHTML() {
        guard let pr else { return }
        let conflicts = conflicts
        let repo = ref.repo
        let newestFirst = ConversationOrder.newestFirst
        let hideBots = ConversationBots.hidden
        htmlGeneration += 1
        let generation = htmlGeneration
        let scrollToken = scrollToLatestToken
        let box = UncheckedBox((pr, conflicts, repo))
        Task { [weak self] in
            let newHTML = await Task.detached(priority: .userInitiated) {
                let (pr, conflicts, repo) = box.value
                return ConversationHTML.render(pr: pr, conflicts: conflicts, repo: repo, newestFirst: newestFirst, hideBots: hideBots)
            }.value
            guard let self, generation == self.htmlGeneration, newHTML != self.html else { return }
            self.html = newHTML
            if self.scrollToLatestToken != scrollToken { self.scrollToLatestToken += 1 }
        }
    }

    private func updateConflicts(_ pr: PullRequestDetail, force: Bool = false) {
        guard features.localConflicts, MergeConflicts.applies(pr) else {
            if pr.isOpen, pr.mergeable == "UNKNOWN", conflicts != nil { return }
            conflictScan?.cancel()
            conflictsKey = nil
            conflicts = nil
            return
        }
        let key = "\(pr.baseTipOid ?? pr.baseRefName)|\(pr.headRefOid)"
        guard force || key != conflictsKey else { return }
        conflictsKey = key
        if conflicts == nil || force { conflicts = .checking }
        conflictScan?.cancel()
        let repo = ref.repo
        conflictScan = Task { [weak self] in
            guard let folder = await LocalRepoStore.detect(repo) else {
                self?.finishScan(.noClone, key: key)
                return
            }
            let result = await Task.detached(priority: .utility) {
                MergeConflicts.scan(folder: folder, repo: repo, number: pr.number, base: pr.baseRefName, baseOid: pr.baseTipOid, headOid: pr.headRefOid)
            }.value
            self?.finishScan(result, key: key)
        }
    }

    private func finishScan(_ result: ConflictState, key: String) {
        guard !Task.isCancelled, key == conflictsKey else { return }
        conflicts = result
        renderHTML()
    }

    func rescanConflicts() {
        guard let pr else { return }
        updateConflicts(pr, force: true)
        renderHTML()
    }

    func chooseLocalClone() {
        guard LocalRepoStore.choose(ref.repo) != nil else { return }
        rescanConflicts()
    }

    private func scheduleMergeRecheck(_ pr: PullRequestDetail) {
        let unknown = pr.isOpen && (pr.mergeStateStatus == "UNKNOWN" || pr.mergeable == "UNKNOWN")
        guard unknown else {
            mergeRechecks = 0
            return
        }
        guard mergeRechecks < 5 else { return }
        mergeRechecks += 1
        let delay = UInt64(mergeRechecks * 2) * 1_000_000_000
        mergeRecheck?.cancel()
        mergeRecheck = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delay)
            guard !Task.isCancelled else { return }
            await self?.load(live: true)
        }
    }

    private func stackCacheKey(_ pr: PullRequestDetail) -> String {
        "\(pr.number)|\(pr.state)|\(pr.isDraft)|\(pr.headRepository?.nameWithOwner ?? "")|\(pr.headRefName)|\(pr.baseRefName)"
    }

    private func invalidateStack() {
        guard let api else { return }
        StackStore.invalidate(api: api, repo: ref.repo, account: cacheAccount)
        stackRequest = true
    }

    func loadStack(force: Bool = false) async {
        guard features.stack, let pr, let api else { return }
        stackKey = stackCacheKey(pr)
        if let hit = await StackStore.cached(api: api, repo: ref.repo, account: cacheAccount) {
            applyStack(hit.nodes)
            if !force, hit.fresh { return }
        }
        guard let nodes = await StackStore.fetch(api: api, repo: ref.repo, account: cacheAccount) else { return }
        applyStack(nodes)
    }

    func seedStack(_ node: StackNode, nodes: [StackNode]) {
        guard pr == nil else { return }
        preview = node
        stackTree = StackTree.build(current: node, open: nodes, repo: ref.repo.full)
        tab = .stack
    }

    private func applyStack(_ nodes: [StackNode]) {
        guard let pr else { return }
        let current = StackNode(number: pr.number, title: pr.title, state: pr.state, isDraft: pr.isDraft,
                                headRefName: pr.headRefName, baseRefName: pr.baseRefName, headRepo: pr.headRepository?.nameWithOwner,
                                author: pr.author?.login, updatedAt: nil, reviewDecision: nil, ci: nil, commitOid: nil, commitHeadline: nil)
        let tree = StackTree.build(current: current, open: nodes, repo: ref.repo.full)
        if tree == nil, stackTree != nil, pr.state != "OPEN" { return }
        if tree != stackTree { stackTree = tree }
        if tree == nil, tab == .stack { tab = .conversation }
    }

    private var filesVisible: Bool {
        tab == .files || inspectorFilesVisible
    }

    private var filesOutdated: Bool {
        filesStale || (pr != nil && filesOid != pr?.headRefOid)
    }

    private func markFilesStale() {
        filesStale = true
        filesStaleMark += 1
    }

    private func ensureFiles() {
        guard filesVisible, !filesLoading, !filesPending, pr != nil, !filesLoaded || filesOutdated else { return }
        filesPending = true
        Task(priority: .utility) {
            self.filesPending = false
            await self.loadFiles(force: self.filesLoaded)
        }
    }

    func loadFiles(force: Bool = false) async {
        guard force || (!filesLoaded && !filesLoading) else { return }
        filesLoading = true
        defer { filesLoading = false }
        guard let pr else { return }
        let oid = pr.headRefOid
        let mark = filesStaleMark
        do {
            let raw = try await backend.files(ref, pr: pr)
            let parsed = await Task.detached(priority: .userInitiated) { raw.map(DiffFile.init) }.value
            if !filesLoaded {
                collapsed = Set(parsed.filter { viewedPaths.contains($0.id) || $0.lines.count > 1500 }.map(\.id))
            }
            fileRows.seed(parsed.map(\.id))
            if filesOid != oid { expandedFiles = [:] }
            files = parsed
            filesOid = oid
            if mark == filesStaleMark { filesStale = false }
            filesVersion += 1
            filesLoaded = true
            filesError = nil
            filesLoading = false
            ensureFiles()
        } catch {
            if isCancellation(error) { return }
            filesError = error.localizedDescription
        }
    }

    private func indexThreads(_ threads: [ReviewThread]) {
        var idx: [String: [ReviewThread]] = [:]
        var outdated: [String: [ReviewThread]] = [:]
        for t in threads {
            if let line = t.line {
                idx["\(t.path)|\(t.diffSide)|\(line)", default: []].append(t)
            } else {
                outdated[t.path, default: []].append(t)
            }
        }
        var hasher = Hasher()
        for t in threads {
            hasher.combine(t.id)
            hasher.combine(t.isResolved)
            hasher.combine(t.isOutdated)
            hasher.combine(t.line)
            for c in t.comments.nodes {
                hasher.combine(c.id)
                hasher.combine(c.body)
            }
        }
        let signature = hasher.finalize()
        guard signature != threadsSignature || threadsVersion == 0 else { return }
        threadsSignature = signature
        threadIndex = idx
        outdatedByPath = outdated
        threadsVersion += 1
    }

    var hiddenThreadCount: Int {
        guard let pr, let total = pr.reviewThreads.totalCount else { return 0 }
        return max(total - pr.reviewThreads.nodes.count, 0)
    }

    var hiddenCheckCount: Int {
        guard let contexts = pr?.rollup?.contexts, let total = contexts.totalCount else { return 0 }
        return max(total - contexts.nodes.count, 0)
    }

    func expandFile(_ file: DiffFile) async {
        guard let pr, let api, !expandingFiles.contains(file.id), file.status != "removed" else { return }
        expandingFiles.insert(file.id)
        defer { expandingFiles.remove(file.id) }
        do {
            guard let data = try await api.rawFile(ref.repo, ref: pr.headRefOid, path: file.id), let text = String(data: data, encoding: .utf8) else {
                actionErrorTitle = "Couldn’t show the full file"
                actionError = "This file can’t be shown in full."
                return
            }
            var lines = text.components(separatedBy: "\n")
            if lines.last == "" { lines.removeLast() }
            guard lines.count <= 20_000 else {
                actionErrorTitle = "Couldn’t show the full file"
                actionError = "This file is too large to show in full."
                return
            }
            expandedFiles[file.id] = DiffExpand.fullFile(file.lines, newText: lines)
        } catch {
            if !isCancellation(error) {
                actionErrorTitle = "Couldn’t show the full file"
                actionError = error.localizedDescription
            }
        }
    }

    func collapseFile(_ path: String) {
        expandedFiles[path] = nil
    }

    func flatRows(filter: String) -> [FlatDiffRow] {
        let key = "\(diffScope)|\(expandedFiles.keys.sorted().joined(separator: ","))|\(filter)|\(filesVersion)|\(collapsed.sorted().joined(separator: ","))|\(pending.map { $0.id.uuidString }.joined())|\(composer.map { "\($0.path):\($0.side):\($0.line)" } ?? "")|\(threadsVersion)"
        if key == flatCacheKey { return flatCache }
        var out: [FlatDiffRow] = []
        for file in displayedFiles where filter.isEmpty || file.id.localizedCaseInsensitiveContains(filter) {
            out.append(.header(file))
            if collapsed.contains(file.id) { continue }
            for r in rows(for: file) { out.append(.row(file, r)) }
        }
        flatCacheKey = key
        flatCache = out
        return out
    }

    func threadCount(_ path: String) -> Int {
        (pr?.reviewThreads.nodes ?? []).filter { $0.path == path }.count
    }

    func rows(for file: DiffFile) -> [DiffRow] {
        guard file.hasPatch else { return [.note("Diff unavailable (binary or too large)")] }
        if diffScope == .sinceReview { return file.lines.map { .line($0) } }
        var rows: [DiffRow] = []
        let lines = expandedFiles[file.id] ?? file.lines
        rows.reserveCapacity(lines.count + 4)
        let filePending = pending.filter { $0.path == file.id }
        for line in lines {
            rows.append(.line(line))
            guard line.commentable else { continue }
            var keys: [String] = []
            if let n = line.newLine, line.kind != .del { keys.append("\(file.id)|RIGHT|\(n)") }
            if let o = line.oldLine, line.kind != .add { keys.append("\(file.id)|LEFT|\(o)") }
            for k in keys { threadIndex[k]?.forEach { rows.append(.thread($0)) } }
            if let anchorLine = line.anchorLine {
                for p in filePending where p.line == anchorLine && p.side == line.anchorSide { rows.append(.pending(p)) }
                if let c = composer, c.path == file.id, c.line == anchorLine, c.side == line.anchorSide { rows.append(.composer(c)) }
            }
        }
        if let outdated = outdatedByPath[file.id], !outdated.isEmpty {
            rows.append(.note("Outdated comments"))
            outdated.forEach { rows.append(.thread($0)) }
        }
        return rows
    }

    func revealFile(_ path: String) {
        tab = .files
        collapsed.remove(path)
        scrollTarget = path
        scrollToken += 1
    }

    @discardableResult
    private func run(_ failure: String, reload: Bool = true, _ op: () async throws -> Void) async -> Bool {
        busy = true
        defer { busy = false }
        do {
            try await op()
            if reload { await load() }
            return true
        } catch {
            actionErrorTitle = failure
            actionError = error.localizedDescription
            return false
        }
    }

    private var number: String { "\(provider.numberPrefix)\(ref.number)" }

    func comment(_ body: String) async -> Bool {
        guard let pr else { return false }
        let ok = await run("Couldn’t post your comment") { try await backend.comment(ref, pr: pr, body: body) }
        if ok { scrollToLatestToken += 1 }
        return ok
    }

    func submitReview(event: String, body: String) async -> Bool {
        guard let pr else { return false }
        let comments = pending
        let files = files
        let failure = event == "APPROVE" ? "Couldn’t approve \(number)" : event == "REQUEST_CHANGES" ? "Couldn’t request changes on \(number)" : "Couldn’t submit your review"
        let ok = await run(failure) { try await backend.submitReview(ref, pr: pr, event: event, body: body, comments: comments, files: files) }
        if ok {
            pending = []
            summaryDraft = ""
            restoredDrafts = false
            scrollToLatestToken += 1
            saveDraftsNow()
        }
        return ok
    }

    func addInline(_ anchor: DiffAnchor, body: String, immediately: Bool) async -> Bool {
        let c = PendingComment(path: anchor.path, line: anchor.line, side: anchor.side, body: body)
        if immediately {
            guard let pr else { return false }
            let files = files
            let ok = await run("Couldn’t post your comment") { try await backend.submitReview(ref, pr: pr, event: "COMMENT", body: "", comments: [c], files: files) }
            if ok {
                composer = nil
                composerDraft = ""
            }
            return ok
        }
        pending.append(c)
        composer = nil
        composerDraft = ""
        return true
    }

    func reply(_ threadId: String, body: String) async -> Bool {
        await run("Couldn’t post your reply") { try await backend.reply(ref, thread: threadId, body: body) }
    }

    func closeLoop(_ threads: [ReviewThread], body: String, resolve: Bool) async -> [String: String] {
        var failures: [String: String] = [:]
        busy = true
        for t in threads {
            do {
                try await backend.reply(ref, thread: t.id, body: body)
                if resolve, t.viewerCanResolve {
                    try await backend.setResolved(ref, thread: t.id, resolved: true)
                }
            } catch {
                failures[t.id] = error.localizedDescription
            }
        }
        busy = false
        await load()
        return failures
    }

    func setResolved(_ threadId: String, _ resolved: Bool) async {
        await run(resolved ? "Couldn’t resolve the thread" : "Couldn’t reopen the thread") { try await backend.setResolved(ref, thread: threadId, resolved: resolved) }
    }

    func merge(method: String, title: String?, body: String?, deleteBranch: Bool) async -> Bool {
        guard let pr else { return false }
        invalidateStack()
        var branchError: String?
        let ok = await run("Couldn’t merge \(number)") {
            branchError = try await backend.merge(ref, pr: pr, method: method, title: title, body: body, deleteBranch: deleteBranch)
        }
        if ok, let branchError {
            deferredError = "\(number) is merged, but its branch \(pr.headRefName) wasn’t deleted. \(branchError)"
        }
        return ok
    }

    func enableAutoMerge(method: String) async -> Bool {
        guard let pr else { return false }
        return await run("Couldn’t turn on auto-merge for \(number)") { try await backend.enableAutoMerge(ref, pr: pr, method: method) }
    }

    @discardableResult
    func simple(_ action: PRAction) async -> Bool {
        guard let pr else { return false }
        invalidateStack()
        return await run(failureTitle(action)) { try await backend.perform(action, ref: ref, pr: pr) }
    }

    private func failureTitle(_ action: PRAction) -> String {
        switch action {
        case .close: return "Couldn’t close \(number)"
        case .reopen: return "Couldn’t reopen \(number)"
        case .readyForReview: return "Couldn’t mark \(number) ready for review"
        case .convertToDraft: return "Couldn’t convert \(number) to a draft"
        case .updateBranch: return "Couldn’t update the branch of \(number)"
        case .disableAutoMerge: return "Couldn’t turn off auto-merge for \(number)"
        case .enqueue: return "Couldn’t add \(number) to the merge queue"
        case .dequeue: return "Couldn’t remove \(number) from the merge queue"
        }
    }

    func revokeApproval() async {
        guard let pr else { return }
        await run("Couldn’t withdraw your approval") { try await backend.revokeApproval(ref, pr: pr) }
    }

    func edit(title: String, body: String) async -> Bool {
        guard let pr else { return false }
        return await run("Couldn’t save your edits") { try await backend.edit(ref, pr: pr, title: title, body: body) }
    }

    func requestReviewers(_ logins: [String]) async -> Bool {
        await run("Couldn’t request reviewers") { try await backend.requestReviewers(ref, logins: logins) }
    }

    var unviewedCount: Int {
        guard filesLoaded else { return pr?.changedFiles ?? 0 }
        return files.filter { !viewedPaths.contains($0.id) }.count
    }

    func markAllViewed() async {
        if !filesLoaded { await loadFiles() }
        for file in files where !viewedPaths.contains(file.id) {
            await toggleViewed(file.id, scroll: false)
        }
    }

    func restoreBranch(_ branch: String, repo: String, sha: String) async -> Bool {
        guard let api else { return false }
        return await run("Couldn’t restore \(branch)") { try await api.restoreBranch(repo: repo, branch: branch, sha: sha) }
    }

    func deleteBranch() async {
        guard let pr else { return }
        await run("Couldn’t delete \(pr.headRefName)") { try await backend.deleteBranch(ref, pr: pr) }
    }

    func toggleViewed(_ path: String, scroll: Bool = true) async {
        guard let pr else { return }
        let viewed = viewedPaths.contains(path)
        let wasCollapsed = collapsed.contains(path)
        if viewed {
            viewedPaths.remove(path)
        } else {
            viewedPaths.insert(path)
            collapsed.insert(path)
            if scroll, tab == .files {
                scrollTarget = path
                scrollToken += 1
            }
        }
        let ok = await run(viewed ? "Couldn’t mark the file as not viewed" : "Couldn’t mark the file as viewed", reload: false) {
            try await backend.setViewed(ref, pr: pr, path: path, viewed: !viewed)
        }
        if !ok {
            if viewed { viewedPaths.insert(path) } else { viewedPaths.remove(path) }
            if !wasCollapsed { collapsed.remove(path) }
        }
    }

    func rerunFailed() async {
        let runs = Set((pr?.checks ?? []).filter { $0.outcome == .failure }.compactMap(\.runId))
        await run("Couldn’t rerun the failed checks") { try await backend.rerunFailed(ref, runs: runs) }
    }
}
