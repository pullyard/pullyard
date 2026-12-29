import XCTest
@testable import PullYard

final class PipelineCleanupTests: XCTestCase {
    private var base: URL!
    private var repo: String { base.appendingPathComponent("app").path }
    private let fm = FileManager.default

    override func setUpWithError() throws {
        // The real path, as git reports it.
        base = URL(fileURLWithPath: PipelineRolePolicy.real(fm.temporaryDirectory.path)).appendingPathComponent("cleanup-\(UUID().uuidString)")
        try fm.createDirectory(atPath: repo, withIntermediateDirectories: true)
        git(["init", "-q", "-b", "main"])
        git(["config", "user.email", "t@example.com"]); git(["config", "user.name", "t"])
        try write("a.txt", "a"); try write("pubspec.yaml", "name: a"); try write(".gitignore", "build/\n.claude/\n")
        git(["add", "."]); git(["commit", "-qm", "one"])
        git(["init", "-q", "--bare", base.appendingPathComponent("origin.git").path])
        git(["remote", "add", "origin", base.appendingPathComponent("origin.git").path]); git(["push", "-q", "origin", "main"])
    }

    override func tearDown() { try? fm.removeItem(at: base) }

    @discardableResult private func git(_ args: [String], in folder: String? = nil) -> Bool { Git.run(args, in: folder ?? repo, timeout: 20).ok }
    private func write(_ path: String, _ text: String, in folder: String? = nil) throws {
        let url = URL(fileURLWithPath: folder ?? repo).appendingPathComponent(path)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }
    private func worktree(_ name: String) throws -> String {
        let path = repo + "/.claude/worktrees/" + name
        XCTAssertTrue(git(["worktree", "add", "-q", "--no-track", "-b", "claude/" + name, path, "origin/main"]))
        try write("build/big.o", "x", in: path)
        return path
    }
    private func scan(_ folder: String, others: [String] = [], chats: [URL] = [], created: Date = Date(timeIntervalSinceNow: -60)) throws -> PipelineLeftovers {
        let files = base.appendingPathComponent("run"), run = PipelineRun(title: "T", brief: "T", kind: .full, project: repo, worktree: folder, now: created)
        try fm.createDirectory(at: files, withIntermediateDirectories: true)
        return PipelineCleanup.scan(run, files: files, chats: chats, others: .init(folders: others), simulators: base.appendingPathComponent("none"))
    }
    private func session(_ chat: URL, others: PipelineCleanup.Others = .init(), until: Date = .distantFuture) -> PipelineLeftovers {
        PipelineCleanup.scan(folder: repo, since: Date(timeIntervalSinceNow: -600), until: until, files: nil, chats: [chat], others: others, simulators: base.appendingPathComponent("none"))
    }
    /// A chat with so many messages per folder, and commands that ran around now.
    private func chat(_ name: String, folders: [(String, Int)], commands: [(TimeInterval, TimeInterval, String, String)] = []) throws -> URL {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        func row(_ o: [String: Any]) throws -> String { String(decoding: try JSONSerialization.data(withJSONObject: o), as: UTF8.self) }
        var rows = try folders.flatMap { folder, n in try (0..<n).map { _ in try row(["cwd": folder, "timestamp": f.string(from: Date())]) } }
        for (i, c) in commands.enumerated() {
            rows.append(try row(["timestamp": f.string(from: Date(timeIntervalSinceNow: c.0)), "message": ["content": [["type": "tool_use", "name": "Bash", "id": "\(i)", "input": ["command": c.2]]]]]))
            rows.append(try row(["timestamp": f.string(from: Date(timeIntervalSinceNow: c.1)), "message": ["content": [["type": "tool_result", "tool_use_id": "\(i)", "content": c.3]]]]))
        }
        try write(name, rows.joined(separator: "\n"), in: base.path)
        return base.appendingPathComponent(name)
    }
    private func exists(_ path: String) -> Bool { fm.fileExists(atPath: path) }

