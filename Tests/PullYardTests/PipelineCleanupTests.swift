import XCTest
@testable import PullYard

final class PipelineCleanupTests: XCTestCase {
    private var base: URL!
    private var repo: String { base.appendingPathComponent("app").path }
    private let fm = FileManager.default

    override func setUpWithError() throws {
        base = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("cleanup-\(UUID().uuidString)")
        try fm.createDirectory(atPath: repo, withIntermediateDirectories: true)
        git(["init", "-q", "-b", "main"])
        git(["config", "user.email", "t@example.com"]); git(["config", "user.name", "t"])
        try write("a.txt", "a"); try write(".gitignore", "build/\n.claude/\n")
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
    private func scan(_ folder: String, own: Bool = true, others: [String] = [], chats: [URL] = [], simulators: URL? = nil, created: Date = Date(timeIntervalSinceNow: -60)) throws -> PipelineLeftovers {
        let files = base.appendingPathComponent("run"), run = PipelineRun(title: "T", brief: "T", kind: .full, project: repo, worktree: folder, baseCommit: own ? "x" : nil, now: created)
        try fm.createDirectory(at: files, withIntermediateDirectories: true)
        return PipelineCleanup.scan(run, files: files, chats: chats, others: others, simulators: simulators ?? base.appendingPathComponent("none"))
    }
    private func exists(_ path: String) -> Bool { fm.fileExists(atPath: path) }

    func testAPushedTaskLeavesNothing() throws {
        let path = try worktree("done")
        let chat = base.appendingPathComponent("c1.jsonl")
        try write("c1.jsonl", "{}", in: base.path); try write("c1/subagents/a.jsonl", "{}", in: base.path)
        let left = try scan(path, chats: [chat])
        XCTAssertEqual(left.folder, .own)
        XCTAssertFalse(left.asksAboutCode)
        XCTAssertNil(PipelineCleanup.delete(left, keepCode: false))
        XCTAssertFalse(exists(path) || exists(chat.path) || exists(base.path + "/c1") || exists(left.files.path))
        XCTAssertFalse(git(["rev-parse", "--verify", "-q", "claude/done"]))
        XCTAssertTrue(exists(repo + "/a.txt"))
    }

    func testUncommittedCodeIsOnlyDeletedWhenAsked() throws {
        let path = try worktree("dirty")
        try write("new.txt", "n", in: path)
        var left = try scan(path)
        XCTAssertEqual(left.unsaved, 1)
        XCTAssertTrue(left.asksAboutCode)
        XCTAssertNil(PipelineCleanup.delete(left, keepCode: true))
        XCTAssertTrue(exists(path + "/new.txt"))
        XCTAssertFalse(exists(path + "/build"), "build output takes the space")
        left = try scan(path)
        XCTAssertNil(PipelineCleanup.delete(left, keepCode: false))
        XCTAssertFalse(exists(path))
    }

    func testChangesMadeAfterTheQuestionAreKept() throws {
        let path = try worktree("late")
        let left = try scan(path)
        try write("late.txt", "n", in: path)
        XCTAssertNotNil(PipelineCleanup.delete(left, keepCode: false))
        XCTAssertTrue(exists(path + "/late.txt"))
        XCTAssertTrue(exists(left.files.path), "the task stays, so it can be tried again")
    }

    func testCommitsThatWereNotPushedKeepTheirBranch() throws {
        let path = try worktree("ahead")
        try write("new.txt", "n", in: path)
        git(["add", "."], in: path); XCTAssertTrue(git(["commit", "-qm", "two"], in: path))
        let left = try scan(path)
        XCTAssertTrue(left.unpushed)
        XCTAssertNil(PipelineCleanup.delete(left, keepCode: false))
        XCTAssertFalse(exists(path))
        XCTAssertTrue(git(["rev-parse", "--verify", "-q", "claude/ahead"]))
    }

    func testFoldersOfOthersKeepTheirCode() throws {
        let path = try worktree("other")
        var left = try scan(path, own: false)
        XCTAssertEqual(left.folder, .foreign)
        left = try scan(path, others: [path + "/sub"])
        XCTAssertEqual(left.folder, .untouched(inUse: true))
        XCTAssertNil(PipelineCleanup.delete(left, keepCode: false))
        XCTAssertTrue(exists(path + "/build/big.o"), "somebody works there")
        left = try scan(path, own: false)
        XCTAssertNil(PipelineCleanup.delete(left, keepCode: false))
        XCTAssertTrue(exists(path + "/a.txt"))
        XCTAssertFalse(exists(path + "/build"))
    }

    func testTheProjectFolderLosesOnlyWhatWasBuiltSince() throws {
        try write("build/x.o", "x"); try write("mine.txt", "m")
        var left = try scan(repo, created: Date(timeIntervalSinceNow: 60))
        XCTAssertEqual(left.folder, .untouched(inUse: false))
        XCTAssertEqual(left.buildOutput, [])
        left = try scan(repo)
        XCTAssertNil(PipelineCleanup.delete(left, keepCode: false))
        XCTAssertTrue(exists(repo + "/mine.txt") && exists(repo + "/a.txt"))
        XCTAssertFalse(exists(repo + "/build"))
    }

    func testOnlySimulatorsTheTaskMade() throws {
        let sims = base.appendingPathComponent("sims"), mine = UUID().uuidString, users = UUID().uuidString
        for (id, name) in [(mine, "COM-1 tester"), (users, "iPhone Air")] {
            try write("\(id)/x", "", in: sims.path)
            NSDictionary(dictionary: ["name": name]).write(to: sims.appendingPathComponent("\(id)/device.plist"), atomically: true)
        }
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        func row(_ seconds: TimeInterval, _ part: [String: Any]) throws -> String {
            String(decoding: try JSONSerialization.data(withJSONObject: ["timestamp": f.string(from: Date(timeIntervalSinceNow: seconds)), "message": ["content": [part]]]), as: UTF8.self)
        }
        func chat(_ from: TimeInterval, _ to: TimeInterval, _ command: String, _ output: String) throws -> [PipelineLeftovers.Simulator] {
            try write("c.jsonl", [row(from, ["type": "tool_use", "name": "Bash", "id": "1", "input": ["command": command]]), row(to, ["type": "tool_result", "tool_use_id": "1", "content": output])].joined(separator: "\n"), in: base.path)
            return PipelineCleanup.made(in: [base.appendingPathComponent("c.jsonl")], since: Date(timeIntervalSinceNow: -600), folder: sims)
        }
        XCTAssertEqual(try chat(-5, 5, "xcrun simctl create \"COM-1 tester\" x", "").map(\.id), [mine])
        XCTAssertEqual(try chat(-5, 5, "tool/run.sh", "booted \(mine)").map(\.id), [mine])
        XCTAssertEqual(try chat(-500, -400, "xcrun simctl list", "iPhone Air (\(users)) COM-1 tester").count, 0, "made at another time")
    }

    /// Looks at the real tasks of this Mac without deleting anything.
    func testScanOfRealTasks() throws {
        guard ProcessInfo.processInfo.environment["PULLYARD_SCAN"] != nil else { throw XCTSkip("manual") }
        let store = PipelineStore()
        for run in store.loadAll() {
            let start = Date(), chats = Set(run.stages.compactMap(\.sessionID) + [run.talkSession].compactMap { $0 }).compactMap { SessionRewind.sessionFile(id: $0, configDir: nil) }
            let left = PipelineCleanup.scan(run, files: store.folder(run.id), chats: Array(chats), others: [])
            print("SCAN", run.title, Date().timeIntervalSince(start), left.folder, left.buildOutput.map(\.path), left.simulators, "\n" + left.summary(stopping: false))
        }
    }
}
