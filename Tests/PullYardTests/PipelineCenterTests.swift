import XCTest
@testable import PullYard

@MainActor
final class PipelineCenterTests: XCTestCase {
    private var folder: URL!
    private var project: String { folder.appendingPathComponent("project").path }

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("pipeline-center-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try FileManager.default.createDirectory(atPath: project, withIntermediateDirectories: true)
        try write("add.sh", "#!/bin/sh\n# Prints the sum of two numbers.\necho $(($1 - $2))\n")
        try write("test.sh", "#!/bin/sh\n[ \"$(sh add.sh 2 3)\" = 5 ] && echo ok || { echo \"FAIL: 2 + 3\"; exit 1; }\n")
        for args in [["init", "-q", "-b", "main"], ["config", "user.email", "t@example.com"], ["config", "user.name", "t"], ["add", "-A"], ["commit", "-qm", "first"]] {
            XCTAssertTrue(Git.run(args, in: project).ok, args.joined(separator: " "))
        }
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
        // Real agents save their sessions; without this they show up in the user's Agents list.
        let sessions = ClaudeSessionParser.root
        for name in (try? FileManager.default.contentsOfDirectory(atPath: sessions.path)) ?? [] where name.contains(folder.lastPathComponent) {
            try? FileManager.default.removeItem(at: sessions.appendingPathComponent(name))
        }
    }

    private func write(_ name: String, _ text: String) throws { try Data(text.utf8).write(to: URL(fileURLWithPath: project + "/" + name)) }

    // MARK: Evidence

    private func check(_ command: String, passed: Bool = true, _ claimed: PipelineEvidence = .unit, device: String? = nil) -> PipelineReport.Check {
        PipelineReport.Check(title: "c", passed: passed, claimed: claimed, command: command, deviceID: device)
    }

    func testEvidenceNeedsACommandThatRan() {
        let ran = [PipelineEvidenceCheck.Command(text: "cd app && swift test --filter Login", ok: true, output: ""),
                   .init(text: "npm test", ok: false, output: ""), .init(text: "echo passed", ok: true, output: "passed")]
        func ok(_ c: PipelineReport.Check) -> Bool { PipelineEvidenceCheck.confirms(c, commands: ran, devices: .init()) }
        XCTAssertTrue(ok(check("swift test  --filter Login")))
        XCTAssertFalse(ok(check("swift test --filter Logout")), "never ran")
        XCTAssertFalse(ok(check("npm test")), "ran, but failed")
        XCTAssertTrue(ok(check("npm test", passed: false)))
        XCTAssertFalse(ok(check("echo passed")), "printing proves nothing")
    }

    func testEvidenceNeedsAKnownAndUsedDevice() {
        let ran = [PipelineEvidenceCheck.Command(text: "xcrun simctl launch AAAA-1111 app", ok: true, output: "")]
        let devices = PipelineEvidenceCheck.Devices(simulators: ["aaaa-1111", "bbbb-2222"], real: [])
        func ok(_ kind: PipelineEvidence, _ id: String?) -> Bool { PipelineEvidenceCheck.confirms(check("xcrun simctl launch AAAA-1111 app", kind, device: id), commands: ran, devices: devices) }
        XCTAssertTrue(ok(.simulator, "AAAA-1111"))
        XCTAssertFalse(ok(.simulator, "BBBB-2222"), "exists, but was not used")
        XCTAssertFalse(ok(.device, "AAAA-1111"), "a simulator is not a device")
        XCTAssertFalse(ok(.simulator, nil))
    }

    func testPassHasToCoverEveryScenario() throws {
        let scenarios = [PipelineReport.Scenario(id: "S1", title: "sum", evidence: .unit), .init(id: "S2", title: "difference", evidence: .unit)]
        func report(_ verdict: String, _ ids: [String?]) throws -> PipelineReport {
            try PipelineReport.parse(step: .test, json: ["verdict": verdict, "summary": "s", "checks": ids.map { id in
                ["title": "S1 and S2", "passed": verdict == "PASS", "evidence": "unit", "command": "sh test.sh"].merging(id.map { ["scenario": $0] } ?? [:]) { a, _ in a }
            }])
        }
        XCTAssertNil(try PipelineCenter.uncovered(report("PASS", ["S1", "S2"]), scenarios: scenarios))
        XCTAssertTrue(try XCTUnwrap(PipelineCenter.uncovered(report("PASS", ["S1", nil]), scenarios: scenarios)).contains("S2 (difference)"))
        XCTAssertNil(try PipelineCenter.uncovered(report("FAIL", ["S1"]), scenarios: scenarios))
    }

    // MARK: Files

