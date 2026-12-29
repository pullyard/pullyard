import Foundation

/// Everything a task or a session left on this Mac.
struct PipelineLeftovers: Equatable, Sendable {
    struct Simulator: Equatable, Sendable {
        let id: String
        let name: String
    }

    struct Worktree: Equatable, Sendable {
        let path: String
        /// Files whose changes exist nowhere else.
        var unsaved = 0
        /// Commits that are only on this Mac. Their branch stays.
        var unpushed = false
        var buildOutput: [URL] = []
        /// Chats of others that ran here. They stay, but can't go on without their folder.
        var otherChats = 0
        var ignored: [String] = []
        var strayCommits: [String] = []
        var kept: String?
        var name: String { (path as NSString).lastPathComponent }
    }

    var chats: [URL] = []
    /// The plan, the reports and the agents' temporary files. A session has none.
    var files: URL?
    var worktrees: [Worktree] = []
    /// Worktrees another task or open session works in. Not touched.
    var busy: [String] = []
    /// The project folder, when agents worked there. Its code is never touched.
    var project: String?
    var projectBusy = false
    /// Builds made in the project folder while the agents worked.
    var projectBuilds: [URL] = []
    var simulators: [Simulator] = []
    /// Nil when measuring took too long.
    var bytes: Int64?

    var unsaved: [Worktree] { worktrees.filter { $0.unsaved > 0 && $0.kept == nil } }
    /// The user has to say what happens to the code.
    var asksAboutCode: Bool { !unsaved.isEmpty }

    func summary(stopping: Bool) -> String {
        func name(_ path: String) -> String { (path as NSString).lastPathComponent }
        var gone: [String] = []
        if !chats.isEmpty { gone.append(chats.count == 1 ? "1 chat" : "\(chats.count) chats") }
        if files != nil { gone.append("the plan and reports") }
        gone += worktrees.filter { $0.unsaved == 0 && $0.kept == nil }.map { "the worktree \($0.name) with its builds" }
        if let project, !projectBuilds.isEmpty { gone.append("build files in \(name(project))") }
        if !simulators.isEmpty { gone.append("the simulator\(simulators.count == 1 ? "" : "s") " + simulators.map(\.name).joined(separator: ", ")) }
        var lines = [(stopping ? "The agent stops. " : "") + "Deleted for good: " + gone.joined(separator: ", ") + "."]
        for w in unsaved {
            lines.append("The worktree \(w.name) has \(w.unsaved) changed \(w.unsaved == 1 ? "file" : "files") that \(w.unsaved == 1 ? "is" : "are") not committed. “Keep Code” leaves it and deletes only its build files. “Delete Code Too” deletes the changes for good.")
        }
        for w in worktrees {
            if let reason = w.kept { lines.append("The worktree \(w.name) stays. \(reason)"); continue }
            if !w.ignored.isEmpty { lines.append("Ignored files are deleted together with the worktree \(w.name): \(WorktreeIgnoredFiles.names(w.ignored)).") }
            if !w.strayCommits.isEmpty {
                let n = w.strayCommits.count
                lines.append("\(n) \(n == 1 ? "commit" : "commits") of the worktree \(w.name) \(n == 1 ? "is" : "are") on no branch and saved as \(w.strayCommits.map { "pullyard/saved-" + $0.prefix(7) }.joined(separator: ", ")).")
            }
        }
        let others = worktrees.filter { $0.kept == nil }.map(\.otherChats).reduce(0, +)
        if others > 0 { lines.append("\(others) other \(others == 1 ? "chat" : "chats") ran in the same worktree. Without the folder \(others == 1 ? "it" : "they") can be read but not continued.") }
        if worktrees.contains(where: { $0.unpushed && $0.kept == nil }) { lines.append("Commits that were not pushed stay in their branch.") }
        for path in busy { lines.append("The worktree \(name(path)) stays: another task or open session uses it.") }
        if let project {
            lines.append("\(name(project)) is your project folder: the code and all changes in it stay." + (projectBusy ? " Its builds stay too, because another task or open session uses them." : ""))
        }
        if let bytes, bytes > 0 { lines.append("Up to \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)) can be freed.") }
        return lines.joined(separator: "\n\n")
    }
}

