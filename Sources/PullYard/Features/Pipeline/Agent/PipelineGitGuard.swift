import Foundation

/// Stops commits, branch changes and pushes in the run's repository through the environment of the
/// agent's process, so it also holds for scripts and for `git commit --no-verify`. Other
/// repositories (packages a build clones) keep working.
enum PipelineGitGuard {
    static let repositoryKey = "PULLYARD_GUARDED_GIT"
    static let refusal = "PullYard: the pipeline does not commit or change branches. Leave your work uncommitted."

    private static let script = """
    #!/bin/sh
    # Written by PullYard. Refuses every ref change in the repository a pipeline works on.
    [ "$1" = prepared ] || exit 0
    if [ -n "$\(repositoryKey)" ]; then
        here=$(git rev-parse --git-common-dir 2>/dev/null) && here=$(cd "$here" 2>/dev/null && pwd -P)
        [ -n "$here" ] && [ "$here" != "$\(repositoryKey)" ] && exit 0
    fi
    echo "\(refusal)" >&2
    exit 1

    """

    static func environment(worktree: String, folder: URL) throws -> [String: String] {
        let common = Git.run(["rev-parse", "--path-format=absolute", "--git-common-dir"], in: worktree, timeout: 10)
        let path = common.out.trimmingCharacters(in: .whitespacesAndNewlines)
        guard common.ok, !path.isEmpty else { throw GitError(message: "\(worktree) is not a git repository") }

        let fm = FileManager.default
        let hooks = folder.appendingPathComponent("hooks", isDirectory: true)
        let empty = folder.appendingPathComponent("empty", isDirectory: true)
        try fm.createDirectory(at: hooks, withIntermediateDirectories: true)
        try fm.createDirectory(at: empty, withIntermediateDirectories: true)
        let hook = hooks.appendingPathComponent("reference-transaction")
        try Data(script.utf8).write(to: hook, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook.path)

        var config = [("core.hooksPath", hooks.path)]
        config += ["https://", "http://", "ssh://", "git://", "git@", "file://", "/"].map { ("url.pullyard-blocked://.pushInsteadOf", $0) }
        var env = [
            repositoryKey: PipelineRolePolicy.real(path),
            "GIT_CONFIG_COUNT": String(config.count),
            "GIT_TERMINAL_PROMPT": "0",
            "GH_CONFIG_DIR": empty.path, "GLAB_CONFIG_DIR": empty.path,
        ]
        for (i, entry) in config.enumerated() {
            env["GIT_CONFIG_KEY_\(i)"] = entry.0
            env["GIT_CONFIG_VALUE_\(i)"] = entry.1
        }
        for key in ["GH_TOKEN", "GITHUB_TOKEN", "GH_ENTERPRISE_TOKEN", "GITHUB_ENTERPRISE_TOKEN", "GITLAB_TOKEN", "GLAB_TOKEN"] { env[key] = "" }
        return env
    }
}
