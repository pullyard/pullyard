import SwiftUI

/// Which sessions work in a worktree instead of the project folder. Uses the archive's rule for where a
/// chat worked; the archive still keeps a worktree the user made by hand outside `.claude/worktrees`.
@Observable
@MainActor
final class SessionWorktrees {
    static let shared = SessionWorktrees()

    /// Names of the worktrees per session id. Sessions of the project folder have no entry.
    private(set) var names: [String: [String]] = [:]

    private var read: Set<String> = []

    struct Seen: Sendable {
        let modified: Date
        let trees: [String]
        let at: Date
        let used: [String]
    }

    @ObservationIgnored private var seen: [String: Seen] = [:]
    @ObservationIgnored private var task: Task<Void, Never>?

    /// The history of the chat decides. The header doesn't: it moves to wherever the agent last changed a file,
    /// so it only counts for a chat that wasn't read yet.
    func names(_ sessionID: String, shown: String?) -> [String] {
        if let known = names[sessionID] { return known }
        guard !read.contains(sessionID), let shown, Self.isWorktree(shown) else { return [] }
        return [(shown as NSString).lastPathComponent]
    }

    /// In a linked worktree `.git` is a file, wherever the folder is.
    nonisolated static func isWorktree(_ path: String) -> Bool {
        var isFolder: ObjCBool = false
        return FileManager.default.fileExists(atPath: path + "/.git", isDirectory: &isFolder) && !isFolder.boolValue
    }

    func update(_ projects: [ClaudeProject]) {
        guard task == nil else { return }
        let seen = seen
        task = Task {
            let next = await Task.detached(priority: .utility) { Self.look(projects, seen: seen) }.value
            self.seen = next
            let names = next.compactMapValues { s in s.used.isEmpty ? nil : s.used.map { ($0 as NSString).lastPathComponent } }
            if names != self.names { self.names = names }
            let read = Set(next.keys)
            if read != self.read { self.read = read }
            task = nil
        }
    }

    nonisolated static func look(_ projects: [ClaudeProject], seen: [String: Seen], now: Date = Date()) -> [String: Seen] {
        var out: [String: Seen] = [:]
        for project in projects where project.exists {
            // Most projects have no worktrees; don't start git for them.
            let git = project.path + "/.git"
            var isFolder: ObjCBool = false
            if FileManager.default.fileExists(atPath: git, isDirectory: &isFolder), isFolder.boolValue,
               (try? FileManager.default.contentsOfDirectory(atPath: git + "/worktrees"))?.isEmpty != false { continue }
            let trees = PipelineCleanup.worktrees(of: project.path).filter(FileManager.default.fileExists)
            // git can fail for a moment; that must not take the marks away.
            if trees.isEmpty { for s in project.sessions { out[s.id] = seen[s.id] } }
            guard trees.count > 1 else { continue }
            let oldest = trees.dropFirst().compactMap { PipelineCleanup.born($0) }.min() ?? .distantPast
            for s in project.sessions where s.modified >= oldest {
                // A working session's file grows all the time and can be long, so it is read once a minute.
                if let old = seen[s.id], old.trees == trees, old.modified == s.modified || now.timeIntervalSince(old.at) < 60 {
                    out[s.id] = old
                    continue
                }
                let used = PipelineCleanup.workplaces(folder: s.cwd, shown: nil, history: [PipelineCleanup.read(s.file)], in: trees).subtracting([trees[0]])
                out[s.id] = Seen(modified: s.modified, trees: trees, at: now, used: used.sorted())
            }
        }
        return out
    }
}

/// Quiet mark before the title of a session that works in a worktree.
struct WorktreeMark: View {
    let sessionID: String
    /// The checkout an open tab's header shows.
    var shown: String?

    var body: some View {
        let names = SessionWorktrees.shared.names(sessionID, shown: shown)
        if !names.isEmpty {
            Image(systemName: "square.stack.3d.up")
                .font(.sy(size: 10))
                .foregroundStyle(Color.syDim)
                .help("Works in the worktree " + names.joined(separator: ", "))
                .accessibilityLabel("Worktree " + names.joined(separator: ", "))
        }
    }
}
