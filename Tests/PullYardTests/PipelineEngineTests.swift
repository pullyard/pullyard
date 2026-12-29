import XCTest
@testable import PullYard

final class PipelineEngineTests: XCTestCase {
    // MARK: Driver

    private let git = PipelineGitState(branch: "refs/heads/claude/x", head: "h0")
    private let plan = PipelinePlanFile(path: "/tmp/plan-v1.md", sha256: "abc", bytes: 10)

    /// Plays the app: launches stages and ends them, with the code in `tree`.
    private struct Driver {
        var run: PipelineRun
        var tree = "T0"
        var git: PipelineGitState
        var plan: PipelinePlanFile?
        var effects: [PipelineEffect] = []

        @discardableResult
        mutating func send(_ e: PipelineEvent) throws -> [PipelineEffect] {
            let r = try PipelineMachine.apply(e, to: run)
            run = r.run
            effects = r.effects
            return effects
        }

        mutating func launch() throws {
            let s = run.stages.last!
            try send(.launched(stage: s.id, .init(sessionID: s.sessionID ?? "s\(run.stages.count)", pid: 42, tree: tree, git: git)))
        }

        mutating func end() throws { try send(.ended(stage: run.stages.last!.id, .init(tree: tree, git: git, planFile: plan))) }

        mutating func finish(_ step: PipelineStep, _ json: [String: Any], tree newTree: String? = nil) throws {
            XCTAssertEqual(run.step, step)
            XCTAssertEqual(run.state, .running)
            try launch()
            var report = try PipelineReport.parse(step: step, json: json.merging(["summary": "s"]) { a, _ in a })
            report.confirm { $0.command != "lie" }
            try send(.report(stage: run.stages.last!.id, report))
            XCTAssertEqual(effects, [.finish(stage: run.stages.last!.id)])
            if let newTree { tree = newTree }
            try end()
        }

        mutating func ready() throws { try send(.snapshot(tree: tree)) }
    }

    private func start(_ kind: PipelineKind, auto: Bool = false, copy: Bool = true) throws -> Driver {
        var d = Driver(run: PipelineRun(title: "t", brief: "b", kind: kind, project: "/p", worktree: "/w", baseCommit: copy ? "h0" : nil, baseTree: "T0", auto: auto), git: git, plan: plan)
        try d.send(.start)
        return d
    }

    private let planned: [String: Any] = ["verdict": "DONE", "plan_markdown": "# Plan"]
    private let built: [String: Any] = ["verdict": "DONE"]
    private let green: [String: Any] = ["verdict": "GREEN"]
    private let changes: [String: Any] = ["verdict": "CHANGES", "findings": [["title": "Bug", "file": "a.swift", "line": 3]]]
    private func check(_ passed: Bool, command: String = "swift test", scenario: String? = nil) -> [String: Any] {
        var c: [String: Any] = ["title": "c", "passed": passed, "evidence": "unit", "command": command]
        c["scenario"] = scenario
        return c
    }
    private var pass: [String: Any] { ["verdict": "PASS", "checks": [check(true)]] }
    private var failed: [String: Any] { ["verdict": "FAIL", "checks": [check(false)]] }

    // MARK: Paths

    func testFullTaskReachesReadyThroughOneFailedRound() throws {
        var d = try start(.full)
        try d.finish(.plan, planned)
        XCTAssertEqual(d.run.gate?.kind, .approvePlan)
        XCTAssertEqual(d.run.state, .waiting)
        try d.send(.approvePlan(file: plan))
        try d.finish(.build, built, tree: "T1")
        try d.finish(.test, failed)
        XCTAssertEqual(d.effects, [.launch(stage: d.run.stages.last!.id, session: "s2", message: nil)], "Builder keeps its session")
        XCTAssertEqual(d.run.handoff(for: d.run.stages.last!).failedChecks.count, 1)
        XCTAssertEqual(d.run.handoff(for: d.run.stages.last!).planPath, plan.path)
        try d.finish(.build, built, tree: "T2")
        XCTAssertEqual(d.effects.first, .launch(stage: d.run.stages.last!.id, session: nil, message: nil), "Tester starts fresh")
        XCTAssertEqual(d.run.stages.last?.round, 2)
        try d.finish(.test, pass)
        try d.finish(.review, green)
        XCTAssertEqual(d.run.state, .checking)
        try d.ready()
        XCTAssertEqual(d.run.state, .ready)
        XCTAssertEqual(d.effects, [.ready])
    }