    func testAPushedTaskLeavesNothing() throws {
        let path = try worktree("done")
        let chat = base.appendingPathComponent("c1.jsonl")
        try write("c1.jsonl", "{}", in: base.path); try write("c1/subagents/a.jsonl", "{}", in: base.path)
        let left = try scan(path, chats: [chat])
        XCTAssertEqual(left.worktrees.map(\.path), [path])
        XCTAssertFalse(left.asksAboutCode)
        XCTAssertNil(PipelineCleanup.delete(left, keepCode: false))
        XCTAssertFalse(exists(path) || exists(chat.path) || exists(base.path + "/c1") || exists(left.files!.path))
        XCTAssertFalse(git(["rev-parse", "--verify", "-q", "claude/done"]))
        XCTAssertFalse(try fm.contentsOfDirectory(atPath: repo + "/.git").contains { $0.contains("trash") })
        XCTAssertFalse(Git.run(["worktree", "list"], in: repo).out.contains("done"))
        XCTAssertTrue(exists(repo + "/a.txt"))
    }

    func testUncommittedCodeIsOnlyDeletedWhenAsked() throws {
        let path = try worktree("dirty")
        try write("new.txt", "n", in: path)
        var left = try scan(path)
        XCTAssertEqual(left.unsaved.map(\.unsaved), [1])
        XCTAssertTrue(left.asksAboutCode)
        XCTAssertNil(PipelineCleanup.delete(left, keepCode: true))
        XCTAssertTrue(exists(path + "/new.txt"))
        XCTAssertFalse(exists(path + "/build"), "build output takes the space")
        left = try scan(path)
        XCTAssertNotNil(PipelineCleanup.delete(left, keepCode: false), "nobody agreed to lose it")
        XCTAssertTrue(exists(path + "/new.txt"))
        XCTAssertNil(PipelineCleanup.delete(left, keepCode: false, force: true))
        XCTAssertFalse(exists(path))
    }

    func testChangesMadeAfterTheQuestionAreKept() throws {
        let path = try worktree("late")
        let left = try scan(path)
        try write("late.txt", "n", in: path)
        XCTAssertNotNil(PipelineCleanup.delete(left, keepCode: false))
        XCTAssertTrue(exists(path + "/late.txt"))
        XCTAssertTrue(exists(left.files!.path), "the task stays, so it can be tried again")
    }

    func testCommitsThatWereNotPushedKeepTheirBranch() throws {
        let path = try worktree("ahead")
        try write("new.txt", "n", in: path)
        git(["add", "."], in: path); XCTAssertTrue(git(["commit", "-qm", "two"], in: path))
        let left = try scan(path)
        XCTAssertTrue(left.worktrees[0].unpushed)
        XCTAssertNil(PipelineCleanup.delete(left, keepCode: false))
        XCTAssertFalse(exists(path))
        XCTAssertTrue(git(["rev-parse", "--verify", "-q", "claude/ahead"]))
    }

    func testAWorktreeGitCannotReadStays() throws {
        let path = try worktree("broken")
        try Data("broken".utf8).write(to: URL(fileURLWithPath: repo + "/.git/worktrees/broken/index"))
        let left = try scan(path)
        XCTAssertTrue(left.worktrees[0].unpushed)
        XCTAssertNotNil(left.worktrees[0].kept)
        XCTAssertTrue(left.summary(stopping: false).contains("The worktree broken stays."))
        XCTAssertFalse(left.summary(stopping: false).contains("the worktree broken with its builds"))
        XCTAssertNil(PipelineCleanup.delete(left, keepCode: false, force: true))
        XCTAssertTrue(exists(path + "/a.txt") && exists(path + "/build/big.o"))
    }

    func testAnUnreadableHeadIsNotNothingUnpushed() throws {
        let path = try worktree("noremote")
        try write("n.txt", "n", in: path)
        git(["add", "."], in: path); git(["commit", "-qm", "two"], in: path)
        try Data("0123\n".utf8).write(to: URL(fileURLWithPath: repo + "/.git/worktrees/noremote/HEAD"))
        let tree = PipelineCleanup.look(at: path)
        XCTAssertTrue(tree.unpushed)
        XCTAssertNotNil(tree.kept)
    }

