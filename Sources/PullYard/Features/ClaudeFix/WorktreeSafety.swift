import Foundation

struct WorktreeState: Equatable, Sendable {
    var head = ""
    var changed: [String] = []
    var operation: String?
    var ignored: [String] = []
    var strayCommits: [String] = []
    var blocked: String?

    var unsaved: Int { changed.count + (operation == nil ? 0 : 1) }
    var savedBranch: String? { strayCommits.first.map { "pullyard/saved-" + $0.prefix(7) } }
}

struct WorktreeEntry: Equatable {
    var path = ""
    var head = ""
    var detached = false
    var locked: String?

    static func parse(_ porcelain: String) -> [WorktreeEntry] {
        porcelain.components(separatedBy: "\n\n").compactMap { block in
            var entry = WorktreeEntry()
            for line in block.split(separator: "\n") {
                if line.hasPrefix("worktree ") { entry.path = PipelineRolePolicy.real(String(line.dropFirst(9))) }
                else if line.hasPrefix("HEAD ") { entry.head = String(line.dropFirst(5)) }
                else if line == "detached" { entry.detached = true }
                else if line == "locked" || line.hasPrefix("locked ") { entry.locked = String(line.dropFirst(7)) }
            }
            return entry.path.isEmpty ? nil : entry
        }
    }
}

enum WorktreeSafety {
    private static let buildFolders: Set<String> = [
        "node_modules", "target", "bin", "obj", "build", "dist", ".venv", ".gradle", "__pycache__", ".dart_tool", ".next",
        ".build", "Pods", "DerivedData"
    ]
    private static let operations = [
        ("rebase-merge", "rebase"), ("rebase-apply", "rebase"), ("MERGE_HEAD", "merge"),
        ("CHERRY_PICK_HEAD", "cherry-pick"), ("REVERT_HEAD", "revert"), ("BISECT_LOG", "bisect")
    ]

    static func entries(in clone: String) throws -> [WorktreeEntry] {
        WorktreeEntry.parse(try PRWorktrees.git(["worktree", "list", "--porcelain"], in: clone))
    }

    static func verify(_ path: String) throws {
        let top = try PRWorktrees.git(["rev-parse", "--show-toplevel"], in: path)
        guard PipelineRolePolicy.real(top) == PipelineRolePolicy.real(path) else {
            throw GitError(message: "\(path) is no longer a worktree of its own. Nothing was changed there.")
        }
    }

    static func inspect(_ path: String, besides refs: [String] = []) throws -> WorktreeState {
        try verify(path)
        var state = WorktreeState(head: try PRWorktrees.git(["rev-parse", "--verify", "HEAD^{commit}"], in: path))
        (state.changed, state.ignored) = try changes(in: path)
        state.operation = try operation(in: path)
        state.strayCommits = try strayCommits(in: path, besides: refs)
        state.blocked = try blocker(path)
        return state
    }

    static func changes(in path: String) throws -> (changed: [String], ignored: [String]) {
        let status = try PRWorktrees.output(["-c", "status.showUntrackedFiles=all", "status", "--porcelain=v1", "-z", "--untracked-files=all",
                                             "--ignore-submodules=none", "--ignored=matching"], in: path)
        var changed: [String] = [], ignored: [String] = []
        var rows = status.split(separator: "\0", omittingEmptySubsequences: true).makeIterator()
        while let row = rows.next() {
            let code = row.prefix(2), name = String(row.dropFirst(3))
            if code == "!!" {
                let parts = name.split(separator: "/").map(String.init)
                if parts.last != ".DS_Store", !parts.contains(where: buildFolders.contains) { ignored.append(name) }
                continue
            }
            changed.append(name)
            if code.contains("R") || code.contains("C") { _ = rows.next() }
        }
        for row in try PRWorktrees.output(["ls-files", "-v", "-z"], in: path).split(separator: "\0") {
            guard let tag = row.first else { continue }
            let name = String(row.dropFirst(2))
            let hidden = tag.isLowercase || tag == "S" && FileManager.default.fileExists(atPath: path + "/" + name)
            if hidden, !changed.contains(name) { changed.append(name) }
        }
        return (changed, ignored)
    }

