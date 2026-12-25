import Foundation
import StackNotesKit

/// What a pipeline puts on a chat's `claude` process. See `ChatSession.launchPolicy`.
struct ChatLaunchPolicy: Equatable {
    var permissionMode: String
    var args: [String]
    var env: [String: String]
    /// Shown in the composer in place of the mode menu.
    var rights = "Fixed rights"
    /// Nobody is there to answer: whatever would ask is refused with a reason, so the agent goes on.
    var unattended = false

    static func refusal(_ tool: String) -> String {
        tool == "AskUserQuestion"
            ? "The user is away and can’t answer. Take the most sensible option yourself, go on, and name the decision in your report."
            : "This needs the user’s permission, and the user is away. Do it another way or go on without it, and say so in your report if it matters."
    }
}

enum PipelineAgentRole: String, CaseIterable {
    case plan, build, test, review

    /// Built-in Claude Code tools the role starts with. Everything else doesn't exist for it.
    var tools: [String] {
        let read = ["Read", "Grep", "Glob", "TodoWrite", "AskUserQuestion"]
        let shell = ["Bash", "BashOutput", "KillShell", "TaskOutput", "TaskStop"]
        switch self {
        case .plan: return read + ["WebFetch", "WebSearch"]
        case .review: return read
        case .test: return read + shell
        case .build: return read + shell + ["Edit", "MultiEdit", "Write", "NotebookEdit"]
        }
    }

    var editsCode: Bool { self == .build }
    /// The step and what its agent may do, in a few words.
    var rights: String {
        switch self {
        case .plan: return "Plan · read only"
        case .build: return "Build · edits code"
        case .test: return "Test · no edits"
        case .review: return "Review · read only"
        }
    }
    var runsCommands: Bool { self == .build || self == .test }
    var verdicts: [String] { PipelineHelper.verdicts[rawValue] ?? [] }
}

/// Where a stage may work. `scratch` is the run's own folder for temporary files.
struct PipelineStagePlace: Equatable {
    let worktree: String
    let scratch: String
    /// A Test step comes after this one, so the Builder has no reason to run the app itself.
    var testerFollows = false
}

enum PipelineToolDecision: Equatable {
    /// Runs without asking anyone.
    case allow
    /// PullYard has no objection; Claude Code's permission mode decides.
    case pass
    case deny(String)

    var isDenied: Bool { if case .deny = self { return true } else { return false } }
}

enum PipelineRolePolicy {
    /// The first Claude Code that can block a tool call when the hook itself fails.
    static let minimumCLI = [2, 1, 295]

    static func supports(cli version: String) -> Bool {
        let numbers = (version.split(separator: " ").first ?? "").split(separator: ".").compactMap { Int($0) }
        guard numbers.count == 3 else { return false }
        return !numbers.lexicographicallyPrecedes(minimumCLI)
    }

    // MARK: Launch

    /// Builds the policy for one stage. `guardFolder` holds the git hook and the empty CLI configs.
    static func launch(role: PipelineAgentRole, token: String, place: PipelineStagePlace, guardFolder: URL, helper: String, socket: String = AgentSocket.path, unattended: Bool = false) throws -> ChatLaunchPolicy {
        let env = try PipelineGitGuard.environment(worktree: place.worktree, folder: guardFolder)
        try FileManager.default.createDirectory(atPath: place.scratch, withIntermediateDirectories: true)
        let server: [String: Any] = [
            "type": "stdio", "command": helper,
            "args": [PipelineHelper.stageFlag, token, "--role", role.rawValue, "--socket", socket],
        ]
        let hook: [String: Any] = [
            "type": "command",
            "command": [helper, PipelineHelper.hookFlag, token, "--socket", socket].map(ClaudeLauncher.shellQuote).joined(separator: " "),
            "timeout": 30,
            "onFailure": "block",
        ]
        let settings: [String: Any] = [
            // A project file must not be able to switch the hook off.
            "disableAllHooks": false,
            "hooks": ["PreToolUse": [["matcher": "*", "hooks": [hook]]]],
        ]
        var args = ["--tools", role.tools.joined(separator: ","),
                    "--strict-mcp-config", "--mcp-config", try json(["mcpServers": [StackNotesMCP.serverName: server]]),
                    "--settings", try json(settings)]
        if role.runsCommands { args += ["--add-dir", place.scratch] }
        return ChatLaunchPolicy(permissionMode: role.runsCommands || unattended ? "auto" : "default", args: args, env: env, rights: role.rights, unattended: unattended)
    }

    private static func json(_ value: [String: Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self)
    }

    // MARK: Decision