    func testAWorktreeWithAnotherRepositoryInsideStays() throws {
        let path = try worktree("outer")
        try write("x", "x", in: path + "/build/clone")
        XCTAssertTrue(git(["init", "-q"], in: path + "/build/clone"))
        let left = try scan(path)
        XCTAssertNotNil(left.worktrees[0].kept)
        XCTAssertNil(PipelineCleanup.delete(left, keepCode: false, force: true))
        XCTAssertTrue(exists(path + "/build/clone/x"))
    }

    func testIgnoredFilesAreNamedBeforeTheyGo() throws {
        let path = try worktree("env")
        try write(".git/info/exclude", ".env\n")
        let before = try scan(path)
        try write(".env", "key", in: path)
        let left = try scan(path)
        XCTAssertEqual(left.worktrees[0].ignored, [".env"])
        XCTAssertTrue(left.summary(stopping: false).contains(".env"))
        XCTAssertNotNil(PipelineCleanup.delete(left, keepCode: false, asked: before), "it came after the question")
        XCTAssertNotNil(PipelineCleanup.delete(before, keepCode: false))
        XCTAssertTrue(exists(path + "/.env"))
        XCTAssertNil(PipelineCleanup.delete(left, keepCode: false, asked: left))
        XCTAssertFalse(exists(path))
    }

    func testCommitsOnNoBranchAreSaved() throws {
        let path = try worktree("loose")
        git(["checkout", "-q", "--detach"], in: path)
        try write("n.txt", "n", in: path)
        git(["add", "."], in: path); XCTAssertTrue(git(["commit", "-qm", "loose"], in: path))
        let left = try scan(path)
        let commit = try XCTUnwrap(left.worktrees[0].strayCommits.first)
        XCTAssertTrue(left.summary(stopping: false).contains("pullyard/saved-\(commit.prefix(7))"))
        XCTAssertNil(PipelineCleanup.delete(left, keepCode: false))
        XCTAssertFalse(exists(path))
        XCTAssertTrue(git(["rev-parse", "--verify", "-q", "refs/heads/pullyard/saved-\(commit.prefix(7))"]))
    }

    func testAWorktreeSomebodyUsesStays() throws {
        let path = try worktree("other")
        var left = try scan(path, others: [path + "/sub"])
        XCTAssertEqual(left.busy, [path])
        XCTAssertNil(PipelineCleanup.delete(left, keepCode: false))
        XCTAssertTrue(exists(path + "/build/big.o"))
        // An open chat that started in the project and moved into the worktree.
        left = session(try chat("a.jsonl", folders: [(path, 3)]), others: .init(openChats: [try chat("b.jsonl", folders: [(repo, 5), (path, 1)])]))
        XCTAssertEqual(left.busy, [path])
        XCTAssertEqual(left.worktrees, [])
    }

    func testAChatThatMovedIntoAWorktree() throws {
        let path = try worktree("moved"), looked = try worktree("looked")
        let left = session(try chat("a.jsonl", folders: [(repo, 20), (path + "/lib", 155), (looked, 3)]))
        XCTAssertEqual(left.worktrees.map(\.path), [path], "started in the project, worked in the worktree")
        XCTAssertNil(PipelineCleanup.delete(left, keepCode: false))
        XCTAssertFalse(exists(path))
        XCTAssertTrue(exists(looked), "only looked at")
        XCTAssertTrue(exists(repo + "/a.txt"))
    }

    func testAChatThatChangedFilesInAWorktree() throws {
        let path = try worktree("edited"), shown = try worktree("shown")
        let c = try chat("a.jsonl", folders: [(repo, 50)])
        let row: [String: Any] = ["timestamp": "2026-12-24T10:00:00.000Z", "message": ["content": [["type": "tool_use", "name": "Edit", "id": "e", "input": ["file_path": path + "/a.txt"]]]]]
        let text = try String(contentsOf: c, encoding: .utf8) + "\n" + String(decoding: try JSONSerialization.data(withJSONObject: row), as: UTF8.self)
        try write("a.jsonl", text, in: base.path)
        XCTAssertEqual(session(c).worktrees.map(\.path), [path])
        let left = PipelineCleanup.scan(folder: repo, shown: shown, since: Date(), files: nil, chats: [], others: .init(), simulators: base)
        XCTAssertEqual(left.worktrees.map(\.path), [shown], "the one the header names")
    }