    func testOtherKinds() throws {
        var quick = try start(.quick)
        try quick.finish(.build, built, tree: "T1")
        try quick.finish(.test, pass)
        try quick.finish(.review, green)
        try quick.ready()
        XCTAssertEqual(quick.run.state, .ready)

        var prototype = try start(.prototype)
        try prototype.finish(.plan, planned)
        try prototype.send(.approvePlan(file: plan))
        try prototype.finish(.build, built, tree: "T1")
        try prototype.ready()
        XCTAssertEqual(prototype.run.state, .ready)

        var review = try start(.reviewOnly)
        XCTAssertFalse(review.run.canSkip(.review))
        try review.finish(.review, changes)
        try review.ready()
        XCTAssertEqual(review.run.state, .ready, "findings are the result; nothing goes to Build")
    }

    func testReviewFindingsGoThroughBuildAndTestAgain() throws {
        var d = try start(.quick)
        try d.finish(.build, built, tree: "T1")
        try d.finish(.test, pass)
        try d.finish(.review, changes)
        XCTAssertEqual(d.run.handoff(for: d.run.stages.last!).findings.first?.file, "a.swift")
        try d.finish(.build, built, tree: "T2")
        try d.finish(.test, pass)
        XCTAssertEqual(d.run.step, .review)
        XCTAssertEqual(d.run.stages.last?.round, 2)
    }

    // MARK: Without the user

    func testAutoRunNeedsNobody() throws {
        var d = try start(.full, auto: true)
        try d.finish(.plan, planned)
        XCTAssertEqual(d.run.step, .build)
        XCTAssertTrue(d.run.planApproved)
        XCTAssertFalse(d.effects.contains { if case .needsUser = $0 { return true } else { return false } })
        try d.finish(.build, ["verdict": "BLOCKED", "questions": ["A or B?"]])
        XCTAssertEqual(d.run.stages.last?.note, PipelineRun.settledAlone)
        XCTAssertEqual(d.run.stages.last?.sessionID, "s2")
        try d.finish(.build, built, tree: "T1")
        try d.finish(.test, ["verdict": "NOT_TESTED"])
        XCTAssertEqual(d.run.step, .test, "one more try")
        try d.finish(.test, ["verdict": "NOT_TESTED"])
        XCTAssertEqual(d.run.step, .review)
        XCTAssertTrue(d.run.wentOn(without: .test), "and it says so at the end")
        XCTAssertFalse(d.run.log.contains { $0.text.hasPrefix("Waiting for you") })
        try d.finish(.review, green)
        try d.ready()
        XCTAssertEqual(d.run.state, .ready)
    }

    func testAnExplainedFindingGoesBackToReviewWithoutAnotherTest() throws {
        var d = try start(.quick, auto: true)
        try d.finish(.build, built, tree: "T1")
        try d.finish(.test, pass)
        try d.finish(.review, changes)
        try d.finish(.build, built)
        XCTAssertEqual(d.run.step, .review)
        XCTAssertEqual(d.run.roundsUsed(.test), 1)
    }

    func testAutoRunDoesNotRepeatChecksThatPassed() throws {
        for report: [String: Any] in [["verdict": "PASS", "checks": [check(true, scenario: "S1")]],
                                      ["verdict": "NOT_TESTED", "checks": [check(true, scenario: "S1")]]] {
            var d = try start(.full, auto: true)
            try d.finish(.plan, planned.merging(["scenarios": [["id": "S1", "title": "Login", "evidence": "simulator"]]]) { a, _ in a })
            try d.finish(.build, built, tree: "T1")
            try d.finish(.test, report)
            XCTAssertEqual(d.run.step, .review)
            XCTAssertEqual(d.run.roundsUsed(.test), 1)
            XCTAssertTrue(d.run.wentOn(without: .test), "the user still sees that it was not fully tested")
        }
    }

