import Foundation

/// Everything a task left on this Mac. Only what the task made itself is ever listed for deletion.
struct PipelineLeftovers: Equatable, Sendable {
    struct Simulator: Equatable, Sendable {
        let id: String
        let name: String
    }

    enum Folder: Equatable, Sendable {
        /// The task made this worktree.
        case own
        /// Another worktree. Its code stays; build output can be made again.
        case foreign
        /// The project folder itself, or somebody else works there. The code is never touched, and while
        /// somebody works there neither is the build output.
        case untouched(inUse: Bool)
        case gone
    }

    var chats: [URL] = []
    /// The plan, the reports and the agents' temporary files.
    var files: URL
    var folder: Folder = .gone
    /// Top folder of the checkout the task worked in.
    var path = ""
    /// Files whose changes exist nowhere else.
    var unsaved = 0
    /// Commits that are only on this Mac. Their branch stays.
    var unpushed = false
    var buildOutput: [URL] = []
    var simulators: [Simulator] = []
    /// Nil when measuring took too long.
    var bytes: Int64?

    /// The user has to say what happens to the code.
    var asksAboutCode: Bool { folder == .own && unsaved > 0 }

    func summary(stopping: Bool) -> String {
        let name = (path as NSString).lastPathComponent
        var gone = ["the plan and reports"]
        if !chats.isEmpty { gone.insert(chats.count == 1 ? "1 chat" : "\(chats.count) chats", at: 0) }
        if folder == .own, !asksAboutCode { gone.append("the worktree \(name) with its builds") }
        if folder != .own, !buildOutput.isEmpty { gone.append("build files in \(name)") }
        if !simulators.isEmpty { gone.append("the simulator\(simulators.count == 1 ? "" : "s") " + simulators.map(\.name).joined(separator: ", ")) }
        var lines = [(stopping ? "The agent stops. " : "") + "Deleted for good: " + gone.joined(separator: ", ") + "."]
        switch folder {
        case .own where asksAboutCode:
            lines.append("\(unsaved) changed \(unsaved == 1 ? "file is" : "files are") not committed. “Keep Code” leaves the worktree \(name) and deletes only its build files. “Delete Code Too” deletes the changes for good.")
        case .foreign: lines.append("The task didn’t create \(name), so its code stays.")
        case .untouched(let inUse): lines.append(inUse ? "\(name) stays: another task or session uses it." : "\(name) is your project folder: the code and all changes in it stay.")
        case .own, .gone: break
        }
        if folder == .own, unpushed { lines.append("Commits that were not pushed stay in their branch.") }
        if let bytes, bytes > 0 { lines.append("Up to \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)) can be freed.") }
        return lines.joined(separator: "\n\n")
    }
}

/// Finds and deletes what a task left behind. Blocking; call off the main thread.
enum PipelineCleanup {
    static let simulatorFolder = URL(fileURLWithPath: NSHomeDirectory() + "/Library/Developer/CoreSimulator/Devices")
    private static let derivedData = URL(fileURLWithPath: NSHomeDirectory() + "/Library/Developer/Xcode/DerivedData")
    /// Deleted only where git ignores them.
    private static let buildNames: Set<String> = ["build", ".build", ".dart_tool", "Pods", "node_modules", "DerivedData", ".gradle"]