    static func decide(_ role: PipelineAgentRole, tool: String, input: [String: Any], cwd: String?, place: PipelineStagePlace) -> PipelineToolDecision {
        if tool.hasPrefix("mcp__") {
            let own = "mcp__\(StackNotesMCP.serverName)__"
            return tool.hasPrefix(own) ? .allow : .deny("Only PullYard’s own tools are available in this stage.")
        }
        // Loads the schema of a tool the role already has; it can't add one.
        if tool == "ToolSearch" { return .pass }
        guard role.tools.contains(tool) else {
            return .deny(role.editsCode ? "\(tool) is not available in this stage." : "\(tool) is not available: this stage does not change code. Put what you found in your report.")
        }
        switch tool {
        case "Edit", "MultiEdit", "Write", "NotebookEdit":
            guard let path = (input["file_path"] as? String) ?? (input["notebook_path"] as? String), !path.isEmpty else {
                return .deny("\(tool) without a file path.")
            }
            return decideWrite(path, cwd: cwd, place: place)
        case "Bash":
            guard let command = input["command"] as? String else { return .deny("Bash without a command.") }
            if let reason = PipelineShellRules.problem(in: command, role: role) { return .deny(reason) }
            if role == .build, place.testerFollows, PipelineAppDriving.drives(command) { return .deny(PipelineAppDriving.builderReason) }
            if let check = PipelineFullCheck.find(in: place.worktree), let reason = check.problem(in: command, cwd: cwd, root: place.worktree) { return .deny(reason) }
            return .pass
        case "Read", "Grep", "Glob":
            return PipelinePackageCaches.covers(tool: tool, input: input, cwd: cwd, place: place) ? .allow : .pass
        default:
            return .pass
        }
    }

    private static func decideWrite(_ path: String, cwd: String?, place: PipelineStagePlace) -> PipelineToolDecision {
        let target = real(ActiveWorktree.absolute(path, base: cwd ?? place.worktree))
        let root = real(place.worktree)
        if inside(target, real(place.scratch)) { return .pass }
        guard inside(target, root) else { return .deny("You can only change files inside \(place.worktree).") }
        let parts = target.dropFirst(root.count).lowercased().split(separator: "/").map(String.init)
        if parts.contains(".git") { return .deny("Git’s own files can’t be changed.") }
        if parts.contains(".claude"), let last = parts.last, last.hasPrefix("settings") { return .deny("Claude settings can’t be changed from a pipeline.") }
        return .pass
    }

    static func inside(_ path: String, _ folder: String) -> Bool { path == folder || path.hasPrefix(folder + "/") }

    /// Resolves symlinks also when the last components don't exist yet, so a link inside the
    /// worktree can't lead a new file out of it.
    static func real(_ path: String) -> String {
        var base = (path as NSString).standardizingPath
        var tail: [String] = []
        while base != "/", !base.isEmpty {
            if let resolved = realpath(base, nil) {
                defer { free(resolved) }
                return ([String(cString: resolved)] + tail.reversed()).joined(separator: "/")
            }
            // A dangling link would be followed on write.
            if let link = try? FileManager.default.destinationOfSymbolicLink(atPath: base) {
                let parent = (base as NSString).deletingLastPathComponent
                let next = link.hasPrefix("/") ? link : parent + "/" + link
                guard tail.count < 200 else { return "/" }
                return real(([next] + tail.reversed()).joined(separator: "/"))
            }
            tail.append((base as NSString).lastPathComponent)
            base = (base as NSString).deletingLastPathComponent
        }
        return "/" + tail.reversed().joined(separator: "/")
    }
}

/// Text checks on Bash commands. They catch what an agent normally types; `PipelineGitGuard`
/// stops commits and pushes this misses, and the engine compares the code after every stage.
enum PipelineShellRules {
    private static let readOnlyGit: Set<String> = [
        "status", "diff", "log", "show", "blame", "grep", "ls-files", "ls-tree", "rev-parse", "rev-list", "cat-file", "describe",
        "merge-base", "shortlog", "name-rev", "for-each-ref", "show-ref", "check-ignore", "diff-tree", "diff-index", "diff-files",
        "version", "--version", "help", "--help", "var", "count-objects",
    ]
    /// Changes files or the index, never history. Builder only.
    private static let fileGit: Set<String> = ["apply", "restore", "add", "rm", "mv"]
    /// Refused wherever the words appear, also inside `bash -c "…"` or after `xargs`.
    private static let historyGit: Set<String> = [
        "commit", "push", "merge", "rebase", "cherry-pick", "revert", "am", "reset", "switch", "update-ref", "symbolic-ref",
        "commit-tree", "send-pack", "pull", "filter-branch", "fast-import",
    ]
    private static let wrappers: Set<String> = ["sudo", "env", "time", "nice", "nohup", "command", "builtin", "exec", "xargs", "then", "do", "else", "if", "while", "!", "timeout", "caffeinate", "bash", "sh", "zsh", "-c", "-lc"]
    private static let forges: Set<String> = ["gh", "glab", "hub"]