    func testPlanKeepsSlowChecksFew() throws {
        func plan(_ live: Int) throws -> PipelineReport {
            let scenarios = (0..<live).map { ["id": "L\($0)", "title": "t", "evidence": "simulator"] }
                + (0..<6).map { ["id": "U\($0)", "title": "t", "evidence": "unit"] }
            return try PipelineReport.parse(step: .plan, json: planned.merging(["summary": "s", "scenarios": scenarios]) { a, _ in a })
        }
        XCTAssertEqual(try plan(2).scenarios.count, 8)
        XCTAssertThrowsError(try PipelineReport.parse(step: .plan, json: planned.merging(["summary": "s", "scenarios": [["id": "S1", "title": "t", "evidence": "device"]]]) { a, _ in a })) {
            XCTAssertTrue($0.localizedDescription.contains("only simulators"), "nobody could ever prove it")
        }
        XCTAssertThrowsError(try plan(3)) { XCTAssertTrue($0.localizedDescription.contains("at most 2")) }
    }

    func testAutoRunStopsWhenItCannotGetFurther() throws {
        var blocked = try start(.quick, auto: true)
        for _ in 0..<2 { try blocked.finish(.build, ["verdict": "BLOCKED", "questions": ["?"]]) }
        XCTAssertEqual(blocked.run.gate?.kind, .blocked)
        XCTAssertEqual(blocked.effects, [.needsUser(blocked.run.gate!)])

        var rounds = try start(.quick, auto: true)
        for n in 1...6 { try rounds.finish(.build, built, tree: "T\(n)"); try rounds.finish(.test, failed) }
        XCTAssertEqual(rounds.run.gate?.kind, .limit)

        var crash = try start(.quick, auto: true)
        for _ in 0..<3 {
            XCTAssertEqual(crash.run.state, .running)
            try crash.launch()
            try crash.send(.ended(stage: crash.run.stages.last!.id, .init(tree: "T0", git: git, failure: "limit reached")))
        }
        XCTAssertEqual(crash.run.gate?.kind, .stageFailed)

        var commit = try start(.quick, auto: true)
        try commit.launch()
        commit.git.head = "h1"
        try commit.send(.report(stage: commit.run.stages.last!.id, PipelineReport.parse(step: .build, json: ["verdict": "DONE", "summary": "s"])))
        commit.tree = "T1"
        try commit.end()
        XCTAssertEqual(commit.run.gate?.kind, .gitChanged, "a commit nobody asked for is the user's to judge")
    }

    func testAutoRunRestoresOnlyItsOwnCopy() throws {
        var own = try start(.quick, auto: true)
        try own.finish(.build, built, tree: "T1")
        try own.finish(.test, pass, tree: "T1x")
        XCTAssertEqual(own.effects, [.restore(tree: "T1")])
        own.tree = "T1"
        XCTAssertEqual(try own.send(.session(stage: own.run.stages.last!.id, id: "late")), [], "restores once")
        try own.send(.restored(tree: "T1"))
        XCTAssertEqual(own.run.step, .review)

        var yours = try start(.quick, auto: true, copy: false)
        try yours.finish(.build, built, tree: "T1")
        try yours.finish(.test, pass, tree: "T1x")
        XCTAssertEqual(yours.run.step, .test, "the user's edits stay and are tested")
        XCTAssertFalse(yours.effects.contains(.restore(tree: "T1")))
    }

    func testLeavingSettlesTheOpenQuestion() throws {
        var d = try start(.full)
        try d.finish(.plan, planned)
        XCTAssertEqual(d.run.state, .waiting)
        try d.send(.setAuto(true))
        XCTAssertEqual(d.run.step, .build)
        var old = d.run
        old.auto = nil
        XCTAssertTrue(try JSONDecoder().decode(PipelineRun.self, from: JSONEncoder().encode(old)).isAuto)
    }

    // MARK: Limits

    func testSixTestRoundsThenAsks() throws {
        var d = try start(.quick)
        for n in 1...6 {
            try d.finish(.build, built, tree: "T\(n)")
            try d.finish(.test, failed)
        }
        XCTAssertEqual(d.run.gate?.kind, .limit)
        XCTAssertEqual(d.run.gate?.step, .test)
        XCTAssertThrowsError(try d.send(.accept))
        try d.send(.addRounds(2))
        XCTAssertEqual(d.run.testLimit, 8)
        for n in 7...8 {
            try d.finish(.build, built, tree: "T\(n)")
            try d.finish(.test, failed)
        }
        XCTAssertEqual(d.run.gate?.kind, .limit)
        try d.send(.skip(.test))
        XCTAssertEqual(d.run.step, .review)
    }