    /// `others` are the folders of every other task and open session.
    static func scan(_ run: PipelineRun, files: URL, chats: [URL], others: [String], simulators: URL = simulatorFolder) -> PipelineLeftovers {
        var out = PipelineLeftovers(chats: chats, files: files)
        out.simulators = made(in: chats, since: run.createdAt, folder: simulators)
        let top = Git.run(["rev-parse", "--show-toplevel"], in: run.worktree, timeout: 10)
        if FileManager.default.fileExists(atPath: run.worktree), top.ok {
            let path = top.out.trimmingCharacters(in: .whitespacesAndNewlines)
            out.path = path
            let real = PipelineRolePolicy.real(path)
            let inUse = others.contains { let o = PipelineRolePolicy.real($0); return o == real || o.hasPrefix(real + "/") }
            if inUse { out.folder = .untouched(inUse: true) } else if !isWorktree(path) {
                out.folder = .untouched(inUse: false)
                // The user builds here too, so only what was built since the task began. Packages stay installed.
                out.buildOutput = buildOutput(in: path, names: ["build", ".build", "DerivedData"], since: run.createdAt)
            } else {
                out.folder = run.ownCopy ? .own : .foreign
                out.unsaved = Git.run(["status", "--porcelain", "--untracked-files=all"], in: path, timeout: 30).out.split(separator: "\n").count
                // Commits without a branch would be lost with the folder.
                if !Git.run(["symbolic-ref", "-q", "HEAD"], in: path, timeout: 10).ok,
                   !lines(["rev-list", "-n1", "HEAD", "--not", "--branches", "--remotes"], in: path).isEmpty { out.unsaved += 1 }
                out.unpushed = !lines(["rev-list", "-n1", "HEAD", "--not", "--remotes"], in: path).isEmpty
                if run.kind != .reviewOnly { out.buildOutput = buildOutput(in: path) }
            }
        }
        let own = out.folder == .own ? [URL(fileURLWithPath: out.path)] : []
        let outside = out.buildOutput.filter { own.isEmpty || !$0.path.hasPrefix(out.path + "/") }
        out.bytes = size(chats + [files] + own + outside + out.simulators.map { simulators.appendingPathComponent($0.id) })
        return out
    }

    /// Returns what went wrong, or nil. The chats and the task's own files go last, so a failure can be tried again.
    static func delete(_ left: PipelineLeftovers, keepCode: Bool) -> String? {
        let fm = FileManager.default
        for simulator in left.simulators {
            _ = PipelineProcess.output("/usr/bin/xcrun", ["simctl", "shutdown", simulator.id], timeout: 30)
            _ = PipelineProcess.output("/usr/bin/xcrun", ["simctl", "delete", simulator.id], timeout: 60)
            if fm.fileExists(atPath: simulatorFolder.appendingPathComponent(simulator.id).path) { return "The simulator “\(simulator.name)” could not be deleted." }
        }
        for url in left.buildOutput { try? fm.removeItem(at: url) }
        if left.folder == .own, !keepCode, let problem = removeWorktree(left) { return problem }
        for chat in left.chats {
            // Subagents and long outputs of a chat live in a folder of the same name.
            try? fm.removeItem(at: chat.deletingPathExtension())
            try? fm.removeItem(at: chat)
        }
        do { try fm.removeItem(at: left.files) } catch { return fm.fileExists(atPath: left.files.path) ? error.localizedDescription : nil }
        return nil
    }

    private static func removeWorktree(_ left: PipelineLeftovers) -> String? {
        let common = lines(["rev-parse", "--path-format=absolute", "--git-common-dir"], in: left.path).first
        guard let common else { return "The worktree \(left.path) could not be read." }
        let repo = (common as NSString).deletingLastPathComponent
        let branch = "claude/" + (left.path as NSString).lastPathComponent
        // Without --force git refuses when files changed after the user was asked.
        let force = left.asksAboutCode ? ["--force"] : []
        let removed = Git.run(["worktree", "remove"] + force + [left.path], in: repo, timeout: 300, mergeStderr: true)
        guard removed.ok else { return "The worktree was not deleted: " + removed.out.trimmingCharacters(in: .whitespacesAndNewlines) }
        // The task's own branch goes when all of its commits are on the remote too.
        let only = Git.run(["rev-list", "-n1", branch, "--not", "--remotes"], in: repo, timeout: 10)
        if only.ok, only.out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { _ = Git.run(["branch", "-D", branch], in: repo, timeout: 10) }
        return nil
    }

    private static func lines(_ args: [String], in folder: String) -> [String] {
        let r = Git.run(args, in: folder, timeout: 15)
        return r.ok ? r.out.split(separator: "\n").map(String.init) : []
    }

    /// A linked worktree in PullYard's own folder, never the project itself.
    private static func isWorktree(_ path: String) -> Bool {
        let dirs = lines(["rev-parse", "--path-format=absolute", "--git-dir", "--git-common-dir"], in: path)
        return path.contains("/.claude/worktrees/") && dirs.count == 2 && dirs[0] != dirs[1]
    }