/// Finds and deletes what a task or a session left behind. Blocking; call off the main thread.
enum PipelineCleanup {
    static let simulatorFolder = URL(fileURLWithPath: NSHomeDirectory() + "/Library/Developer/CoreSimulator/Devices")
    private static let derivedData = URL(fileURLWithPath: NSHomeDirectory() + "/Library/Developer/Xcode/DerivedData")
    /// Deleted only where git ignores them.
    private static let buildNames: Set<String> = ["build", ".build", ".dart_tool", "Pods", "node_modules", "DerivedData", ".gradle"]
    private static let trash = "pullyard-trash-"

    /// Who else works on this Mac.
    struct Others: Sendable {
        /// Folders of every other task and open session.
        var folders: [String] = []
        /// Chats of every other open session: a chat can move into a worktree after it started.
        var openChats: [URL] = []
        /// Folders of every other known chat.
        var chatFolders: [String] = []
    }

    static func scan(_ run: PipelineRun, files: URL, chats: [URL], others: Others, simulators: URL = simulatorFolder) -> PipelineLeftovers {
        scan(folder: run.worktree, since: run.createdAt, builds: run.kind != .reviewOnly, files: files, chats: chats, others: others, simulators: simulators)
    }

    /// When the first message of a chat was written.
    static func began(_ chat: URL) -> Date? {
        guard let handle = try? FileHandle(forReadingFrom: chat) else { return nil }
        defer { try? handle.close() }
        let head = String(decoding: (try? handle.read(upToCount: 1 << 20)) ?? Data(), as: UTF8.self)
        guard let stamp = head.firstMatch(of: #/"timestamp":"([^"]+)"/#) else { return nil }
        return timestamps.date(from: String(stamp.1))
    }

    private static var timestamps: ISO8601DateFormatter {
        let dates = ISO8601DateFormatter()
        dates.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return dates
    }

    /// `shown` is the worktree the chat's header names, when the chat is open.
    static func scan(folder: String, shown: String? = nil, since: Date, until: Date = .distantFuture, builds: Bool = true, files: URL?, chats: [URL], others: Others, simulators: URL = simulatorFolder) -> PipelineLeftovers {
        var out = PipelineLeftovers(chats: chats, files: files)
        let history = chats.map(read)
        let commands = history.flatMap(\.commands)
        out.simulators = made(by: commands, since: since, folder: simulators)
        // The folder may be gone while the project is still there.
        let start = FileManager.default.fileExists(atPath: folder) ? folder : ProjectRoot.of(folder)
        let all = worktrees(of: start)
        if let main = all.first {
            func root(_ path: String) -> String? { self.root(of: path, in: all) }
            let worked = workplaces(folder: folder, shown: shown, history: history, in: all), created = created(by: history, in: all)
            // One made for another chat, which works there, belongs to that chat.
            let used = worked.union(created.filter { path in !others.chatFolders.contains { root($0) == path } })
            let open = Set(others.folders.compactMap(root) + others.openChats.flatMap { chat in let h = read(chat); return Array(h.folders.keys) + h.edited }.compactMap(root))
            for path in used.sorted() {
                if path == main {
                    out.project = path
                    out.projectBusy = open.contains(path)
                    // The user builds here too, so only what was built while the agents worked. Packages stay installed.
                    if builds, !out.projectBusy { out.projectBuilds = buildOutput(in: path, names: ["build", ".build", "DerivedData"], from: since, to: until) }
                } else if open.contains(path) { out.busy.append(path) } else if path.contains("/.claude/worktrees/") || created.contains(path) {
                    // One the user made by hand somewhere else stays.
                    var tree = look(at: path)
                    if tree.kept == nil { tree.buildOutput = buildOutput(in: path) }
                    tree.otherChats = others.chatFolders.filter { root($0) == path }.count
                    out.worktrees.append(tree)
                }
            }
        }
        let trees = out.worktrees.filter { $0.kept == nil }.map(\.path)
        let outside = (out.projectBuilds + out.worktrees.flatMap(\.buildOutput)).filter { url in !trees.contains { url.path.hasPrefix($0 + "/") } }
        out.bytes = size(chats + [files].compactMap { $0 } + trees.map { URL(fileURLWithPath: $0) } + outside + out.simulators.map { simulators.appendingPathComponent($0.id) })
        return out
    }

    private static func root(of path: String, in all: [String]) -> String? {
        let real = PipelineRolePolicy.real(path)
        return all.filter { real == $0 || real.hasPrefix($0 + "/") }.max { $0.count < $1.count }
    }

    static func born(_ path: String) -> Date? { try? URL(fileURLWithPath: path).resourceValues(forKeys: [.creationDateKey]).creationDate }

    /// The checkouts agents worked in, out of `all` of the project. The main one can be among them.
    static func workplaces(folder: String, shown: String?, history: [History], in all: [String]) -> Set<String> {
        var used = Set([folder, shown].compactMap { $0 }.filter(FileManager.default.fileExists).compactMap { root(of: $0, in: all) })
        for chat in history {
            // A chat that only looked into somebody's worktree didn't work there. Changing files does count,
            // and so does the folder it spent most of its time in.
            used.formUnion(chat.edited.compactMap { root(of: $0, in: all) })
            var time: [String: Int] = [:]
            for (cwd, n) in chat.folders { if let r = root(of: cwd, in: all) { time[r, default: 0] += n } }
            if let most = time.max(by: { $0.value < $1.value })?.key { used.insert(most) }
        }
        return used
    }

    /// The worktrees agents made, whether or not they worked there.
    private static func created(by history: [History], in all: [String]) -> Set<String> {
        Set(all.dropFirst().filter { path in
            guard let date = born(path) else { return false }
            return history.contains { $0.commands.contains { $0.makesWorktree && $0.ran(at: date) && $0.text.contains((path as NSString).lastPathComponent) } }
        })
    }

    /// `force`: the user agreed to lose what isn't committed. Returns what went wrong, or nil.
    /// The chats and the task's own files go last, so a failure can be tried again.
    static func delete(_ left: PipelineLeftovers, keepCode: Bool, force: Bool = false, asked: PipelineLeftovers? = nil) -> String? {
        let fm = FileManager.default
        for simulator in left.simulators {
            _ = PipelineProcess.output("/usr/bin/xcrun", ["simctl", "shutdown", simulator.id], timeout: 30)
            _ = PipelineProcess.output("/usr/bin/xcrun", ["simctl", "delete", simulator.id], timeout: 60)
            if fm.fileExists(atPath: simulatorFolder.appendingPathComponent(simulator.id).path) { return "The simulator “\(simulator.name)” could not be deleted." }
        }
        for tree in left.worktrees where tree.kept == nil {
            let named = asked.map { $0.worktrees.first { $0.path == tree.path }?.ignored ?? [] } ?? tree.ignored
            if tree.unsaved == 0 || !keepCode, let problem = removeWorktree(tree.path, force: force, losing: named) { return problem }
            for url in tree.buildOutput { try? fm.removeItem(at: url) }
        }
        for url in left.projectBuilds { try? fm.removeItem(at: url) }
        for chat in left.chats {
            // Subagents and long outputs of a chat live in a folder of the same name.
            try? fm.removeItem(at: chat.deletingPathExtension())
            try? fm.removeItem(at: chat)
        }
        guard let files = left.files else { return nil }
        do { try fm.removeItem(at: files) } catch { return fm.fileExists(atPath: files.path) ? error.localizedDescription : nil }
        return nil
    }

    /// Moves the folder out of sight in one go, so nobody ever sees or works in a half-deleted one, then deletes it.
    private static func removeWorktree(_ path: String, force: Bool, losing named: [String]) -> String? {
        removal.lock()
        defer { removal.unlock() }
        let fm = FileManager.default
        guard let common = lines(["rev-parse", "--path-format=absolute", "--git-common-dir"], in: path).first else { return "The worktree \(path) could not be read." }
        do {
            var state = try WorktreeSafety.inspect(path)
            if let blocked = state.blocked { return "The worktree was not deleted. " + blocked }
            if !state.savedBranches.isEmpty {
                for saved in state.savedBranches { try WorktreeSafety.keep(saved.commit, as: saved.branch, in: common) }
                state = try WorktreeSafety.inspect(path)
                if let blocked = state.blocked { return "The worktree was not deleted. " + blocked }
            }
            guard force || state.unsaved == 0, Set(state.ignored).isSubset(of: named) else {
                return "The worktree was not deleted: files in \(path) changed in the meantime."
            }
        } catch { return "The worktree was not deleted: " + error.localizedDescription }
        let hidden = common + "/" + trash + UUID().uuidString
        do { try fm.moveItem(atPath: path, toPath: hidden) } catch { return "The worktree was not deleted: " + error.localizedDescription }
        let removed = Git.run(["--git-dir=" + common, "worktree", "remove", "--force", path], in: common, timeout: 30, mergeStderr: true)
        guard removed.ok else {
            try? fm.moveItem(atPath: hidden, toPath: path)
            return "The worktree was not deleted: " + removed.out.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // Its own branch goes when all of its commits are on the remote too.
        let branch = "claude/" + (path as NSString).lastPathComponent
        let only = Git.run(["rev-list", "-n1", branch, "--not", "--remotes"], in: common, timeout: 10)
        if only.ok, only.out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { _ = Git.run(["branch", "-D", branch], in: common, timeout: 10) }
        // Also what an earlier archive didn't finish because the app quit.
        for name in (try? fm.contentsOfDirectory(atPath: common)) ?? [] where name.hasPrefix(trash) { try? fm.removeItem(atPath: common + "/" + name) }
        return nil
    }

    private static let removal = NSLock()

    static func look(at path: String) -> PipelineLeftovers.Worktree {
        var tree = PipelineLeftovers.Worktree(path: path)
        do {
            let state = try WorktreeSafety.inspect(path)
            tree.unsaved = state.unsaved
            tree.ignored = state.ignored
            tree.strayCommits = state.strayCommits
            tree.kept = state.blocked
            tree.unpushed = try !PRWorktrees.git(["rev-list", "-n1", "HEAD", "--not", "--remotes"], in: path).isEmpty
        } catch {
            tree.unpushed = true
            tree.kept = "It couldn’t be checked: \(error.localizedDescription)"
        }
        return tree
    }

    /// Every checkout of the project, the main one first.
    static func worktrees(of folder: String) -> [String] {
        lines(["worktree", "list", "--porcelain"], in: folder).filter { $0.hasPrefix("worktree ") }.map { PipelineRolePolicy.real(String($0.dropFirst(9))) }
    }

    private static func lines(_ args: [String], in folder: String) -> [String] {
        let r = Git.run(args, in: folder, timeout: 15)
        return r.ok ? r.out.split(separator: "\n").map(String.init) : []
    }

    private static func buildOutput(in path: String, names: Set<String> = buildNames, from: Date = .distantPast, to: Date = .distantFuture) -> [URL] {
        func recent(_ url: URL) -> Bool {
            guard from > .distantPast else { return true }
            let inside = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            return ([url] + inside).contains { (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate).map { $0 >= from && $0 <= to } ?? false }
        }
        // "build" is a common name. Without one of these next to it, it may hold something that can't be made again.
        func made(_ url: URL) -> Bool {
            url.lastPathComponent != "build" || ["pubspec.yaml", "build.gradle", "build.gradle.kts", "Podfile", "package.json"].contains {
                FileManager.default.fileExists(atPath: url.deletingLastPathComponent().appendingPathComponent($0).path)
            }
        }
        let ignored = Git.run(["ls-files", "--others", "--ignored", "--exclude-standard", "--directory", "-z"], in: path, timeout: 30)
        var out = !ignored.ok ? [] : ignored.out.split(separator: "\0").filter { $0.hasSuffix("/") && names.contains(($0 as NSString).lastPathComponent) }
            .map { URL(fileURLWithPath: path).appendingPathComponent(String($0)) }.filter { made($0) && recent($0) }
        let real = PipelineRolePolicy.real(path)
        for folder in (try? FileManager.default.contentsOfDirectory(at: derivedData, includingPropertiesForKeys: nil)) ?? [] {
            guard let info = NSDictionary(contentsOf: folder.appendingPathComponent("info.plist")), let project = info["WorkspacePath"] as? String,
                  PipelineRolePolicy.real(project).hasPrefix(real + "/"), recent(folder) else { continue }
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

    // MARK: What the agents did

    struct Command {
        var from: Date
        var to: Date?
        var text: String
        var tool: String

        func ran(at date: Date) -> Bool { date >= from.addingTimeInterval(-2) && date <= (to ?? from.addingTimeInterval(600)).addingTimeInterval(2) }
        var makesWorktree: Bool { tool == "EnterWorktree" || text.contains("worktree add") }
    }

    struct History {
        /// How many messages were written in each folder.
        var folders: [String: Int] = [:]
        /// Files changed with an editing tool.
        var edited: Set<String> = []
        var commands: [Command] = []
    }

    /// Simulators the agents made: created while one of their commands ran, and named by that command.
    /// A simulator they only used, or one that was made elsewhere meanwhile, doesn't match.
    static func made(by commands: [Command], since start: Date, folder: URL) -> [PipelineLeftovers.Simulator] {
        ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.creationDateKey])) ?? []).compactMap { url in
            let id = url.lastPathComponent
            guard UUID(uuidString: id) != nil, let date = try? url.resourceValues(forKeys: [.creationDateKey]).creationDate, date >= start,
                  let name = NSDictionary(contentsOf: url.appendingPathComponent("device.plist"))?["name"] as? String, !name.isEmpty,
                  commands.contains(where: { $0.ran(at: date) && ($0.text.localizedCaseInsensitiveContains(id) || $0.text.contains(name)) }) else { return nil }
            return .init(id: id, name: name)
        }
    }