    func testThreeReviewRoundsThenAsksAndAcceptFinishes() throws {
        var d = try start(.quick)
        for n in 1...3 {
            try d.finish(.build, built, tree: "T\(n)")
            try d.finish(.test, pass)
            try d.finish(.review, changes)
        }
        XCTAssertEqual(d.run.gate?.kind, .limit)
        XCTAssertEqual(d.run.gate?.step, .review)
        var more = d
        try more.send(.addRounds(1))
        XCTAssertEqual(more.run.step, .build)
        XCTAssertEqual(more.run.reviewLimit, 4)
        try d.send(.accept)
        try d.ready()
        XCTAssertEqual(d.run.state, .ready)
    }

    func testTestLimitCountsForTheWholeRun() throws {
        var d = try start(.quick)
        for n in 1...5 {
            try d.finish(.build, built, tree: "T\(n)")
            try d.finish(.test, failed)
        }
        try d.finish(.build, built, tree: "T6")
        try d.finish(.test, pass)
        try d.finish(.review, changes)
        XCTAssertEqual(d.run.gate?.kind, .limit)
        XCTAssertEqual(d.run.gate?.step, .test)
    }

    func testRoundsAddedAfterAnEditOnlyRepeatTheCheck() throws {
        var d = try start(.quick)
        for n in 1...6 {
            try d.finish(.build, built, tree: "T\(n)")
            try d.finish(.test, n < 6 ? failed : pass)
        }
        try d.finish(.review, green)
        d.tree = "edited"
        try d.ready()
        XCTAssertEqual(d.run.gate?.kind, .limit)
        try d.send(.addRounds(1))
        XCTAssertEqual(d.run.step, .test, "nothing to fix, so no Build")
    }

    func testFailedReadySnapshotCanBeRetried() throws {
        var d = try start(.prototype)
        try d.finish(.plan, planned)
        try d.send(.approvePlan(file: plan))
        try d.finish(.build, built, tree: "T1")
        try d.send(.snapshot(tree: nil))
        XCTAssertEqual(d.run.gate?.actions, [.retry, .stop])
        XCTAssertEqual(try d.send(.retry(.ready)), [.checkReady])
        try d.ready()
        XCTAssertEqual(d.run.state, .ready)
    }

    // MARK: Checks before moving

    func testNoApprovalWithoutAPlanFile() throws {
        var d = try start(.full)
        d.plan = nil
        try d.finish(.plan, planned)
        XCTAssertEqual(d.run.gate?.kind, .missingOutput)
        XCTAssertThrowsError(try d.send(.approvePlan(file: plan)))
    }

    func testChangedPlanCannotBeApprovedAndChangesReuseTheSession() throws {
        var d = try start(.full)
        try d.finish(.plan, planned)
        XCTAssertThrowsError(try d.send(.approvePlan(file: PipelinePlanFile(path: plan.path, sha256: "other", bytes: 1))))
        XCTAssertThrowsError(try d.send(.approvePlan(file: nil)))
        try d.send(.requestPlanChanges("smaller"))
        XCTAssertEqual(d.run.step, .plan)
        XCTAssertEqual(d.run.stages.last?.note, "smaller")
        XCTAssertEqual(d.effects, [.launch(stage: d.run.stages.last!.id, session: "s1", message: nil)])
    }

    func testBuildWithoutChangesAsks() throws {
        var d = try start(.quick)
        try d.finish(.build, built)
        XCTAssertEqual(d.run.gate?.kind, .missingOutput)
        XCTAssertThrowsError(try d.send(.skip(.build)))
    }

    func testMissingReportNudgesOnceThenAsks() throws {
        var d = try start(.quick)
        try d.launch()
        try d.end()
        XCTAssertEqual(d.effects, [.nudge(stage: d.run.stages.last!.id)])
        XCTAssertEqual(d.run.state, .running)
        try d.launch()
        try d.end()
        XCTAssertEqual(d.run.gate?.kind, .missingReport)
        try d.send(.retry(.build))
        XCTAssertEqual(d.run.stages.last?.round, 1, "an attempt without a report uses no round")
    }