    private static func buildOutput(in path: String, names: Set<String> = buildNames, since: Date? = nil) -> [URL] {
        func recent(_ url: URL) -> Bool {
            guard let since else { return true }
            let inside = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            return ([url] + inside).contains { ((try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) >= since }
        }
        let ignored = Git.run(["ls-files", "--others", "--ignored", "--exclude-standard", "--directory", "-z"], in: path, timeout: 30)
        var out = !ignored.ok ? [] : ignored.out.split(separator: "\0").filter { $0.hasSuffix("/") && names.contains(($0 as NSString).lastPathComponent) }
            .map { URL(fileURLWithPath: path).appendingPathComponent(String($0)) }.filter(recent)
        let real = PipelineRolePolicy.real(path)
        for folder in (try? FileManager.default.contentsOfDirectory(at: derivedData, includingPropertiesForKeys: nil)) ?? [] {
            guard let info = NSDictionary(contentsOf: folder.appendingPathComponent("info.plist")), let project = info["WorkspacePath"] as? String,
                  PipelineRolePolicy.real(project).hasPrefix(real + "/"), since == nil || recent(folder) else { continue }
            if !real.contains("/.claude/worktrees/"), project.contains("/.claude/worktrees/") { continue }
            out.append(folder)
        }
        return out
    }

    private static func size(_ urls: [URL]) -> Int64? {
        let paths = urls.map(\.path).filter { FileManager.default.fileExists(atPath: $0) }
        guard !paths.isEmpty else { return 0 }
        let rows = PipelineProcess.output("/usr/bin/du", ["-sk"] + paths, timeout: 5).split(separator: "\n")
        guard rows.count == paths.count else { return nil }
        return rows.compactMap { $0.split(separator: "\t").first.flatMap { Int64($0.trimmingCharacters(in: .whitespaces)) } }.reduce(0, +) * 1024
    }

    // MARK: Simulators

    private struct Command {
        var from: Date
        var to: Date?
        var text: String
    }

    /// Simulators the task's agents made: created while one of their commands ran, and named by that command.
    /// A simulator they only used, or one that was made elsewhere meanwhile, doesn't match.
    static func made(in chats: [URL], since start: Date, folder: URL) -> [PipelineLeftovers.Simulator] {
        let fm = FileManager.default
        let young = ((try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.creationDateKey])) ?? []).compactMap { url -> (PipelineLeftovers.Simulator, Date)? in
            guard UUID(uuidString: url.lastPathComponent) != nil, let date = try? url.resourceValues(forKeys: [.creationDateKey]).creationDate, date >= start,
                  let name = NSDictionary(contentsOf: url.appendingPathComponent("device.plist"))?["name"] as? String, !name.isEmpty else { return nil }
            return (.init(id: url.lastPathComponent, name: name), date)
        }
        guard !young.isEmpty else { return [] }
        let commands = chats.flatMap { chat -> [Command] in
            let helpers = (try? fm.contentsOfDirectory(at: chat.deletingPathExtension().appendingPathComponent("subagents"), includingPropertiesForKeys: nil)) ?? []
            return ([chat] + helpers.filter { $0.pathExtension == "jsonl" }).flatMap(self.commands)
        }
        return young.filter { simulator, date in
            commands.contains { c in
                date >= c.from.addingTimeInterval(-2) && date <= (c.to ?? c.from.addingTimeInterval(600)).addingTimeInterval(2)
                    && (c.text.localizedCaseInsensitiveContains(simulator.id) || c.text.contains(simulator.name))
            }
        }.map(\.0)
    }

    private static func commands(in file: URL) -> [Command] {
        guard let data = try? Data(contentsOf: file, options: .mappedIfSafe) else { return [] }
        let dates = ISO8601DateFormatter()
        dates.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var out: [String: Command] = [:]
        for line in data.split(separator: UInt8(ascii: "\n")) {
            guard let row = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any], let date = (row["timestamp"] as? String).flatMap(dates.date),
                  let parts = (row["message"] as? [String: Any])?["content"] as? [[String: Any]] else { continue }
            for part in parts {
                if part["type"] as? String == "tool_use", part["name"] as? String == "Bash", let id = part["id"] as? String,
                   let text = (part["input"] as? [String: Any])?["command"] as? String {
                    // A forked chat repeats the rows of the first one.
                    if out[id] == nil { out[id] = Command(from: date, text: text) }
                } else if part["type"] as? String == "tool_result", let id = part["tool_use_id"] as? String, out[id] != nil, out[id]?.to == nil {
                    out[id]?.to = date
                    out[id]?.text += "\n" + ((part["content"] as? String) ?? (part["content"] as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined(separator: "\n") ?? "")
                }
            }
        }
        return Array(out.values)
    }
}
