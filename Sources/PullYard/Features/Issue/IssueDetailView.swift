import SwiftUI

@Observable
@MainActor
final class IssueDetailModel {
    let ref: ItemRef
    let api: GitHubAPI
    var issue: IssueDetail?
    var isPR = false
    var html = ""
    var loading = false
    var busy = false
    var lastUpdated: Date?
    var refreshError: String?
    var error: String?
    var actionError: String?
    var actionErrorTitle: String?
    var scrollToLatestToken = 0

    init(ref: ItemRef, api: GitHubAPI) {
        self.ref = ref
        self.api = api
    }

    func load() async {
        loading = true
        defer { loading = false }
        do {
            let r = try await api.issue(ref)
            guard let node = r.repository?.issueOrPullRequest else {
                error = "This issue doesn’t exist anymore, or this account can’t see it."
                return
            }
            if node.typename == "PullRequest" {
                isPR = true
                return
            }
            guard let issue = node.issue else { return }
            self.issue = issue
            renderHTML()
            lastUpdated = Date()
            error = nil
            refreshError = nil
        } catch {
            if isCancellation(error) { return }
            if issue == nil { self.error = error.localizedDescription } else { refreshError = error.localizedDescription }
        }
    }

    func renderHTML() {
        guard let issue else { return }
        let h = ConversationHTML.render(issue: issue)
        if h != html { html = h }
    }

    private func run(_ failure: String, _ op: () async throws -> Void) async -> Bool {
        busy = true
        defer { busy = false }
        do {
            try await op()
            await load()
            return true
        } catch {
            actionErrorTitle = failure
            actionError = error.localizedDescription
            return false
        }
    }

    func comment(_ body: String) async -> Bool {
        guard let issue else { return false }
        let ok = await run("Couldn’t post your comment") { try await api.addComment(subject: issue.id, body: body) }
        if ok { scrollToLatestToken += 1 }
        return ok
    }

    func setOpen(_ open: Bool) async {
        guard let issue else { return }
        _ = await run(open ? "Couldn’t reopen #\(ref.number)" : "Couldn’t close #\(ref.number)") { try await api.mutate(open ? Q.reopenIssue : Q.closeIssue, ["id": issue.id]) }
    }
}

struct IssueDetailView: View {
    let ref: ItemRef
    @Environment(AppModel.self) private var app
    @State private var model: IssueDetailModel?
    @State private var text = ""
    @State private var confirmClose = false
    @State private var feedback = CopyFeedback()
    @AppStorage(ConversationOrder.key) private var newestFirst = true
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var draftKey: String {
        DraftStore.key(account: app.cacheAccount, host: app.api?.host ?? "github.com", repo: ref.repo.full, number: ref.number, kind: "issue")
    }

    var body: some View {
        Group {
            if let model {
                if model.isPR {
                    PRDetailView(ref: ref)
                } else if let issue = model.issue {
                    content(model, issue)
                } else if let e = model.error {
                    ErrorStateView(title: "Couldn’t open #\(ref.number)", message: e) { Task { await model.load() } }
                } else {
                    LoadingView()
                }
            } else {
                LoadingView()
            }
        }
        .task(id: ref) {
            guard let api = app.api else { return }
            let m = IssueDetailModel(ref: ref, api: api)
            model = m
            text = DraftStore.shared.text(draftKey)
            await m.load()
        }
        .onChange(of: app.refreshTick) { Task { await model?.load() } }
        .onChange(of: text) { _, value in DraftStore.shared.setText(value, key: draftKey) }
        .onLiveTick { await model?.load() }
    }