    func testTesterChangingCodeAsks() throws {
        var d = try start(.quick)
        try d.finish(.build, built, tree: "T1")
        try d.finish(.test, pass, tree: "T9")
        XCTAssertEqual(d.run.gate?.kind, .codeChanged)

        var restored = d
        XCTAssertEqual(try restored.send(.restoreChanges), [.restore(tree: "T1")])
        XCTAssertThrowsError(try restored.send(.restored(tree: "T9")))
        try restored.send(.restored(tree: "T1"))
        XCTAssertEqual(restored.run.step, .review, "the PASS was for this code")

        try d.send(.keepChanges)
        XCTAssertEqual(d.run.step, .test, "the kept code is tested again")
        XCTAssertNil(d.run.passTree)
    }

    func testCommitDuringAStageAsks() throws {
        var d = try start(.quick)
        try d.launch()
        try d.send(.report(stage: d.run.stages.last!.id, PipelineReport(step: .build, verdict: .done, summary: "s")))
        d.tree = "T1"
        d.git.head = "h1"
        try d.end()
        XCTAssertEqual(d.run.gate?.kind, .gitChanged)
        try d.send(.accept)
        XCTAssertEqual(d.run.step, .test)
    }

    func testPassWithoutProofIsNotTested() throws {
        var d = try start(.quick)
        try d.finish(.build, built, tree: "T1")
        try d.finish(.test, ["verdict": "PASS", "checks": [check(true, command: "lie")]])
        XCTAssertEqual(d.run.gate?.kind, .notTested)
        try d.send(.accept)
        XCTAssertEqual(d.run.step, .review)
        try d.finish(.review, green)
        try d.ready()
        XCTAssertEqual(d.run.state, .ready)
    }

    func testEvidenceBelowThePlanAsks() throws {
        var d = try start(.full)
        try d.finish(.plan, planned.merging(["scenarios": [["id": "S1", "title": "Login", "evidence": "simulator"]]]) { a, _ in a })
        try d.send(.approvePlan(file: plan))
        try d.finish(.build, built, tree: "T1")
        try d.finish(.test, ["verdict": "PASS", "checks": [check(true, scenario: "S1")]])
        XCTAssertEqual(d.run.gate?.kind, .weakEvidence)
        try d.send(.retry(.test))
        try d.finish(.test, ["verdict": "PASS", "checks": [["title": "c", "passed": true, "evidence": "device", "command": "x", "device_id": "D", "scenario": "S1"]]])
        XCTAssertEqual(d.run.step, .review)
    }

    func testReadyNeedsTheTestedCode() throws {
        var d = try start(.quick)
        try d.finish(.build, built, tree: "T1")
        try d.finish(.test, pass)
        try d.finish(.review, green)
        d.tree = "T2"
        try d.ready()
        XCTAssertEqual(d.run.step, .test)
        try d.finish(.test, pass)
        try d.finish(.review, green)
        try d.ready()
        XCTAssertEqual(d.run.state, .ready)
    }

    func testSkippedStagesNeedNoSnapshot() throws {
        var d = try start(.quick)
        try d.finish(.build, built, tree: "T1")
        try d.launch()
        let tester = d.run.stages.last!.id
        try d.send(.skip(.test))
        XCTAssertEqual(d.effects.first, .terminate(stage: tester), "the old agent goes first")
        try d.send(.skip(.review))
        try d.ready()
        XCTAssertEqual(d.run.state, .ready)
        XCTAssertEqual(d.run.skipped, [.test, .review])
    }

    // MARK: Stop, resume, questions

    func testStopAndResumeKeepSessionAndCard() throws {
        var d = try start(.full)
        try d.launch()
        let id = d.run.stages.last!.id
        XCTAssertEqual(try d.send(.stop), [.terminate(stage: id)])
        XCTAssertEqual(try d.send(.ended(stage: id, .init(tree: "T0", git: git))), [], "the killed process moves nothing")
        XCTAssertEqual(try d.send(.resume), [.launch(stage: id, session: "s1", message: nil)])
        try d.finish(.plan, planned)
        let gate = d.run.gate
        try d.send(.stop)
        XCTAssertThrowsError(try d.send(.approvePlan(file: plan)))
        try d.send(.resume)
        XCTAssertEqual(d.run.gate, gate)
        try d.send(.approvePlan(file: plan))
        XCTAssertEqual(d.run.step, .build)
    }

