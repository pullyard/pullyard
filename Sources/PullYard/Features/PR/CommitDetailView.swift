import SwiftUI

struct CommitDetailView: View {
    let repo: RepoRef
    let sha: String
    @Environment(AppModel.self) private var app
    @State private var commit: CommitDetailREST?
    @State private var feedback = CopyFeedback()
    @State private var files: [DiffFile] = []
    @State private var collapsed: Set<String> = []
    @State private var error: String?

    var body: some View {
        Group {
            if let commit {
                VStack(spacing: 0) {
                    header(commit)
                    Divider()
                    PlainDiffList(files: files, collapsed: $collapsed)
                }
            } else if let error {
                ErrorStateView(title: "Couldn’t load this commit", message: error) { Task { await load() } }
            } else {
                LoadingView()
            }
        }
        .detailTitle(String(sha.prefix(7)), subtitle: repo.full)
        .panelToolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button { feedback.copy(sha) } label: { Label("Copy SHA", systemImage: feedback.copied ? "checkmark" : "doc.on.doc").contentTransition(.symbolEffect(.replace)) }
                    .help("Copy commit SHA")
                if let url = commit?.htmlUrl {
                    Button { openInBrowser(url) } label: { Label("Open in browser", systemImage: "safari") }
                        .help("Open in browser")
                }
            }
        }
        .task(id: sha) { await load() }
    }

    private func header(_ c: CommitDetailREST) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            let lines = c.commit.message.components(separatedBy: "\n")
            Text(lines.first ?? "").font(.syTitle3.weight(.semibold)).textSelection(.enabled)
            let rest = lines.dropFirst().joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !rest.isEmpty {
                Text(rest).font(.syCallout.monospaced()).foregroundStyle(Color.syMuted).textSelection(.enabled)
            }
            HStack(spacing: 8) {
                Avatar(url: c.author?.avatarUrl, size: 18)
                Text(c.author?.login ?? c.commit.author?.name ?? "").fontWeight(.semibold)
                Text(Fmt.rel(c.commit.author?.date)).foregroundStyle(Color.syMuted)
                Text(c.sha).font(.syCaption.monospaced()).foregroundStyle(Color.syMuted).textSelection(.enabled)
                if let s = c.stats { DiffStat(additions: s.additions, deletions: s.deletions) }
            }
            .font(.syCallout)
        }
        .padding(16)
    }

    private func load() async {
        do {
            guard let c = try await app.commitDetail(repo, sha: sha) else { return }
            let raw = c.files ?? []
            files = await Task.detached { raw.map(DiffFile.init) }.value
            collapsed = Set(files.filter { $0.lines.count > 1500 }.map(\.id))
            commit = c
        } catch {
            if isCancellation(error) { return }
            self.error = error.localizedDescription
        }
    }
}