    private func content(_ model: IssueDetailModel, _ issue: IssueDetail) -> some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(issue.title).font(.syTitle2.weight(.semibold)).foregroundStyle(Color.syText).textSelection(.enabled)
                    Text(verbatim: "#\(issue.number)").font(.syTitle2).foregroundStyle(Color.syDim)
                    ShortLinkButton(ref: ShortLink.ref(url: issue.url) ?? ref)
                }
                HStack(spacing: 8) {
                    StateBadge(state: issue.visualState)
                    Avatar(url: issue.author?.avatarUrl, size: 18)
                    Text(issue.author?.login ?? "ghost").fontWeight(.semibold).foregroundStyle(Color.syText)
                    ChipView(text: ref.repo.full, color: .syTeal, icon: "book.closed.fill")
                    ChipView(text: plural(issue.comments.totalCount, "comment", "comments"), color: .sySky, icon: "bubble.left.fill")
                    Spacer(minLength: 0)
                    ConversationSortMenu()
                    Text(Fmt.rel(issue.createdAt)).foregroundStyle(Color.syMuted).help(Fmt.full.string(from: issue.createdAt))
                }
                .font(.syCallout)
                .lineLimit(1)
                if !issue.labels.nodes.isEmpty || !issue.assignees.nodes.isEmpty {
                    FlowLayout(spacing: 6, lineSpacing: 6) {
                        ForEach(issue.labels.nodes, id: \.name) { LabelChip(label: $0) }
                        if !issue.assignees.nodes.isEmpty {
                            Text("Assignees:").font(.syCaption).foregroundStyle(Color.syMuted).padding(.leading, issue.labels.nodes.isEmpty ? 0 : 6)
                            ForEach(issue.assignees.nodes, id: \.login) { Avatar(url: $0.avatarUrl, size: 18).help($0.login) }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .background { PYBackdrop(tints: [issue.visualState.color, .syAccent], base: .clear, strength: 1.2).equatable() }
            if !PRGlass.isOn(reduceTransparency) { Rectangle().fill(Color.syLine).frame(height: 1) }
            HTMLView(html: model.html, scrollToLatestToken: model.scrollToLatestToken, onLink: { url in
                if let route = GitHubURL.parse(url.absoluteString, allowShort: false) { app.open(route, push: true) } else { LinkBrowser.open(url) }
            })
            .task(id: newestFirst) { model.renderHTML() }
            .liveRefresh(updated: model.lastUpdated, refreshing: model.loading, footer: false, web: true, button: false) { await model.load() }
            if PRGlass.isOn(reduceTransparency) {
                PRGlassComposer(text: $text, placeholder: "Comment (Markdown) — ⌘↩ to send", minHeight: 38, raised: true) {
                    PRRoundSendButton(text: text, busy: model.busy) {
                        let body = text
                        Task { if await model.comment(body) { text = "" } }
                    }
                }
                .padding(.horizontal, PRGlass.inset)
                .padding(.top, 6)
                .padding(.bottom, 12)
            } else {
                Rectangle().fill(Color.syLine).frame(height: 1)
                HStack(alignment: .bottom, spacing: 8) {
                    ComposerBox(text: $text, placeholder: "Comment (Markdown) — ⌘↩ to send", minHeight: 56).frame(height: 64)
                    CommentSendButton(text: text, busy: model.busy) {
                        let body = text
                        Task { if await model.comment(body) { text = "" } }
                    }
                }
                .padding(10)
                .background(Theme.isBrand ? Color.syBar : Color.clear)
            }
        }
        .detailTitle("\(ref.repo.name) #\(issue.number)", subtitle: issue.issueState == "OPEN" ? "Open issue · \(ref.repo.owner)" : "Closed issue · \(ref.repo.owner)")
        .task(id: issue.url) { app.noteCanonical(ref, url: issue.url) }
        .panelToolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                RefreshPill(updated: model.lastUpdated, refreshing: model.loading || model.busy, error: model.refreshError) {
                    Task { await model.load() }
                }
                if issue.viewerCanUpdate {
                    if issue.issueState == "OPEN" {
                        Button { confirmClose = true } label: { Label("Close", systemImage: "checkmark.circle") }
                            .labelStyle(.titleAndIcon)
                            .help("Close issue")
                    } else {
                        Button { Task { await model.setOpen(true) } } label: { Label("Reopen", systemImage: "arrow.uturn.backward.circle") }
                            .labelStyle(.titleAndIcon)
                            .help("Reopen issue")
                    }
                }
                ControlGroup {
                    Button {
                        feedback.copy(issue.url)
                    } label: { Label("Copy Link", systemImage: feedback.copied ? "checkmark" : "link").contentTransition(.symbolEffect(.replace)) }
                        .help("Copy link")
                    Button { openInBrowser(issue.url) } label: { Label("Open in Browser", systemImage: "safari") }
                        .help("Open in browser")
                } label: {
                    Label("Share", systemImage: "link")
                }
            }
        }
        .confirmationDialog("Close issue #\(issue.number)?", isPresented: $confirmClose) {
            Button("Close issue", role: .destructive) { Task { await model.setOpen(false) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("You can reopen it later.")
        }
        .alert(model.actionErrorTitle ?? "Couldn’t finish that", isPresented: Binding(get: { model.actionError != nil }, set: { if !$0 { model.actionError = nil } })) {
            Button("OK") {}
        } message: {
            Text(model.actionError ?? "")
        }
    }
}