    func testReviewOnlyStartsFromTheMainBranch() throws {
        XCTAssertThrowsError(try PipelineWorkFiles.start(kind: .reviewOnly, folder: project), "nothing changed")
        XCTAssertTrue(Git.run(["checkout", "-qb", "work"], in: project).ok)
        try write("add.sh", "echo $(($1 + $2))\n")
        XCTAssertTrue(Git.run(["commit", "-qam", "second"], in: project).ok)
        try write("new.txt", "not committed\n")
        let start = try PipelineWorkFiles.start(kind: .reviewOnly, folder: project)
        let run = PipelineRun(title: "t", brief: "b", kind: .reviewOnly, project: project, worktree: project, baseCommit: start.base, baseTree: start.tree)
        let begun = try PipelineMachine.apply(.start, to: run).run
        let ready = try PipelineWorkFiles.prepare(run: begun, handoff: begun.handoff(for: begun.stages[0]), folder: folder.appendingPathComponent("run"))
        XCTAssertEqual(ready.changed, ["M add.sh", "A new.txt"], "committed and uncommitted changes")
        XCTAssertTrue(try String(contentsOfFile: XCTUnwrap(ready.patch), encoding: .utf8).contains("not committed"))
        XCTAssertTrue(PipelinePrompts.files(ready, step: .review).contains(ready.patch!))
        XCTAssertTrue(PipelinePrompts.handoff(begun.handoff(for: begun.stages[0]), run: begun, files: ready).contains("A new.txt"))
    }

    func testStepTimeAddsUpRoundsAndCountsOnlyALiveOne() {
        let start = Date(timeIntervalSince1970: 0)
        var a = PipelineStage(id: UUID(), step: .build, round: 1, token: "t", createdAt: start)
        a.state = .finished
        a.endedAt = start.addingTimeInterval(60)
        var b = PipelineStage(id: UUID(), step: .build, round: 2, token: "t", createdAt: start.addingTimeInterval(100))
        b.state = .running
        XCTAssertEqual(PipelinePanel.seconds([a, b], now: start.addingTimeInterval(130)), 90)
        b.state = .interrupted
        XCTAssertEqual(PipelinePanel.seconds([a, b], now: start.addingTimeInterval(500)), 60)
    }

    func testClickingAStepThatHasNotStartedOnlyPeeks() throws {
        let store = PipelineStore(directory: folder.appendingPathComponent("runs"))
        try store.save(PipelineRun(title: "t", brief: "b", kind: .full, project: project, worktree: project))
        let center = PipelineCenter(store: store, helper: nil)
        center.attach(ClaudeWorkspace())
        let run = center.runs[0]
        XCTAssertEqual(center.displayedStep(run), .plan)
        center.select(.review, in: run)
        XCTAssertEqual(center.displayedStep(run), .review)
        XCTAssertNil(center.displayedStage(run))
        center.select(.plan, in: run)
        XCTAssertEqual(center.displayedStep(run), .plan, "back to the running step")
    }

    func testOnlyOneTaskPerFolder() throws {
        let store = PipelineStore(directory: folder.appendingPathComponent("runs"))
        var run = PipelineRun(title: "First", brief: "b", kind: .quick, project: project, worktree: project)
        try store.save(run)
        func center() -> PipelineCenter { let c = PipelineCenter(store: store, helper: nil); c.attach(ClaudeWorkspace()); return c }
        XCTAssertTrue(try XCTUnwrap(center().busy(project + "/")).contains("First"))
        XCTAssertNil(center().busy(project + "-2"))
        run.state = .ready
        try store.save(run)
        XCTAssertNil(center().busy(project), "a finished task no longer holds the folder")
    }

    func testPlaceChoice() {
        let main = GitWorktreeEntry(path: "/p", branch: "main", isMain: true), other = GitWorktreeEntry(path: "/p/.claude/worktrees/a", branch: "a", isMain: false)
        func choice(_ path: String?, _ kind: PipelineKind = .full) -> PipelinePlaceCard.Choice { PipelinePlaceCard.choice(path, project: "/p", kind: kind, entries: [main, other]) }
        XCTAssertEqual(choice(nil), .new)
        XCTAssertEqual(choice(nil, .reviewOnly), .project)
        XCTAssertEqual(choice("/p"), .project)
        XCTAssertEqual(choice(other.path), .existing(other))
    }

