import CryptoKit
import Foundation

/// Snapshots of a worktree as git trees. They go through a temporary index: no commit, no branch,
/// and the user's own index stays as it is. Blocking; call off the main thread.
enum PipelineSnapshot {
    struct Change: Equatable {
        enum Kind: String { case added = "A", modified = "M", deleted = "D", typeChanged = "T" }
        let kind: Kind
        let path: String
    }

    /// The tree of everything git doesn't ignore, untracked files included.
    static func tree(in dir: String) throws -> String {
        try withIndex(in: dir) { root, env in
            try git(["add", "-A"], root, env, "Couldn’t read the files")
            return try git(["write-tree"], root, env, "Couldn’t save the snapshot").trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    static func changes(from a: String, to b: String, in dir: String) throws -> [Change] {
        let parts = try git(["diff-tree", "-r", "-z", "--no-renames", "--name-status", a, b], dir, [:], "Couldn’t compare the snapshots")
            .split(separator: "\0").map(String.init)
        return stride(from: 0, to: parts.count - 1, by: 2).compactMap { i in
            Change.Kind(rawValue: parts[i]).map { Change(kind: $0, path: parts[i + 1]) }
        }
    }

    static func patch(from a: String, to b: String, in dir: String) throws -> String {
        try git(["diff", "--binary", "--no-color", a, b], dir, [:], "Couldn’t make the patch")
    }

    /// Puts back only the files that differ from `target`. Returns the tree afterwards.
    static func restore(_ target: String, in dir: String) throws -> String {
        let now = try tree(in: dir)
        let changed = try changes(from: target, to: now, in: dir)
        guard !changed.isEmpty else { return now }
        try withIndex(in: dir) { root, env in
            for c in changed where c.kind == .added {
                try FileManager.default.removeItem(atPath: root + "/" + c.path)
            }
            try git(["read-tree", target], root, env, "Couldn’t read the snapshot")
            let back = changed.filter { $0.kind != .added }.map(\.path)
            for start in stride(from: 0, to: back.count, by: 200) {
                try git(["checkout-index", "-f", "--"] + back[start..<min(start + 200, back.count)], root, env, "Couldn’t put the files back")
            }
        }
        return try tree(in: dir)
    }

    static func gitState(in dir: String) throws -> PipelineGitState {
        let refs = try git(["for-each-ref", "--format=%(refname) %(objectname)"], dir, [:], "Couldn’t read the branches")
        // Both fail on purpose in valid repositories: a detached HEAD, a branch without commits.
        let branch = Git.run(["symbolic-ref", "-q", "HEAD"], in: dir)
        let head = Git.run(["rev-parse", "-q", "--verify", "HEAD"], in: dir)
        func line(_ r: (out: String, ok: Bool, status: Int32)) -> String? { r.ok ? r.out.trimmingCharacters(in: .whitespacesAndNewlines) : nil }
        let digest = SHA256.hash(data: Data(refs.utf8)).map { String(format: "%02x", $0) }.joined()
        return PipelineGitState(branch: line(branch), head: line(head), refsDigest: digest)
    }

    private static func withIndex<T>(in dir: String, _ body: (_ root: String, _ env: [String: String]) throws -> T) throws -> T {
        let info = try git(["rev-parse", "--path-format=absolute", "--show-toplevel", "--git-path", "index"], dir, [:], "Not a git checkout")
            .split(separator: "\n").map(String.init)
        guard info.count == 2 else { throw PipelineError(message: "Not a git checkout: \(dir)") }
        let fm = FileManager.default
        let temp = fm.temporaryDirectory.appendingPathComponent("pullyard-index-" + UUID().uuidString)
        defer {
            try? fm.removeItem(at: temp)
            try? fm.removeItem(atPath: temp.path + ".lock")
        }
        // Starting from the real index keeps git from hashing unchanged files again.
        if fm.fileExists(atPath: info[1]) { try fm.copyItem(atPath: info[1], toPath: temp.path) }
        return try body(info[0], ["GIT_INDEX_FILE": temp.path])
    }

    @discardableResult
    private static func git(_ args: [String], _ dir: String, _ env: [String: String], _ failure: String) throws -> String {
        let r = Git.run(args, in: dir, env: env, timeout: 120)
        guard r.ok else { throw PipelineError(message: "\(failure) (git \(args[0]) failed with status \(r.status)).") }
        return r.out
    }
}
