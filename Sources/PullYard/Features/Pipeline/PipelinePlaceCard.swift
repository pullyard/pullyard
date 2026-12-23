import SwiftUI

/// Where the agents of a task work: a new worktree, the project's own folder, or a worktree that already exists.
struct PipelinePlaceCard: View {
    let project: String?
    let kind: PipelineKind
    /// The chosen checkout; nil makes a new worktree (or, for a review, reads the project folder).
    @Binding var worktree: String?
    @State private var entries: [GitWorktreeEntry] = []
    @State private var open = false

    enum Choice: Equatable { case new, project, existing(GitWorktreeEntry) }

    static func choice(_ worktree: String?, project: String, kind: PipelineKind, entries: [GitWorktreeEntry]) -> Choice {
        guard let worktree else { return kind == .reviewOnly ? .project : .new }
        if same(worktree, project) { return .project }
        return entries.first { same($0.path, worktree) }.map(Choice.existing) ?? .project
    }

    private static func same(_ a: String, _ b: String) -> Bool { ActiveWorktree.standard(a) == ActiveWorktree.standard(b) }

    private var choice: Choice { Self.choice(worktree, project: project ?? "", kind: kind, entries: entries) }
    private var others: [GitWorktreeEntry] { entries.filter { !Self.same($0.path, project ?? "") } }
    private var projectBranch: String? { entries.first { Self.same($0.path, project ?? "") }?.branch }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button { open.toggle() } label: {
                ImplementOptionCard(caption: kind == .reviewOnly ? "What to review" : "Where agents work", title: title(choice), subtitle: subtitle(choice)) {
                    IconTile(systemImage: icon(choice), color: .syTeal, size: 30)
                }
            }
            .buttonStyle(PYPress())
            .disabled(project == nil)
            .popover(isPresented: $open, arrowEdge: .bottom) { list }
            Text(note)
                .font(.syCaption)
                .foregroundStyle(choice == .new || kind == .reviewOnly ? Color.syMuted : Color.syAmberInk)
                .fixedSize(horizontal: false, vertical: true)
        }
        .task(id: project) {
            guard let project else { entries = []; return }
            let found = await Task.detached(priority: .utility) { GitWorktreeEntry.list(in: project) }.value
            guard !Task.isCancelled else { return }
            entries = found
            // Belongs to another project now.
            if let worktree, !Self.same(worktree, project), !found.contains(where: { Self.same($0.path, worktree) }) { self.worktree = nil }
        }
    }

    private var list: some View {
        ImplementChoiceList(title: kind == .reviewOnly ? "What to review" : "Where agents work") {
            if kind != .reviewOnly { row(.new) }
            row(.project)
            if !others.isEmpty {
                Text("Existing worktrees").font(.sySubheadline.weight(.medium)).foregroundStyle(Color.syDim)
                    .padding(.horizontal, 8).padding(.top, 8)
                ForEach(others) { row(.existing($0)) }
            }
        } footer: {
            EmptyView()
        }
    }

    private func row(_ c: Choice) -> some View {
        ImplementChoiceRow(selected: c == choice, title: title(c), subtitle: subtitle(c)) {
            IconTile(systemImage: icon(c), color: .syTeal, size: 24)
        } action: {
            switch c {
            case .new: worktree = nil
            case .project: worktree = project
            case .existing(let entry): worktree = entry.path
            }
            open = false
        }
    }

    private func icon(_ c: Choice) -> String {
        switch c {
        case .new: return "plus.square.on.square"
        case .project: return "folder"
        case .existing: return "square.stack.3d.up"
        }
    }

    private func title(_ c: Choice) -> String {
        switch c {
        case .new: return "New worktree"
        case .project: return "Main folder"
        case .existing(let entry): return entry.name
        }
    }

    private func subtitle(_ c: Choice) -> String {
        switch c {
        case .new: return "A separate copy on its own branch"
        case .project: return [projectBranch, project.map { ($0 as NSString).abbreviatingWithTildeInPath }].compactMap { $0 }.joined(separator: " · ")
        case .existing(let entry): return (entry.branch ?? "no branch") + " · " + (entry.path as NSString).abbreviatingWithTildeInPath
        }
    }

    private var note: String {
        if kind == .reviewOnly { return "The reviewer reads this folder as it is now, with your uncommitted changes. Nothing is changed." }
        switch choice {
        case .new: return "Made from the project’s last commit. Changes you have not committed are not in it."
        case .project, .existing: return "Agents change the files in this folder directly, next to your uncommitted changes. Don’t edit there while they work."
        }
    }
}