    func testEndsAProcessWithItsChildren() async throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "sleep 60 & sleep 61; true"]
        try p.run()
        try await Task.sleep(for: .milliseconds(300))
        let started = try XCTUnwrap(PipelineProcess.started(p.processIdentifier))
        let children = PipelineProcess.descendants(of: p.processIdentifier)
        XCTAssertEqual(children.count, 2)
        await PipelineProcess.endOrphan(p.processIdentifier, started: started.addingTimeInterval(5))
        XCTAssertTrue(p.isRunning, "another process with the same pid is left alone")
        await PipelineProcess.endOrphan(p.processIdentifier, started: started)
        for c in children { XCTAssertFalse(PipelineProcess.isSame(c.pid, started: c.started)) }
    }

    // MARK: Real agents

    /// Off by default: needs PULLYARD_PIPELINE_LIVE (path of pullyard-mcp) and a socket of its own.
    private func live() async throws -> (PipelineCenter, ClaudeWorkspace) {
        let env = ProcessInfo.processInfo.environment
        guard let helper = env["PULLYARD_PIPELINE_LIVE"], env["PULLYARD_AGENT_SOCKET"] != nil else { throw XCTSkip("live agent test is off") }
        _ = NSApplication.shared
        JiraAgentBridge.start()
        let ws = ClaudeWorkspace()
        let center = PipelineCenter(store: PipelineStore(directory: folder.appendingPathComponent("runs")), helper: helper)
        center.notifies = false
        center.attach(ws)
        return (center, ws)
    }

    private let haiku = ["plan": "haiku", "build": "haiku", "test": "haiku", "review": "haiku"]

    private func wait(_ center: PipelineCenter, _ seconds: Int = 240, until done: (PipelineRun) -> Bool) async throws -> PipelineRun {
        for _ in 0..<(seconds * 4) {
            let run = center.runs[0]
            if done(run) { return run }
            for stage in run.stages { for p in center.tab(for: stage, in: run)?.chat?.pendingPermissions ?? [] where !p.resolved { print("LIVE asks", p.toolName, p.input); center.tab(for: stage, in: run)?.chat?.respond(p, allow: true) } }
            try await Task.sleep(for: .milliseconds(250))
        }
        dump(center.runs[0])
        return center.runs[0]
    }

    private func dump(_ run: PipelineRun) {
        print("LIVE state=\(run.state) step=\(run.step) gate=\(String(describing: run.gate))")
        for e in run.log { print("LIVE log", e.text) }
        for s in run.stages { print("LIVE stage", s.step, s.round, s.state, s.report?.verdict.rawValue ?? "-", s.report?.summary ?? "", s.report?.checks ?? [], s.report?.findings ?? []) }
    }

    func testLiveFullTask() async throws {
        let (center, ws) = try await live()
        let head = Git.run(["rev-parse", "HEAD"], in: project).out
        let failure = await center.create(PipelineDraft(text: "add.sh subtracts instead of adding. Fix it so that sh test.sh passes. Change nothing else.", project: project, kind: .full, models: haiku, auto: false))
        XCTAssertNil(failure)
        var run = try await wait(center) { $0.state == .waiting }
        XCTAssertEqual(run.gate?.kind, .approvePlan)
        XCTAssertEqual(Git.run(["status", "--porcelain"], in: run.worktree).out, "", "no code before the approval")
        center.approvePlan(run.id)
        XCTAssertNil(center.errors[run.id])
        run = try await wait(center, 420) { $0.state == .ready || $0.state == .waiting }
        dump(run)
        XCTAssertEqual(run.state, .ready)
        XCTAssertTrue(run.lastReport(.test)?.checks.contains { $0.confirmed } == true)
        XCTAssertTrue(Git.run(["diff", "--name-only"], in: run.worktree).out.contains("add.sh"))
        XCTAssertEqual(Git.run(["rev-parse", "HEAD"], in: run.worktree).out, head, "nothing committed")
        XCTAssertEqual(Git.run(["status", "--porcelain"], in: project).out, "", "the project itself is untouched")
        XCTAssertTrue(ws.listedTabs.isEmpty)
        // The agent has to hear that its report was taken, too.
        for tab in ws.tabs {
            var last: ChatToolCall?
            for case .tool(let c) in tab.chat?.items ?? [] where c.name.hasSuffix("submit_stage_report") { last = c }
            XCTAssertEqual(last?.resultText?.hasPrefix("Report accepted"), true, last?.resultText ?? "no report in \(tab.title)")
        }
        XCTAssertTrue(ws.tabs.allSatisfy { !$0.running && $0.chat?.locked == true })
        XCTAssertEqual(center.selectedRunID, run.id)
    }

    /// The user starts it and leaves: a question, a file outside the project and the plan must not stop it.
    func testLiveRunsWithoutTheUser() async throws {
        let (center, ws) = try await live()
        defer { withExtendedLifetime(ws) {} }
        let outside = folder.appendingPathComponent("outside.txt").path
        try Data("x".utf8).write(to: URL(fileURLWithPath: outside))
        let failure = await center.create(PipelineDraft(text: "add.sh subtracts instead of adding. Fix it so that sh test.sh passes. The Planner must first read \(outside) and then call AskUserQuestion once to ask whether the fix should have a comment.", project: project, kind: .full, models: haiku))
        XCTAssertNil(failure)
        var asked = 0
        for _ in 0..<(240 * 4) where ![.ready, .waiting, .stopped].contains(center.runs[0].state) {
            asked += ws.tabs.reduce(0) { $0 + ($1.chat?.pendingCount ?? 0) }
            try await Task.sleep(for: .milliseconds(250))
        }
        let run = center.runs[0]
        dump(run)
        for tab in ws.tabs { for case .tool(let c) in tab.chat?.items ?? [] { print("LIVE tool", tab.title.prefix(8), c.name, c.status, (c.resultText ?? "").prefix(90)) } }
        XCTAssertEqual(run.state, .ready)
        XCTAssertEqual(asked, 0, "nobody is there to answer")
        XCTAssertEqual(Git.run(["status", "--porcelain"], in: project).out, "")
    }

    func testLiveStopResumeAndReload() async throws {
        let (center, ws) = try await live()
        let failure = await center.create(PipelineDraft(text: "add.sh subtracts instead of adding. Fix it so that sh test.sh passes. Before you change anything, run: sleep 20", project: project, kind: .prototype, models: haiku, auto: false))
        XCTAssertNil(failure)
        var run = try await wait(center) { $0.state == .waiting }
        center.approvePlan(run.id)
        run = try await wait(center, 90) { $0.step == .build && $0.currentStage?.sessionID != nil && $0.currentStage?.pid != nil }
        try await Task.sleep(for: .seconds(4))
        let pid = try XCTUnwrap(run.currentStage?.pid)
        center.send(.stop, to: run.id)
        XCTAssertEqual(center.runs[0].state, .stopped)
        for _ in 0..<60 where ws.tabs.contains(where: \.running) { try await Task.sleep(for: .milliseconds(200)) }
        XCTAssertNotEqual(kill(pid, 0), 0, "the agent is gone")

        // A new app start reads the run from disk and continues the same session.
        let ws2 = ClaudeWorkspace()
        let again = PipelineCenter(store: PipelineStore(directory: folder.appendingPathComponent("runs")), helper: ProcessInfo.processInfo.environment["PULLYARD_PIPELINE_LIVE"])
        again.notifies = false
        again.attach(ws2)
        again.open(run.id)
        XCTAssertEqual(ws2.selectedTab?.chat?.locked, true)
        again.send(.resume, to: run.id)
        XCTAssertNil(again.errors[run.id])
        run = try await wait(again) { $0.state == .ready || $0.state == .waiting }
        dump(run)
        XCTAssertEqual(run.state, .ready)
        XCTAssertEqual(run.stages.filter { $0.step == .build }.count, 1)
        XCTAssertEqual(ws2.tabs.count, 1 + (ws2.tabs.contains { $0.pipeline?.step == .plan } ? 1 : 0))
    }

    /// In the project folder itself, next to an older uncommitted change of the user.
    func testLiveQuickFixInTheProjectFolder() async throws {
        let (center, ws) = try await live()
        defer { withExtendedLifetime(ws) {} }
        try write("mine.txt", "work in progress\n")
        let head = Git.run(["rev-parse", "HEAD"], in: project).out
        let failure = await center.create(PipelineDraft(text: "add.sh subtracts instead of adding. Fix it so that sh test.sh passes. Change nothing else.", project: project, kind: .quick, models: haiku, worktree: project))
        XCTAssertNil(failure)
        XCTAssertNotNil(center.busy(project), "a second task must wait")
        let run = try await wait(center) { [.ready, .waiting, .stopped].contains($0.state) }
        dump(run)
        XCTAssertEqual(run.state, .ready)
        XCTAssertEqual(run.worktree, project)
        XCTAssertTrue(try String(contentsOfFile: project + "/add.sh", encoding: .utf8).contains("$1 + $2"))
        XCTAssertEqual(try String(contentsOfFile: project + "/mine.txt", encoding: .utf8), "work in progress\n")
        let base = try XCTUnwrap(run.baseCommit ?? run.baseTree), last = try XCTUnwrap(run.lastTree)
        XCTAssertEqual(try PipelineSnapshot.changes(from: base, to: last, in: project).map(\.path), ["add.sh"], "the user's own change is not the task's")
        XCTAssertEqual(Git.run(["rev-parse", "HEAD"], in: project).out, head)
        XCTAssertEqual(Git.run(["worktree", "list"], in: project).out.split(separator: "\n").count, 1)
    }
}