    func testOldStageCannotReport() throws {
        var d = try start(.quick)
        try d.launch()
        let old = d.run.stages.last!.id
        try d.send(.retry(.build))
        XCTAssertThrowsError(try d.send(.report(stage: old, PipelineReport(step: .build, verdict: .done, summary: "s"))))
        XCTAssertThrowsError(try d.send(.report(stage: d.run.stages.last!.id, PipelineReport(step: .test, verdict: .pass, summary: "s"))))
        var wrongRound = PipelineReport(step: .build, verdict: .done, summary: "s")
        wrongRound.round = 4
        XCTAssertThrowsError(try d.send(.report(stage: d.run.stages.last!.id, wrongRound)))
    }

    func testQuestionsAndBlocked() throws {
        var d = try start(.quick)
        try d.launch()
        let id = d.run.stages.last!.id
        try d.send(.question(stage: id, id: "q1", text: "Which?"))
        XCTAssertEqual(d.run.gate?.kind, .question)

        var restarted = d
        restarted.run = PipelineStore.recovered(d.run)
        XCTAssertEqual(restarted.run.state, .waiting, "the card survives a restart")
        try restarted.send(.answer("A"))
        guard case .launch(id, "s1", let message?) = restarted.effects.first else { return XCTFail("expected a resume with the answer") }
        XCTAssertTrue(message.contains("Which?") && message.contains("A"))

        XCTAssertEqual(try d.send(.answer("A")), [.answer(stage: id, questionID: "q1", text: "A")])
        try d.finish(.build, ["verdict": "BLOCKED", "questions": ["Key?"]])
        XCTAssertEqual(d.run.gate?.items, ["Key?"])
        try d.send(.answer("here"))
        XCTAssertEqual(d.run.stages.last?.note, "here")
    }

    // MARK: Reports

    func testReportErrorsTellTheAgentWhatToDo() throws {
        func message(_ step: PipelineStep, _ json: [String: Any]) -> String {
            do { _ = try PipelineReport.parse(step: step, json: json); return "" } catch { return error.localizedDescription }
        }
        XCTAssertTrue(message(.test, [:]).contains("PASS, FAIL, NOT_TESTED"))
        XCTAssertTrue(message(.build, ["verdict": "PASS", "summary": "s"]).contains("DONE, BLOCKED"))
        XCTAssertTrue(message(.build, ["verdict": "DONE"]).contains("summary"))
        XCTAssertTrue(message(.build, ["verdict": "BLOCKED", "summary": "s"]).contains("questions"))
        XCTAssertTrue(message(.plan, ["verdict": "DONE", "summary": "s", "plan_markdown": "  "]).contains("plan_markdown"))
        XCTAssertTrue(message(.test, ["verdict": "PASS", "summary": "s"]).contains("NOT_TESTED"))
        XCTAssertTrue(message(.test, ["verdict": "PASS", "summary": "s", "checks": [check(false)]]).contains("FAIL"))
        XCTAssertTrue(message(.test, ["verdict": "PASS", "summary": "s", "checks": [["title": "c", "passed": true, "evidence": "device", "command": "x"]]]).contains("device_id"))
        XCTAssertTrue(message(.test, ["verdict": "PASS", "summary": "s", "checks": [["title": "c", "passed": true, "evidence": "unconfirmed", "command": "x"]]]).contains("unit, simulator, device"))
        XCTAssertTrue(message(.review, ["verdict": "CHANGES", "summary": "s"]).contains("findings"))
        XCTAssertTrue(message(.review, changes.merging(["verdict": "GREEN", "summary": "s"]) { _, b in b }).contains("follow_ups"))
    }

    // MARK: Store