    func testAWorktreeMadeByHandElsewhereStays() throws {
        let path = base.path + "/by-hand"
        XCTAssertTrue(git(["worktree", "add", "-q", "-b", "by-hand", path]))
        let file = try chat("hand.jsonl", folders: [(path, 9)])
        XCTAssertTrue(SessionWorktrees.isWorktree(path))
        XCTAssertFalse(SessionWorktrees.isWorktree(repo))
        XCTAssertEqual(PipelineCleanup.workplaces(folder: path, shown: nil, history: [PipelineCleanup.read(file)], in: PipelineCleanup.worktrees(of: repo)), [path])
        let left = PipelineCleanup.scan(folder: path, since: .distantPast, files: nil, chats: [file], others: .init(), simulators: base.appendingPathComponent("none"))
        XCTAssertTrue(left.worktrees.isEmpty)
    }

    func testAWorktreeMadeForAnotherChatIsNotMine() throws {
        let path = try worktree("theirs")
        let mine = try chat("restore.jsonl", folders: [(repo, 5)], commands: [(-5, 5, "git worktree add .claude/worktrees/theirs claude/theirs", "")])
        XCTAssertEqual(PipelineCleanup.workplaces(folder: repo, shown: nil, history: [PipelineCleanup.read(mine)], in: PipelineCleanup.worktrees(of: repo)), [repo], "no mark")
        XCTAssertEqual(session(mine).worktrees.map(\.path), [path], "nobody else is there")
        XCTAssertTrue(session(mine, others: .init(chatFolders: [path])).worktrees.isEmpty)
    }

    func testSessionsInAWorktreeAreMarked() throws {
        let path = try worktree("marked"), now = Date()
        func info(_ file: URL) -> ClaudeSessionInfo {
            .init(id: file.lastPathComponent, file: file, cwd: repo, title: "t", branch: nil, modified: now, prURL: nil, prNumber: nil, model: nil, linesAdded: nil, linesRemoved: nil)
        }
        let inside = info(try chat("in.jsonl", folders: [(repo, 2), (path, 9)])), main = info(try chat("main.jsonl", folders: [(repo, 9), (path, 1)]))
        var seen = SessionWorktrees.look([ClaudeProject(id: repo, path: repo, sessions: [inside, main])], seen: [:])
        XCTAssertEqual(seen["in.jsonl"]?.used, [path])
        XCTAssertEqual(seen["main.jsonl"]?.used, [])
        XCTAssertTrue(git(["worktree", "remove", "--force", path]))
        seen = SessionWorktrees.look([ClaudeProject(id: repo, path: repo, sessions: [inside, main])], seen: seen)
        XCTAssertNil(seen["in.jsonl"], "the mark goes with the worktree")
    }

    func testMarksOfRealSessions() throws {
        guard ProcessInfo.processInfo.environment["PULLYARD_MARKS"] != nil else { throw XCTSkip("manual") }
        let projects = ClaudeSessionParser.loadAll(), start = Date(), seen = SessionWorktrees.look(projects, seen: [:])
        print("MARKS", Date().timeIntervalSince(start), "s, read", seen.count, "of", projects.map(\.sessions.count).reduce(0, +))
        for s in projects.flatMap(\.sessions) { if let used = seen[s.id]?.used, !used.isEmpty { print("MARK", s.title.prefix(50), used.map { ($0 as NSString).lastPathComponent }) } }
        let again = Date(); _ = SessionWorktrees.look(projects, seen: seen); print("MARKS again", Date().timeIntervalSince(again))
    }

