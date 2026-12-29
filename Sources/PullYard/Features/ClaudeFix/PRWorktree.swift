import Foundation

struct PRWorktree: Equatable {
    let path: String
    let branch: String
    let remote: String
    let headOid: String
    let reused: Bool
    let dirty: Bool
    var ownCommits = 0
    var pushable = true
}

struct GitError: LocalizedError {
    let message: String
    var status: Int32?
    var errorDescription: String? { message }
}

struct WorktreeIgnoredFiles: LocalizedError, Equatable {
    let files: [String]

    var names: String { Self.names(files) }
    var errorDescription: String? { "Ignored files in this worktree would be deleted too: \(names)." }

    static func names(_ files: [String]) -> String {
        files.prefix(3).joined(separator: ", ") + (files.count > 3 ? " and \(files.count - 3) more" : "")
    }
}

enum PRWorktrees {
    static let folder = ".claude/worktrees"

    static func path(clone: String, number: Int) -> String {
        URL(fileURLWithPath: clone).standardizedFileURL.appendingPathComponent(folder).appendingPathComponent("pr-\(number)").path
    }

    static func legacyPath(clone: String, number: Int) -> String {
        let url = URL(fileURLWithPath: clone).standardizedFileURL
        return url.deletingLastPathComponent().appendingPathComponent(url.lastPathComponent + "-worktrees").appendingPathComponent("pr-\(number)").path
    }

    static func excludeFolder(in clone: String) {
        guard let common = try? git(["rev-parse", "--path-format=absolute", "--git-common-dir"], in: clone) else { return }
        let info = URL(fileURLWithPath: common).appendingPathComponent("info", isDirectory: true)
        let file = info.appendingPathComponent("exclude")
        let line = "/" + folder + "/"
        let current = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        guard !current.split(separator: "\n").contains(where: { $0.trimmingCharacters(in: .whitespaces) == line }) else { return }
        try? FileManager.default.createDirectory(at: info, withIntermediateDirectories: true)
        let prefix = current.isEmpty || current.hasSuffix("\n") ? "" : "\n"
        try? (current + prefix + line + "\n").write(to: file, atomically: true, encoding: .utf8)
    }

    static func branch(number: Int) -> String { "pullyard/pr-\(number)" }

    static func pullRef(_ number: Int) -> String { "refs/pullyard/pr/\(number)" }

    private final class Collected: @unchecked Sendable { var data = Data() }