    static func problem(in command: String, role: PipelineAgentRole) -> String? {
        let lower = command.lowercased()
        for word in ["core.hookspath", "git_config", "pushinsteadof", "git_dir=", "unset git", "env -i", "env -u"] where lower.contains(word) {
            return "Git’s protection can’t be changed from a pipeline."
        }
        if lower.contains(StackNotesMCP.helperName) || lower.contains("agent.sock") || lower.contains("pullyard_") {
            return "PullYard’s own channel can only be used through its tools."
        }
        // Two readings: quotes as word breaks (`bash -c "git commit"`) and quotes dropped (`g"i"t commit`).
        let plain = command.replacingOccurrences(of: "\\\n", with: " ")
        let broken = String(plain.map { "\"'\\".contains($0) ? " " : $0 })
        let joined = String(plain.filter { !"\"'\\".contains($0) })
        for text in [broken, joined] {
            for segment in text.split(whereSeparator: { ";&|(){}`\n$<>".contains($0) }) {
                if let reason = check(segment.split(whereSeparator: \.isWhitespace).map(String.init), role: role) { return reason }
            }
        }
        return nil
    }

    private static func check(_ words: [String], role: PipelineAgentRole) -> String? {
        var start = 0
        while start < words.count, wrappers.contains(name(words[start])) || words[start].range(of: #"^[A-Za-z_][A-Za-z0-9_]*="#, options: .regularExpression) != nil { start += 1 }
        for (i, word) in words.enumerated() {
            let command = name(word)
            let leads = i == start
            if leads, command == "claude" { return "Starting other agents is not allowed in a pipeline." }
            if forges.contains(command), leads || forgeWords.contains(words.dropFirst(i + 1).first ?? "") {
                return "\(command) is not available: pull requests and everything else on the server is left to the user."
            }
            guard command == "git" else { continue }
            let rest = subcommand(Array(words.dropFirst(i + 1)))
            guard let sub = rest.first else { continue }
            if historyGit.contains(sub) { return "git \(sub) is not allowed. The user commits and pushes; leave your work as uncommitted changes." }
            if leads, let reason = checkGit(sub, Array(rest.dropFirst()), role: role) { return reason }
        }
        return nil
    }

    private static let forgeWords: Set<String> = ["pr", "mr", "api", "repo", "release", "issue", "auth", "workflow", "run", "gist", "ci", "secret"]

    private static func checkGit(_ sub: String, _ args: [String], role: PipelineAgentRole) -> String? {
        if readOnlyGit.contains(sub) { return nil }
        if fileGit.contains(sub) { return role.editsCode ? nil : "git \(sub) changes files, and this stage does not change code." }
        switch sub {
        case "checkout":
            if role.editsCode, args.contains("--") { return nil }
            return "git checkout is only allowed by Builder, to restore files: git checkout -- <file>."
        case "branch":
            let listing: Set<String> = ["--show-current", "--list", "-l", "-a", "--all", "-r", "--remotes", "-v", "-vv"]
            if args.allSatisfy({ listing.contains($0) }) { return nil }
        case "remote": if args.isEmpty || ["-v", "show", "get-url"].contains(args[0]) { return nil }
        case "config": if let first = args.first, ["--get", "--get-all", "--list", "-l", "get", "list"].contains(first) { return nil }
        case "stash", "worktree": if let first = args.first, ["list", "show"].contains(first) { return nil }
        case "submodule": if args.isEmpty || args[0] == "status" { return nil }
        default: break
        }
        return "git \(sub) is not allowed in a pipeline. Use git only to read; the user handles branches, commits and pushes."
    }

    /// Drops git's own options (`-C dir`, `-c key=value`, `--no-pager`, …).
    private static func subcommand(_ words: [String]) -> [String] {
        let takesValue: Set<String> = ["-C", "-c", "--git-dir", "--work-tree", "--namespace", "--exec-path", "--config-env"]
        var i = 0
        while i < words.count, words[i].hasPrefix("-"), words[i] != "--version", words[i] != "--help" { i += takesValue.contains(words[i]) ? 2 : 1 }
        return Array(words.dropFirst(i))
    }

    private static func name(_ word: String) -> String { word.split(separator: "/").last.map(String.init) ?? word }
}
