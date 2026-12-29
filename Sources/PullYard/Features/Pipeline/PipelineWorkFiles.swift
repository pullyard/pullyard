import Foundation

/// What a run reads from the project, and the files it hands to the next agent. Blocking; call off the main thread.
enum PipelineWorkFiles {
    struct Start {
        let base: String?
        let tree: String
        let git: PipelineGitState
    }

    struct Ready {
        /// Top folder of the checkout.
        let root: String
        /// The run's own folder for temporary files, outside the checkout.
        let scratch: String
        let tree: String
        let git: PipelineGitState
        var plan: String?
        var patch: String?
        var changed: [String] = []
        /// What changed since the last round of the same step; nil in the first one.
        var since: [String]?
    }

    static func start(kind: PipelineKind, folder: String) throws -> Start {
        let git = try PipelineSnapshot.gitState(in: folder)
        let tree = try PipelineSnapshot.tree(in: folder)
        guard kind == .reviewOnly else { return Start(base: git.head, tree: tree, git: git) }
        guard let head = git.head else { throw PipelineError(message: "This project has no commits yet, so there is nothing to compare with.") }
        let base = mergeBase(in: folder) ?? head
        guard try !PipelineSnapshot.changes(from: base, to: tree, in: folder).isEmpty else {
            throw PipelineError(message: "There are no changes to review: this folder is the same as its main branch.")
        }
        return Start(base: base, tree: tree, git: git)
    }

    /// Where the current branch left the main one.
    private static func mergeBase(in dir: String) -> String? {
        func line(_ args: [String]) -> String? {
            let r = Git.run(args, in: dir, timeout: 10)
            let s = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
            return r.ok && !s.isEmpty ? s : nil
        }
        let names = [line(["symbolic-ref", "-q", "refs/remotes/origin/HEAD"])].compactMap { $0 } + ["refs/remotes/origin/main", "refs/remotes/origin/master", "refs/heads/main", "refs/heads/master"]
        return names.lazy.compactMap { line(["merge-base", "HEAD", $0]) }.first
    }

    static func prepare(run: PipelineRun, handoff: PipelineHandoff, folder: URL) throws -> Ready {
        let fm = FileManager.default
        let scratch = folder.appendingPathComponent("work", isDirectory: true)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: true)
        let top = Git.run(["rev-parse", "--show-toplevel"], in: run.worktree, timeout: 10)
        let root = top.out.trimmingCharacters(in: .whitespacesAndNewlines)
        guard top.ok, !root.isEmpty else { throw PipelineError(message: "The folder of this task is gone: \(run.worktree)") }
        var out = Ready(root: root, scratch: scratch.path, tree: try PipelineSnapshot.tree(in: run.worktree), git: try PipelineSnapshot.gitState(in: run.worktree))
        // Written again for every agent, so nobody works from a copy another agent touched.
        if let path = handoff.planPath {
            let copy = scratch.appendingPathComponent("plan.md")
            try Data(contentsOf: URL(fileURLWithPath: path)).write(to: copy, options: .atomic)
            out.plan = copy.path
        }
        if handoff.step == .review || handoff.step == .test, let base = run.baseCommit ?? run.baseTree {
            out.changed = try PipelineSnapshot.changes(from: base, to: out.tree, in: run.worktree).map { "\($0.kind.rawValue) \($0.path)" }
            let copy = scratch.appendingPathComponent("changes.patch")
            try Data(PipelineSnapshot.patch(from: base, to: out.tree, in: run.worktree).utf8).write(to: copy, options: .atomic)
            out.patch = copy.path
            if let last = run.stages.last(where: { $0.step == handoff.step && $0.report != nil })?.treeAfter {
                out.since = try PipelineSnapshot.changes(from: last, to: out.tree, in: run.worktree).map(\.path)
            }
        }
        return out
    }
}