    static func operation(in path: String) throws -> String? {
        let folder = try PRWorktrees.git(["rev-parse", "--absolute-git-dir"], in: path)
        return operations.first { FileManager.default.fileExists(atPath: folder + "/" + $0.0) }?.1
    }

    static func ownCommits(of revision: String, in dir: String, besides known: [String], local: [String] = []) throws -> Int {
        let count = try PRWorktrees.git(["rev-list", "--count", revision, "--not"] + local + ["--remotes"] + known, in: dir)
        guard let n = Int(count) else { throw GitError(message: "git rev-list gave no count") }
        return n
    }

    static func exists(_ ref: String, in dir: String) throws -> Bool {
        do {
            try PRWorktrees.git(["show-ref", "--verify", "--quiet", ref], in: dir)
            return true
        } catch let error as GitError where error.status == 1 {
            return false
        }
    }

    static func keep(_ commit: String, as branch: String, in dir: String) throws {
        if try exists("refs/heads/" + branch, in: dir), try PRWorktrees.git(["rev-parse", "refs/heads/" + branch], in: dir) == commit { return }
        try PRWorktrees.git(["branch", "--no-track", branch, commit], in: dir)
    }

    private static func strayCommits(in path: String, besides refs: [String]) throws -> [String] {
        var seen = Set<String>()
        let visited = try PRWorktrees.git(["reflog", "show", "--format=%H", "HEAD"], in: path).split(separator: "\n").map(String.init)
            .filter { seen.insert($0).inserted }.prefix(5000)
        let known = try refs.filter { try exists($0, in: path) }
        return try PRWorktrees.git(["rev-list", "--ignore-missing", "HEAD"] + visited + ["--not", "--branches", "--remotes", "--tags"] + known, in: path)
            .split(separator: "\n").map(String.init)
    }

    private static func blocker(_ path: String) throws -> String? {
        let real = PipelineRolePolicy.real(path), all = try entries(in: path)
        if let reason = all.first(where: { $0.path == real })?.locked {
            return "The worktree is locked" + (reason.isEmpty ? "." : ": \(reason)")
        }
        func inside(_ other: String) -> String { "Another repository or worktree is inside: \(other). Move or remove it first." }
        if let other = all.first(where: { $0.path.hasPrefix(real + "/") && FileManager.default.fileExists(atPath: $0.path) }) { return inside(other.path) }
        let modules = try PRWorktrees.git(["rev-parse", "--absolute-git-dir"], in: path) + "/modules"
        if FileManager.default.fileExists(atPath: modules), try !FileManager.default.contentsOfDirectory(atPath: modules).isEmpty {
            return "This worktree has submodules. Remove it with git after checking them."
        }
        let found = try PRWorktrees.run("/usr/bin/find", [real, "-mindepth", "2", "-name", ".git", "-print0", "-prune"], in: real, timeout: 120)
        guard found.status == 0 else { throw GitError(message: "Couldn’t look for other repositories in \(path)") }
        for git in found.out.split(separator: "\0") {
            let clone = (String(git) as NSString).deletingLastPathComponent
            if !isUntouchedPackage(clone) { return inside(clone) }
        }
        return nil
    }

    private static func isUntouchedPackage(_ clone: String) -> Bool {
        let parts = clone.split(separator: "/").suffix(3)
        guard parts.count == 3, let owner = parts.first, owner == ".build" || owner == "SourcePackages", parts.dropFirst().first == "checkouts",
              let (changed, ignored) = try? changes(in: clone), changed.isEmpty, ignored.isEmpty,
              let own = try? PRWorktrees.git(["rev-list", "-n1", "HEAD", "--all", "--not", "--remotes", "--tags"], in: clone) else { return false }
        return own.isEmpty
    }
}