    func testWorktreesAChatCreated() throws {
        let path = try worktree("made"), beside = base.appendingPathComponent("app-beside").path
        XCTAssertTrue(git(["worktree", "add", "-q", "-b", "beside", beside, "origin/main"]))
        XCTAssertEqual(session(try chat("a.jsonl", folders: [(repo, 9)])).worktrees, [])
        let left = session(try chat("b.jsonl", folders: [(repo, 9)], commands: [(-9, 5, "git worktree add .claude/worktrees/made; git worktree add ../app-beside", "")]))
        XCTAssertEqual(Set(left.worktrees.map(\.path)), [path, beside])
        XCTAssertEqual(session(try chat("c.jsonl", folders: [(repo, 9)], commands: [(-500, -400, "git worktree add .claude/worktrees/made", "")])).worktrees, [], "another one of the same name")
    }

    func testTheProjectFolderLosesOnlyWhatWasBuiltSince() throws {
        try write("build/x.o", "x"); try write("mine.txt", "m")
        var left = try scan(repo, created: Date(timeIntervalSinceNow: 60))
        XCTAssertEqual(left.project, repo)
        XCTAssertEqual(left.projectBuilds, [])
        left = try scan(repo)
        XCTAssertNil(PipelineCleanup.delete(left, keepCode: false))
        XCTAssertTrue(exists(repo + "/mine.txt") && exists(repo + "/a.txt"))
        XCTAssertFalse(exists(repo + "/build"))
    }

    func testABuildFolderWithoutAProjectFileStays() throws {
        git(["rm", "-q", "pubspec.yaml"])
        try write("build/parked.swift", "x")
        XCTAssertEqual(try scan(repo).projectBuilds, [])
    }

    func testAChatOnlyCountsBuildsOfItsOwnTime() throws {
        let c = try chat("a.jsonl", folders: [(repo, 2)])
        XCTAssertEqual(try XCTUnwrap(PipelineCleanup.began(c)).timeIntervalSinceNow, 0, accuracy: 5)
        try write("build/x.o", "x")
        XCTAssertEqual(session(c, until: Date(timeIntervalSinceNow: -300)).projectBuilds, [])
        XCTAssertEqual(session(c).projectBuilds.count, 1)
        XCTAssertFalse(session(c).summary(stopping: false).contains("plan"))
    }

    func testOnlySimulatorsTheTaskMade() throws {
        let sims = base.appendingPathComponent("sims"), mine = UUID().uuidString, users = UUID().uuidString
        for (id, name) in [(mine, "COM-1 tester"), (users, "iPhone Air")] {
            try write("\(id)/x", "", in: sims.path)
            NSDictionary(dictionary: ["name": name]).write(to: sims.appendingPathComponent("\(id)/device.plist"), atomically: true)
        }
        func made(_ from: TimeInterval, _ to: TimeInterval, _ command: String, _ output: String) throws -> [String] {
            let c = try chat("c.jsonl", folders: [], commands: [(from, to, command, output)])
            return PipelineCleanup.made(by: PipelineCleanup.read(c).commands, since: Date(timeIntervalSinceNow: -600), folder: sims).map(\.id)
        }
        XCTAssertEqual(try made(-5, 5, "xcrun simctl create \"COM-1 tester\" x", ""), [mine])
        XCTAssertEqual(try made(-5, 5, "tool/run.sh", "booted \(mine)"), [mine])
        XCTAssertEqual(try made(-500, -400, "xcrun simctl list", "iPhone Air (\(users)) COM-1 tester"), [], "made at another time")
    }

    /// Looks at real chats of this Mac without deleting anything: PULLYARD_SCAN="folder|chat.jsonl;…"
    func testScanOfRealChats() throws {
        guard let list = ProcessInfo.processInfo.environment["PULLYARD_SCAN"] else { throw XCTSkip("manual") }
        for item in list.split(separator: ";") {
            let parts = item.split(separator: "|").map(String.init), file = URL(fileURLWithPath: parts[1]), start = Date()
            let left = PipelineCleanup.scan(folder: parts[0], since: try XCTUnwrap(PipelineCleanup.began(file)), files: nil, chats: [file], others: .init())
            print("SCAN", file.lastPathComponent, "\(Date().timeIntervalSince(start)) s\n" + left.summary(stopping: false))
        }
    }
}