    static func run(_ executable: String, _ args: [String], in dir: String, timeout: TimeInterval) throws -> (out: String, err: String, status: Int32) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = args
        p.currentDirectoryURL = URL(fileURLWithPath: dir)
        var env = ProcessInfo.processInfo.environment
        for key in ["GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR", "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_NAMESPACE", "GIT_PREFIX"] {
            env.removeValue(forKey: key)
        }
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:" + (env["PATH"] ?? "")
        env["GIT_TERMINAL_PROMPT"] = "0"
        env["GIT_OPTIONAL_LOCKS"] = "0"
        env["LC_ALL"] = "C"
        p.environment = env
        let out = Pipe(), err = Pipe()
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = out
        p.standardError = err
        try p.run()
        let expired = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: expired)
        let errors = Collected(), reading = DispatchGroup()
        DispatchQueue.global(qos: .userInitiated).async(group: reading) { errors.data = err.fileHandleForReading.readDataToEndOfFile() }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        reading.wait()
        p.waitUntilExit()
        expired.cancel()
        return (String(decoding: data, as: UTF8.self), String(decoding: errors.data, as: UTF8.self), p.terminationReason == .exit ? p.terminationStatus : -1)
    }

    static func output(_ args: [String], in dir: String, timeout: TimeInterval = 60) throws -> String {
        let safe = ["git", "-c", "core.hooksPath=/dev/null", "-c", "core.quotepath=off", "-c", "core.fsmonitor=false", "-c", "submodule.recurse=false", "--no-pager"]
        let r = try run("/usr/bin/env", safe + args, in: dir, timeout: timeout)
        guard r.status == 0 else {
            let msg = r.err.trimmingCharacters(in: .whitespacesAndNewlines)
            var name = args[...]
            while name.first == "-c" { name = name.dropFirst(2) }
            let reason = r.status == -1 ? "it was stopped or took too long" : "exit \(r.status)"
            throw GitError(message: "git \(name.first ?? "") failed: \(msg.isEmpty ? reason : msg)", status: r.status)
        }
        return r.out
    }

    @discardableResult
    static func git(_ args: [String], in dir: String, timeout: TimeInterval = 60) throws -> String {
        try output(args, in: dir, timeout: timeout).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func remote(for repo: RepoRef, remotes: String) -> String? {
        let target = repo.full.lowercased()
        for line in remotes.split(separator: "\n") {
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard parts.count >= 2 else { continue }
            var url = parts[1].lowercased()
            if url.hasSuffix(".git") { url.removeLast(4) }
            if url.hasSuffix("/" + target) || url.hasSuffix(":" + target) { return String(parts[0]) }
        }
        return nil
    }

    static func pushes(to repo: RepoRef, remote: String, remotes: String) -> Bool {
        let targets = remotes.split(separator: "\n").filter { line in
            line.split(whereSeparator: { $0 == " " || $0 == "\t" }).first.map(String.init) == remote && line.contains("(push)")
        }
        return !targets.isEmpty && targets.allSatisfy { self.remote(for: repo, remotes: String($0)) != nil }
    }

    static func prepare(clone: String, repo: RepoRef, number: Int, expecting expected: String? = nil) throws -> PRWorktree {
        try WorktreeSafety.checkFilters(in: clone)
        let remotes = try git(["remote", "-v"], in: clone)
        let match = remote(for: repo, remotes: remotes), remote = match ?? "origin"
        let pushable = pushes(to: repo, remote: remote, remotes: remotes)
        let fetched = "refs/pullyard/fetch/\(number)"
        try git(["fetch", "--quiet", "--no-tags", "--no-recurse-submodules", remote, "+refs/pull/\(number)/head:\(fetched)"], in: clone, timeout: 600)
        defer { _ = try? git(["update-ref", "-d", fetched], in: clone) }
        let head = try git(["rev-parse", "--verify", fetched + "^{commit}"], in: clone)
        guard match != nil || head == expected else {
            throw GitError(message: "No remote of \(clone) points to \(repo.full), and pull request #\(number) of origin is at another commit. Add a remote for \(repo.full), or refresh the pull request and try again.")
        }
        let branch = branch(number: number), ref = "refs/heads/" + branch
        let entries = try WorktreeSafety.entries(in: clone)
        func entry(_ path: String) -> WorktreeEntry? { entries.first { $0.path == PipelineRolePolicy.real(path) } }
        let legacy = legacyPath(clone: clone, number: number)
        let useLegacy = entry(legacy) != nil && FileManager.default.fileExists(atPath: legacy)
        let path = useLegacy ? legacy : path(clone: clone, number: number)
        if (try? FileManager.default.destinationOfSymbolicLink(atPath: path)) != nil {
            throw GitError(message: "\(path) is a link, not a worktree folder. Remove the link first.")
        }
        if !useLegacy { excludeFolder(in: clone) }
        let known = [head] + (try WorktreeSafety.exists(pullRef(number), in: clone) ? [pullRef(number)] : [])

        if entry(path) != nil, FileManager.default.fileExists(atPath: path) {
            try WorktreeSafety.verify(path)
            try WorktreeSafety.checkFilters(in: path)
            var current = try git(["rev-parse", "HEAD"], in: path)
            var dirty = true, own = 0
            do {
                let changed = try WorktreeSafety.changes(in: path).changed
                let busy = try WorktreeSafety.operation(in: path) != nil
                own = try WorktreeSafety.ownCommits(of: "HEAD", in: path, besides: known)
                if try WorktreeSafety.exists(ref, in: path) { own = max(own, try WorktreeSafety.ownCommits(of: ref, in: path, besides: known)) }
                dirty = !changed.isEmpty || busy
            } catch {
                return PRWorktree(path: path, branch: branch, remote: remote, headOid: current, reused: true, dirty: true, ownCommits: own, pushable: pushable)
            }
            if !dirty, own == 0 {
                let checkedOut = try? git(["symbolic-ref", "-q", "HEAD"], in: path)
                if current != head || checkedOut != ref {
                    try git(["checkout", "--quiet", "--no-overwrite-ignore", "-B", branch, head], in: path, timeout: 600)
                    current = try git(["rev-parse", "HEAD"], in: path)
                }
                if current == head { try git(["update-ref", pullRef(number), head], in: clone) }
            }
            return PRWorktree(path: path, branch: branch, remote: remote, headOid: current, reused: true, dirty: dirty, ownCommits: own, pushable: pushable)
        }

        if let missing = entry(path) {
            var visited = missing.detached ? [missing.head] : []
            if let log = try WorktreeSafety.adminFolder(of: path, in: clone).map({ $0 + "/logs/HEAD" }), FileManager.default.fileExists(atPath: log) {
                visited += try String(contentsOfFile: log, encoding: .utf8).split(separator: "\n").flatMap { $0.split(separator: " ").prefix(2).map(String.init) }
            }
            let stray = try WorktreeSafety.strayCommits(from: visited, in: clone, besides: [fetched, pullRef(number)])
            if let many = WorktreeSafety.tooMany(stray) { throw GitError(message: many) }
            for commit in stray { try WorktreeSafety.keep(commit, as: "\(branch)-saved-\(commit.prefix(7))", in: clone) }
            try git(["worktree", "remove", path], in: clone)
        } else if let inside = try? FileManager.default.contentsOfDirectory(atPath: path), !inside.isEmpty {
            throw GitError(message: "\(path) already exists and is not a worktree of this repository.")
        }
        if try WorktreeSafety.exists(ref, in: clone), (try? WorktreeSafety.ownCommits(of: ref, in: clone, besides: known)) != 0 {
            let commit = try git(["rev-parse", ref], in: clone)
            try WorktreeSafety.keep(commit, as: "\(branch)-saved-\(commit.prefix(7))", in: clone)
        }
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try git(["worktree", "add", "--quiet", "--no-track", "-B", branch, path, head], in: clone, timeout: 600)
        try git(["update-ref", pullRef(number), head], in: clone)
        return PRWorktree(path: path, branch: branch, remote: remote, headOid: head, reused: false, dirty: false, pushable: pushable)
    }

    static func existing(clone: String, number: Int) -> String? {
        (try? locate(clone: clone, number: number)) ?? nil
    }

    private static func locate(clone: String, number: Int) throws -> String? {
        let known = Set(try WorktreeSafety.entries(in: clone).map(\.path))
        return [path(clone: clone, number: number), legacyPath(clone: clone, number: number)].first { p in
            FileManager.default.fileExists(atPath: p) && known.contains(PipelineRolePolicy.real(p))
        }
    }

    static func remove(clone: String, number: Int, losing agreed: [String] = []) throws {
        guard let path = try locate(clone: clone, number: number) else { return }
        func check() throws -> WorktreeState {
            let state = try WorktreeSafety.inspect(path, besides: [pullRef(number)])
            if let blocked = state.blocked { throw GitError(message: blocked) }
            if let operation = state.operation { throw GitError(message: "A \(operation) is not finished in this worktree. Finish or abort it first.") }
            guard state.changed.isEmpty else { throw GitError(message: "The worktree has uncommitted changes. Commit or discard them first.") }
            guard Set(state.ignored).isSubset(of: agreed) else { throw WorktreeIgnoredFiles(files: state.ignored) }
            return state
        }
        let state = try check()
        for saved in state.savedBranches { try WorktreeSafety.keep(saved.commit, as: saved.branch, in: clone) }
        if !state.savedBranches.isEmpty { _ = try check() }
        try git(["-c", "status.showUntrackedFiles=all", "worktree", "remove", path], in: clone, timeout: 600)
        let branch = branch(number: number), ref = "refs/heads/" + branch, pull = pullRef(number)
        guard let known = try? WorktreeSafety.exists(pull, in: clone) ? [pull] : [],
              (try? WorktreeSafety.exists(ref, in: clone)) == true,
              (try? WorktreeSafety.ownCommits(of: ref, in: clone, besides: known, local: ["--exclude=" + branch, "--branches"])) == 0,
              (try? git(["branch", "-D", branch], in: clone)) != nil else { return }
        _ = try? git(["update-ref", "-d", pull], in: clone)
    }

    static func adapt(_ prompt: String, worktree: PRWorktree, pr: PullRequestDetail, repo: RepoRef) -> String {
        var note = "You are working in an isolated git worktree at \(worktree.path) on local branch \(worktree.branch), checked out at the pull request head \(worktree.headOid.prefix(12)). Do not run `gh pr checkout` and do not switch branches; my main checkout is not affected."
        if worktree.dirty { note += " The worktree already has uncommitted changes from an earlier session; keep them unless they conflict with this task." }
        if worktree.ownCommits > 0 { note += " The worktree has \(worktree.ownCommits) local \(worktree.ownCommits == 1 ? "commit that is" : "commits that are") not on the pull request; do not reset or drop them." }
        var out = prompt
        let checkout = [
            FixPrompt.checkoutStep(pr.number),
            "Before starting: make sure the working tree is on the PR branch — run `gh pr checkout \(pr.number)` and `git pull`. If there are uncommitted local changes, stop and ask me first."
        ]
        if let hit = checkout.first(where: { out.contains($0) }) {
            out = out.replacingOccurrences(of: hit, with: hit.hasPrefix("Before starting") ? "Before starting: " + note : note)
        } else {
            out = note + "\n\n" + out
        }
        let push: String
        if let head = pr.headRepository?.nameWithOwner {
            if head.lowercased() != repo.full.lowercased() {
                push = "ask me before pushing: this pull request's branch lives in the fork \(head)"
            } else if !worktree.pushable {
                push = "ask me before pushing: \(worktree.remote) does not push to the repository of this pull request"
            } else if GitRefName.isPlain(pr.headRefName), GitRefName.isPlain(worktree.remote) {
                push = "`git push \(worktree.remote) HEAD:\(pr.headRefName)`"
            } else {
                push = "ask me before pushing: the branch name has unusual characters"
            }
        } else {
            push = "ask me before pushing: the repository this pull request came from is not available"
        }
        return out.replacingOccurrences(of: "(`git push`)", with: "(\(push))")
    }
}