    private func tempDir() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pipeline-tests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testStoreRoundTripAndRecovery() throws {
        let store = PipelineStore(directory: try tempDir())
        var d = try start(.full)
        try d.finish(.plan, planned)
        try store.save(d.run)
        XCTAssertEqual(try store.load(d.run.id), d.run, "a waiting card loads as it was")

        try d.send(.approvePlan(file: plan))
        try d.launch()
        try store.save(d.run)
        var loaded = try store.load(d.run.id)
        XCTAssertEqual(loaded.state, .interrupted)
        XCTAssertEqual(loaded.stages.last?.state, .interrupted)
        XCTAssertEqual(loaded.stages.last?.pid, 42)
        let resumed = try PipelineMachine.apply(.resume, to: loaded)
        XCTAssertEqual(resumed.effects, [.launch(stage: loaded.stages.last!.id, session: "s2", message: nil)])

        // A report that came in just before the crash is not asked for again.
        try d.send(.report(stage: d.run.stages.last!.id, PipelineReport(step: .build, verdict: .done, summary: "s")))
        try store.save(d.run)
        loaded = try store.load(d.run.id)
        XCTAssertEqual(try PipelineMachine.apply(.resume, to: loaded).effects, [.observe(stage: loaded.stages.last!.id)])

        var newer = d.run
        newer.version = 99
        try store.save(newer)
        XCTAssertThrowsError(try store.load(newer.id))
        XCTAssertTrue(store.loadAll().isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.file(newer.id).path))
    }

    func testModelsAreSaved() throws {
        let store = PipelineStore(directory: try tempDir())
        let run = PipelineRun(title: "t", brief: "b", kind: .quick, project: "/p", worktree: "/w", models: ["test": "sonnet"])
        try store.save(run)
        XCTAssertEqual(try store.load(run.id).models, ["test": "sonnet"])
    }

    /// The runner confirms checks on the stored report, just before `.ended`.
    func testChecksConfirmedAfterTheReportCount() throws {
        var d = try start(.quick)
        try d.finish(.build, built, tree: "T1")
        try d.launch()
        let i = d.run.stages.count - 1
        try d.send(.report(stage: d.run.stages[i].id, PipelineReport.parse(step: .test, json: pass.merging(["summary": "s"]) { a, _ in a })))
        d.run.stages[i].report?.confirm { _ in true }
        try d.end()
        XCTAssertEqual(d.run.step, .review)
    }

    func testPlanFiles() throws {
        let store = PipelineStore(directory: try tempDir())
        let id = UUID()
        let first = try store.writePlan("# One", run: id)
        let second = try store.writePlan("# Two", run: id)
        XCTAssertTrue(first.path.hasSuffix("plan-v1.md") && second.path.hasSuffix("plan-v2.md"))
        XCTAssertEqual(PipelinePlanFile.check(URL(fileURLWithPath: first.path)), first)
        XCTAssertThrowsError(try store.writePlan(" \n", run: id))
        XCTAssertNil(PipelinePlanFile.check(store.folder(id).appendingPathComponent("nope.md")))
    }

    // MARK: Snapshots

    func testSnapshotSeesEverythingAndTouchesNothing() throws {
        let dir = try tempDir().path
        func sh(_ args: String...) { XCTAssertTrue(Git.run(["-c", "user.name=t", "-c", "user.email=t@t"] + args, in: dir).ok, args.joined(separator: " ")) }
        func write(_ name: String, _ text: String) throws { try text.write(toFile: dir + "/" + name, atomically: true, encoding: .utf8) }
        sh("init", "-q")
        try write(".gitignore", "ignored\n")
        try write("a.txt", "a")
        try write("gone.txt", "g")
        sh("add", "-A")
        sh("commit", "-qm", "one")
        let base = try PipelineSnapshot.tree(in: dir)
        let state = try PipelineSnapshot.gitState(in: dir)
        XCTAssertNotNil(state.head)

        try write("a.txt", "changed")
        try write("new file é.txt", "n")
        try write("ignored", "i")
        try FileManager.default.removeItem(atPath: dir + "/gone.txt")
        let status = Git.run(["status", "--porcelain"], in: dir).out
        let after = try PipelineSnapshot.tree(in: dir)
        XCTAssertEqual(Git.run(["status", "--porcelain"], in: dir).out, status, "the user's index is untouched")
        XCTAssertEqual(try PipelineSnapshot.gitState(in: dir), state)
        let changes = try PipelineSnapshot.changes(from: base, to: after, in: dir)
        XCTAssertEqual(Set(changes.map { $0.kind.rawValue + " " + $0.path }), ["M a.txt", "A new file é.txt", "D gone.txt"])
        XCTAssertTrue(try PipelineSnapshot.patch(from: base, to: after, in: dir).contains("+changed"))

        XCTAssertEqual(try PipelineSnapshot.restore(base, in: dir), base)
        XCTAssertEqual(try String(contentsOfFile: dir + "/a.txt", encoding: .utf8), "a")
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir + "/ignored"))

        try write("a.txt", "again")
        sh("commit", "-qam", "two")
        XCTAssertFalse(try PipelineSnapshot.gitState(in: dir).sameHead(as: state))
        XCTAssertThrowsError(try PipelineSnapshot.tree(in: NSTemporaryDirectory()))
    }
}