    /// A chat and its subagents.
    static func read(_ chat: URL) -> History {
        let helpers = (try? FileManager.default.contentsOfDirectory(at: chat.deletingPathExtension().appendingPathComponent("subagents"), includingPropertiesForKeys: nil)) ?? []
        var history = History(), commands: [String: Command] = [:]
        let dates = timestamps
        for file in [chat] + helpers.filter({ $0.pathExtension == "jsonl" }) {
            guard let data = try? Data(contentsOf: file, options: .mappedIfSafe) else { continue }
            for line in data.split(separator: UInt8(ascii: "\n")) {
                autoreleasepool {
                    guard let row = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else { return }
                    if let cwd = row["cwd"] as? String { history.folders[cwd, default: 0] += 1 }
                    guard let parts = (row["message"] as? [String: Any])?["content"] as? [[String: Any]], let date = (row["timestamp"] as? String).flatMap(dates.date) else { return }
                    for part in parts {
                        if part["type"] as? String == "tool_use", ["Edit", "Write", "MultiEdit", "NotebookEdit"].contains(part["name"] as? String ?? ""),
                           let input = part["input"] as? [String: Any], let file = (input["file_path"] ?? input["notebook_path"]) as? String { history.edited.insert(file) }
                        if part["type"] as? String == "tool_use", let tool = part["name"] as? String, tool == "Bash" || tool == "EnterWorktree",
                           let id = part["id"] as? String, let input = part["input"] as? [String: Any] {
                            let text = input["command"] as? String ?? input.values.compactMap { $0 as? String }.joined(separator: "\n")
                            // A forked chat repeats the rows of the first one.
                            if commands[id] == nil { commands[id] = Command(from: date, text: text, tool: tool) }
                        } else if part["type"] as? String == "tool_result", let id = part["tool_use_id"] as? String, commands[id] != nil, commands[id]?.to == nil {
                            commands[id]?.to = date
                            commands[id]?.text += "\n" + ((part["content"] as? String) ?? (part["content"] as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined(separator: "\n") ?? "")
                        }
                    }
                }
            }
        }
        history.commands = Array(commands.values)
        return history
    }
}
