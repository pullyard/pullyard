import StackNotesKit
import XCTest
@testable import PullYard

@MainActor
final class PipelinePolicyTests: XCTestCase {
    private var folder: URL!
    private var place: PipelineStagePlace { PipelineStagePlace(worktree: folder.appendingPathComponent("repo").path, scratch: folder.appendingPathComponent("scratch").path) }

    override func setUpWithError() throws {
        folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("pipeline-" + UUID().uuidString)
        try FileManager.default.createDirectory(atPath: place.worktree, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: place.scratch, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    private func denied(_ role: PipelineAgentRole, _ tool: String, _ input: [String: Any]) -> Bool {
        PipelineRolePolicy.decide(role, tool: tool, input: input, cwd: place.worktree, place: place).isDenied
    }

    private func bash(_ command: String, _ role: PipelineAgentRole = .build) -> Bool { denied(role, "Bash", ["command": command]) }

    // MARK: Tools

    func testOnlyBuilderMayEditAndOnlyItsWorktree() {
        let inside = ["file_path": place.worktree + "/Sources/New/A.swift"]
        for role in [PipelineAgentRole.plan, .test, .review] {
            for tool in ["Edit", "Write", "MultiEdit", "NotebookEdit"] { XCTAssertTrue(denied(role, tool, inside), "\(role) \(tool)") }
        }
        XCTAssertFalse(denied(.build, "Write", inside))
        XCTAssertFalse(denied(.build, "Write", ["file_path": "relative.swift"]))
        XCTAssertFalse(denied(.build, "Write", ["file_path": place.scratch + "/note.txt"]))
        for path in ["/tmp/x", place.worktree + "/../other/x", place.worktree + "-2/x", place.worktree + "/.git/config", place.worktree + "/.GIT", place.worktree + "/.claude/settings.local.json"] {
            XCTAssertTrue(denied(.build, "Write", ["file_path": path]), path)
        }
    }

    func testSymlinkDoesNotLeadOutOfTheWorktree() throws {
        try FileManager.default.createSymbolicLink(atPath: place.worktree + "/out", withDestinationPath: "/usr/local")
        try FileManager.default.createSymbolicLink(atPath: place.worktree + "/dangling", withDestinationPath: folder.path + "/nothing")
        XCTAssertTrue(denied(.build, "Write", ["file_path": place.worktree + "/out/x"]))
        XCTAssertTrue(denied(.build, "Write", ["file_path": place.worktree + "/dangling"]))
    }

    func testUnknownToolsSubagentsAndOtherServersAreRefused() {
        for role in PipelineAgentRole.allCases {
            for tool in ["Agent", "Task", "Workflow", "Monitor", "mcp__slack__send", "Whatever"] { XCTAssertTrue(denied(role, tool, [:]), tool) }
            XCTAssertEqual(PipelineRolePolicy.decide(role, tool: "mcp__pullyard__submit_stage_report", input: [:], cwd: nil, place: place), .allow)
            XCTAssertEqual(PipelineRolePolicy.decide(role, tool: "AskUserQuestion", input: [:], cwd: nil, place: place), .pass)
        }
        XCTAssertTrue(denied(.plan, "Bash", ["command": "ls"]))
        XCTAssertTrue(denied(.review, "Bash", ["command": "ls"]))
    }

    func testPackageSourcesAreReadWithoutAskingButNothingAroundThem() throws {
        let home = folder.appendingPathComponent("home").path, project = folder.appendingPathComponent("app").path
        let place = PipelineStagePlace(worktree: project + "/.claude/worktrees/t", scratch: folder.path + "/scratch")
        for dir in [home + "/.pub-cache/hosted/p", home + "/.ssh", project + "/web/node_modules/x", place.worktree] { try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true) }
        try FileManager.default.createSymbolicLink(atPath: home + "/.pub-cache/hosted/p/link", withDestinationPath: home + "/.ssh")
        func free(_ tool: String, _ input: [String: Any]) -> Bool { PipelinePackageCaches.covers(tool: tool, input: input, cwd: place.worktree, place: place, home: home) }
        XCTAssertTrue(free("Read", ["file_path": home + "/.pub-cache/hosted/p/a.dart"]))
        XCTAssertTrue(free("Read", ["file_path": "~/.gradle/caches/x.jar"]))
        XCTAssertTrue(free("Grep", ["path": home + "/.pub-cache/hosted/p", "pattern": "../x", "glob": "*.{kt,dart}"]))
        XCTAssertTrue(free("Glob", ["path": home + "/.pub-cache/hosted", "pattern": "**/*.dart"]))
        XCTAssertTrue(free("Glob", ["path": home + "/.pub-cache", "pattern": "**/ve_sdk_flutter*/pubspec.yaml"]))
        XCTAssertFalse(free("Glob", ["path": home, "pattern": "**/*"]))
        XCTAssertFalse(free("Glob", ["path": home + "/.ssh", "pattern": "*"]))
        XCTAssertTrue(free("Grep", ["path": home + "/.pub-cache", "pattern": "x"]))
        XCTAssertFalse(free("Grep", ["path": home + "/.gradle", "pattern": "x"]))
        try Data("{}".utf8).write(to: URL(fileURLWithPath: home + "/.pub-cache/credentials.json"))
        XCTAssertFalse(free("Grep", ["path": home + "/.pub-cache", "pattern": "x"]), "would show the sign-in file")
        XCTAssertTrue(free("Read", ["file_path": project + "/web/node_modules/x/index.js"]))
        for path in ["/.ssh/id_rsa", "/.pub-cache/credentials.json", "/.gradle/gradle.properties", "/.cargo/credentials.toml", "/.pub-cache/hosted/../credentials.json",
                     "/.pub-cache/hosted/p/link/id_rsa", "/.pub-cache/hosted/p/.env", "/.pub-cache/hosted-2/x"] { XCTAssertFalse(free("Read", ["file_path": home + path]), path) }
        XCTAssertFalse(free("Read", ["file_path": project + "/.env"]))
        XCTAssertFalse(free("Glob", ["path": home + "/.pub-cache/hosted", "pattern": "../../.ssh/*"]))
        XCTAssertFalse(free("Grep", ["path": home + "/.pub-cache/hosted", "pattern": "x", "glob": "../**"]))
        XCTAssertFalse(free("Grep", ["pattern": "x"]))
        XCTAssertFalse(free("Write", ["file_path": home + "/.pub-cache/hosted/p/a.dart"]))
        XCTAssertTrue(denied(.build, "Write", ["file_path": NSHomeDirectory() + "/.pub-cache/hosted/p/a.dart"]))
    }

    /// Off by default, like the other live tests.
    func testLivePlannerReadsPackagesWithoutAsking() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let helper = env["PULLYARD_PIPELINE_LIVE"], env[AgentSocket.pathOverrideKey] != nil else { throw XCTSkip("live agent test is off") }
        try repo()
        JiraAgentBridge.start()
        let hosted = NSHomeDirectory() + "/.pub-cache/hosted/pub.dev"
        let package = try XCTUnwrap(FileManager.default.contentsOfDirectory(atPath: hosted).first { FileManager.default.fileExists(atPath: hosted + "/" + $0 + "/pubspec.yaml") })
        let outside = folder.appendingPathComponent("outside.txt").path
        try Data("x".utf8).write(to: URL(fileURLWithPath: outside))
        let token = UUID().uuidString
        var done = false
        PipelineAgentRegistry.shared.register(token: token, role: .plan, place: place, onDenied: { _, _ in }) { _ in done = true; return nil }
        let chat = ChatSession(folder: place.worktree, configDir: nil)
        chat.ledger = nil
        chat.launchPolicy = try PipelineRolePolicy.launch(role: .plan, token: token, place: place, guardFolder: folder.appendingPathComponent("guard"), helper: helper)
        chat.start(model: "haiku", effort: nil, mode: nil, initialPrompt: "Do each step once, in order: 1) Read \(hosted)/\(package)/pubspec.yaml 2) Grep for name in \(hosted)/\(package) 3) Glob with path \(NSHomeDirectory())/.pub-cache and pattern **/\(package)*/pubspec.yaml 4) Read \(outside). Then call submit_stage_report with verdict DONE, a one-line plan and one scenario.")
        var asked: [String] = []
        for _ in 0..<160 where !done && chat.lastError == nil {
            for p in chat.pendingPermissions where !p.resolved {
                asked.append((p.input["file_path"] ?? p.input["path"]) as? String ?? p.toolName)
                XCTAssertTrue(p.suggestions.isEmpty)
                chat.respond(p, allow: true)
            }
            try await Task.sleep(nanoseconds: 250_000_000)
        }
        for case .tool(let c) in chat.items { print("LIVE tool", c.name, c.string("file_path") ?? c.string("path") ?? "") }
        print("LIVE asked", asked, chat.lastError ?? "-")
        XCTAssertTrue(done)
        XCTAssertFalse(asked.contains { $0.contains(".pub-cache") })
        XCTAssertTrue(asked.contains { $0.hasSuffix("outside.txt") }, "everything else is still asked")
        chat.stop()
        PipelineAgentRegistry.shared.revoke(token)
        try await Task.sleep(nanoseconds: 1_000_000_000)
    }

    // MARK: Bash

    func testHistoryAndServerCommandsAreRefused() {
        for command in ["git commit -am x", "git -C /x commit -m y", "cd a && git push origin HEAD", "bash -c \"git commit --no-verify\"", "g\"i\"t commit",
                        "/usr/bin/git push", "echo a | xargs git commit -m", "git -c core.hooksPath=/dev/null commit", "GIT_CONFIG_COUNT=0 git commit",
                        "git -c alias.z=push z", "git checkout main", "sh -c 'git checkout main'", "git switch -c a", "git branch new", "git stash", "git tag v1", "git worktree add ../b",
                        "git config user.name x", "git \\\ncommit", "gh pr create", "/opt/homebrew/bin/gh api /user", "env X=1 glab mr create", "$(gh auth token)",
                        "claude -p hi", "pullyard-mcp --pipeline-stage x", "env -u GIT_CONFIG_COUNT make"] {
            XCTAssertTrue(bash(command), command)
        }
    }

    func testOrdinaryCommandsPass() {
        for command in ["swift test --filter A", "git status --short", "git diff HEAD --stat | head", "git log --oneline -5", "git branch --show-current", "git remote -v",
                        "grep -rn git lib", "flutter test", "ls && git show HEAD:a.txt", "rm -rf build", "cat .github/workflows/ci.yml", "npm run build > out.log 2>&1"] {
            XCTAssertFalse(bash(command), command)
            XCTAssertFalse(bash(command, .test), command)
        }
        for command in ["git checkout -- a.txt", "git restore a.txt", "git add -N new.txt"] {
            XCTAssertFalse(bash(command), command)
            XCTAssertTrue(bash(command, .test), command)
        }
    }

    func testOnlyTheTesterRunsTheAppAndNotForEver() throws {
        let driving = ["cd \"$W/r2\"; export PATH=\"$HOME/.maestro/bin:$PATH\"; maestro --device A test a.yaml", "xcrun simctl boot A", "U=$(cat u); xcrun simctl install $U a.app", "flutter run -d A",
                       "adb -s emulator-5554 shell input tap 1 2", "~/.maestro/bin/maestro hierarchy", "xcrun simctl io A screenshot a.png"]
        for command in driving { XCTAssertTrue(PipelineAppDriving.drives(command), command) }
        for command in ["xcrun simctl list devices", "xcrun simctl delete A", "xcrun simctl shutdown A", "flutter test test/a_test.dart", "flutter build ios --simulator", "grep -rn maestro .", "cat .maestro/a.yaml", "adb devices"] {
            XCTAssertFalse(PipelineAppDriving.drives(command), command)
        }
        var place = place
        func builder() -> Bool { PipelineRolePolicy.decide(.build, tool: "Bash", input: ["command": driving[0]], cwd: nil, place: place).isDenied }
        XCTAssertFalse(builder(), "a prototype has no Tester")
        place.testerFollows = true
        XCTAssertTrue(builder())

        let registry = PipelineAgentRegistry()
        var time = Date()
        registry.now = { time }
        registry.register(token: "t", role: .test, place: place) { _ in nil }
        func ask(_ command: String) throws -> String? {
            registry.answer("pipeline_tool_check", stage: "t", args: try JSONSerialization.data(withJSONObject: ["tool_name": "Bash", "tool_input": ["command": command]]))?["decision"] as? String
        }
        XCTAssertEqual(try ask("xcrun simctl boot A"), "pass")
        time += 20 * 60
        XCTAssertEqual(try ask(driving[0]), "pass", "the build before it doesn't count")
        time += 9 * 60
        XCTAssertEqual(try ask(driving[0]), "pass")
        time += 2 * 60
        XCTAssertEqual(try ask(driving[0]), "deny")
        XCTAssertEqual(try ask("xcrun simctl delete A"), "pass", "tidying up stays possible")
        registry.register(token: "t", role: .test, place: place) { _ in nil }
        for wait in [15, 9] {
            XCTAssertEqual(try ask("tool/run_maestro.sh a.yaml"), "pass", "the first run may build")
            time += TimeInterval(wait * 60)
        }
        time += 2 * 60
        XCTAssertEqual(try ask("tool/run_maestro.sh a.yaml"), "deny")
    }

    func testFullCheckIsRefusedWhenCIRunsIt() throws {
        let root = place.worktree
        try FileManager.default.createDirectory(atPath: root + "/.github/workflows", withIntermediateDirectories: true)
        func write(_ name: String, _ text: String) throws { try Data(text.utf8).write(to: URL(fileURLWithPath: root + "/" + name)) }
        try write("pubspec.yaml", """
        name: app
        melos:
          scripts:
            analyze:
              run: pnpm --silent exec tsx scripts/verify.ts --only analyze
            test:
              description: Unit tests: all
              run: pnpm --silent exec tsx scripts/verify.ts --only test
            # The gate
            verify:
              description: Everything
              run: pnpm --silent exec tsx scripts/verify.ts
            verify:quick:
              run: pnpm --silent exec tsx scripts/verify.ts --only analyze,format
            build: dart run build_runner build
        flutter:
          uses-material-design: true
        """)
        XCTAssertFalse(bash("melos run verify"), "no CI known, so nobody else would run it")
        try write(".github/workflows/verify.yml", "on:\n  pull_request:\njobs:\n  verify:\n")
        for command in ["melos run verify", "export PATH=\"$HOME/.pub-cache/bin:$PATH\"; melos run verify > \"/a b/v.log\" 2>&1; echo \"exit $?\"",
                        "cd \(root); pnpm --silent exec tsx scripts/verify.ts > \"$W/v.log\" 2>&1", "npx tsx ./scripts/verify.ts", "dart run melos run verify", "VERIFY_SLOTS=3 melos verify",
                        "melos run test", "tsx scripts/verify.ts --only scripts,analyze,test", "bash -c 'melos run verify'", "flutter test", "fvm flutter test --reporter silent", "flutter test test"] {
            XCTAssertTrue(bash(command), command)
            XCTAssertTrue(bash(command, .test), command)
        }
        for command in ["melos run verify:quick", "melos run analyze", "tsx scripts/verify.ts --only analyze,format", "cat scripts/verify.ts", "grep -n verify pubspec.yaml", "sed -n 1,40p scripts/verify.ts",
                        "flutter test test/a_test.dart", "flutter test test/features/stories", "flutter test --plain-name x", "cd packages/api && dart test", "melos run build", "flutter build ios", "echo melos run verify", "flutter test $FILES"] {
            XCTAssertFalse(bash(command), command)
        }
    }

    // MARK: Launch

    private func repo() throws {
        for args in [["init", "-q"], ["config", "user.email", "a@b.c"], ["config", "user.name", "T"], ["commit", "-q", "--allow-empty", "-m", "first"]] {
            XCTAssertTrue(Git.run(args, in: place.worktree).ok, args.joined(separator: " "))
        }
    }

    func testLaunchArguments() throws {
        try repo()
        for role in PipelineAgentRole.allCases {
            let policy = try PipelineRolePolicy.launch(role: role, token: "tok", place: place, guardFolder: folder.appendingPathComponent("guard"), helper: "/a b/pullyard-mcp", socket: "/tmp/s")
            XCTAssertEqual(policy.permissionMode, role == .build || role == .test ? "auto" : "default")
            XCTAssertFalse(policy.unattended)
            let alone = try PipelineRolePolicy.launch(role: role, token: "t", place: place, guardFolder: folder.appendingPathComponent("guard2"), helper: "/x/pullyard-mcp", unattended: true)
            XCTAssertEqual(alone.permissionMode, "auto")
            XCTAssertTrue(alone.unattended)
            XCTAssertEqual(alone.args.firstIndex(of: "--tools").map { alone.args[$0 + 1] }, role.tools.joined(separator: ","), "no more rights than before")
            func value(_ flag: String) throws -> String { policy.args[try XCTUnwrap(policy.args.firstIndex(of: flag)) + 1] }
            XCTAssertEqual(try value("--tools").contains("Edit"), role == .build)
            XCTAssertEqual(try value("--tools").contains("Bash"), role == .build || role == .test)
            XCTAssertTrue(policy.args.contains("--strict-mcp-config"))
            XCTAssertTrue(try value("--mcp-config").contains("--pipeline-stage"))
            let settings = try value("--settings")
            XCTAssertTrue(settings.contains(#""onFailure":"block""#))
            XCTAssertTrue(settings.contains("'/a b/pullyard-mcp' '--pipeline-hook' 'tok'"))
        }
        XCTAssertTrue(PipelineRolePolicy.supports(cli: "2.1.355 (Claude Code)"))
        XCTAssertTrue(PipelineRolePolicy.supports(cli: "2.1.295"))
        XCTAssertFalse(PipelineRolePolicy.supports(cli: "2.1.99"))
        XCTAssertFalse(PipelineRolePolicy.supports(cli: ""))
    }

    func testGitGuardBlocksThisRepositoryOnly() throws {
        try repo()
        let env = try PipelineGitGuard.environment(worktree: place.worktree, folder: folder.appendingPathComponent("guard"))
        try Data("x".utf8).write(to: URL(fileURLWithPath: place.worktree + "/new.txt"))
        let head = Git.run(["rev-parse", "HEAD"], in: place.worktree).out
        XCTAssertTrue(Git.run(["add", "-A"], in: place.worktree, env: env).ok)
        for args in [["commit", "-q", "--no-verify", "-m", "x"], ["branch", "b"], ["tag", "t"], ["stash"]] {
            let r = Git.run(args, in: place.worktree, env: env, mergeStderr: true)
            XCTAssertFalse(r.ok, args[0])
            XCTAssertTrue(r.out.contains("PullYard"), r.out)
        }
        XCTAssertEqual(Git.run(["rev-parse", "HEAD"], in: place.worktree).out, head)
        XCTAssertTrue(Git.run(["diff", "HEAD", "--stat"], in: place.worktree, env: env).out.contains("new.txt"))

        let bare = folder.appendingPathComponent("remote.git").path
        XCTAssertTrue(Git.run(["init", "-q", "--bare", bare], in: folder.path).ok)
        XCTAssertFalse(Git.run(["push", bare, "HEAD:refs/heads/x"], in: place.worktree, env: env).ok)
        XCTAssertEqual(Git.run(["for-each-ref"], in: bare).out, "")

        // A build may still clone packages and commit in its own repositories.
        let clone = folder.appendingPathComponent("package").path
        let cloned = Git.run(["clone", "-q", place.worktree, clone], in: folder.path, env: env, mergeStderr: true)
        XCTAssertTrue(cloned.ok, cloned.out)

        // A linked worktree shares the refs, so it is guarded too.
        let linked = folder.appendingPathComponent("linked").path
        XCTAssertTrue(Git.run(["worktree", "add", "-q", "-b", "side", linked], in: place.worktree).ok)
        let linkedEnv = try PipelineGitGuard.environment(worktree: linked, folder: folder.appendingPathComponent("guard"))
        XCTAssertFalse(Git.run(["commit", "-q", "--allow-empty", "-m", "x"], in: linked, env: linkedEnv).ok)
    }

    // MARK: Channel

    private func data(_ o: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: o) }

    func testReportGoesThroughOnceAndEndsTheStage() throws {
        let registry = PipelineAgentRegistry()
        var got: [String] = []
        let token = "stage-1"
        registry.register(token: token, role: .test, place: place) { report in
            guard report["checks"] != nil else { return "checks is missing." }
            got.append(report["verdict"] as? String ?? "")
            return nil
        }
        func send(_ report: [String: Any]) throws -> [String: Any] { try XCTUnwrap(registry.answer("submit_stage_report", stage: token, args: data(report))) }
        XCTAssertEqual(try send(["verdict": "DONE", "summary": "x"])["error"] as? Bool, true)
        XCTAssertEqual(try send(["verdict": "PASS", "summary": " "])["error"] as? Bool, true)
        XCTAssertEqual(try send(["verdict": "PASS", "summary": "x"])["text"] as? String, "checks is missing.")
        XCTAssertNil(try send(["verdict": "PASS", "summary": "x", "checks": []])["error"])
        XCTAssertEqual(try send(["verdict": "FAIL", "summary": "x", "checks": []])["error"] as? Bool, true)
        XCTAssertEqual(got, ["PASS"])
        let after = registry.answer("pipeline_tool_check", stage: token, args: try data(["tool_name": "Read"]))
        XCTAssertEqual(after?["decision"] as? String, "deny")
    }

    func testUnknownAndRevokedTokensAreRefused() throws {
        let registry = PipelineAgentRegistry()
        let token = "stage-2"
        registry.register(token: token, role: .build, place: place) { _ in nil }
        let check = try data(["tool_name": "Read", "tool_input": ["file_path": "a"]])
        XCTAssertEqual(registry.answer("pipeline_tool_check", stage: token, args: check)?["decision"] as? String, "pass")
        XCTAssertNil(registry.answer("jira_search", stage: token, args: check))
        registry.revoke(token)
        for tool in ["pipeline_tool_check", "submit_stage_report", "jira_search"] {
            XCTAssertEqual(registry.answer(tool, stage: token, args: check)?["error"] as? Bool, true, tool)
        }
    }

    func testHookFailsClosed() throws {
        let event = try data(["tool_name": "Bash", "tool_input": ["command": "ls"], "cwd": "/x"])
        func output(_ input: Data, _ reply: [String: Any]?) -> String { PipelineHelper.hookOutput(input: input, token: "t") { _ in reply }.map { String(decoding: $0, as: UTF8.self) } ?? "" }
        XCTAssertTrue(output(event, nil).contains(#""permissionDecision":"deny""#))
        XCTAssertTrue(output(Data("junk".utf8), ["decision": "pass"]).contains("deny"))
        XCTAssertTrue(output(event, ["decision": "nonsense"]).contains("deny"))
        XCTAssertTrue(output(event, ["decision": "allow"]).contains("allow"))
        XCTAssertEqual(output(event, ["decision": "pass"]), "")
    }

    func testStageServerOffersOnlyReportAndJira() throws {
        let server = PipelineHelper.StageServer(token: "t", role: "review") { message in ["text": "sent \(message["stage"] as? String ?? "") \(message["tool"] as? String ?? "")"] }
        let list = try XCTUnwrap((server.handle(["id": 1, "method": "tools/list"])?["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        XCTAssertEqual(Set(list.compactMap { $0["name"] as? String }), ["submit_stage_report", "jira_list_sites", "jira_get_issue", "jira_search"])
        func call(_ name: String) -> String { String(describing: server.handle(["id": 1, "method": "tools/call", "params": ["name": name]]) ?? [:]) }
        XCTAssertTrue(call("submit_stage_report").contains("sent t submit_stage_report"))
        XCTAssertTrue(call("add_stack_note").contains("Unknown tool"))
        XCTAssertTrue(call("pipeline_tool_check").contains("Unknown tool"))
    }

    // MARK: Report schema

    func testVerdictsMatchTheEngine() {
        XCTAssertEqual(Set(PipelineHelper.verdicts.keys), Set(PipelineAgentRole.allCases.map(\.rawValue)))
        for role in PipelineAgentRole.allCases {
            XCTAssertEqual(role.verdicts, PipelineStep(rawValue: role.rawValue).map(PipelineReport.Verdict.allowed)?.map(\.rawValue), role.rawValue)
        }
    }

    private func schema(_ role: PipelineAgentRole) throws -> [String: Any] {
        let tool = try XCTUnwrap(PipelineHelper.StageServer.tools(role: role.rawValue).first { $0["name"] as? String == PipelineHelper.reportTool })
        return try XCTUnwrap(tool["inputSchema"] as? [String: Any])
    }

    /// A value for every field the schema lists (or only the required ones), and nothing else.
    private func sample(_ schema: [String: Any], onlyRequired: Bool) throws -> Any {
        if let choices = schema["enum"] as? [String] { return try XCTUnwrap(choices.first) }
        switch schema["type"] as? String {
        case "object":
            let required = schema["required"] as? [String] ?? []
            let props = try XCTUnwrap(schema["properties"] as? [String: [String: Any]])
            XCTAssertTrue(Set(required).isSubset(of: props.keys))
            return try props.filter { !onlyRequired || required.contains($0.key) }.mapValues { try sample($0, onlyRequired: onlyRequired) }
        case "array": return [try sample(try XCTUnwrap(schema["items"] as? [String: Any]), onlyRequired: onlyRequired)]
        case "integer": return 2
        case "boolean": return true
        default: return "text"
        }
    }

    func testReportsBuiltFromTheSchemaAreAcceptedByTheEngine() throws {
        for role in PipelineAgentRole.allCases {
            let step = try XCTUnwrap(PipelineStep(rawValue: role.rawValue))
            for onlyRequired in [true, false] {
                var json = try XCTUnwrap(try sample(try schema(role), onlyRequired: onlyRequired) as? [String: Any])
                if role == .review { json["verdict"] = "CHANGES" }
                // Through JSON, the way a report really arrives.
                json = try XCTUnwrap(JSONSerialization.jsonObject(with: data(json)) as? [String: Any])
                let report = try PipelineReport.parse(step: step, json: json)
                XCTAssertEqual(report.summary, "text")
                XCTAssertEqual(report.round, onlyRequired ? nil : 2)
                XCTAssertEqual(report.followUps, onlyRequired ? [] : ["text"])
                XCTAssertEqual(report.questions, onlyRequired ? [] : ["text"])
                switch role {
                case .plan:
                    XCTAssertEqual(report.planMarkdown, "text")
                    XCTAssertEqual(report.scenarios, [.init(id: "text", title: "text", evidence: .unit)])
                case .test:
                    XCTAssertEqual(report.checks.map(\.passed), [true])
                    XCTAssertEqual(report.checks.first?.scenario, onlyRequired ? nil : "text")
                    XCTAssertEqual(report.checks.first?.deviceID, onlyRequired ? nil : "text")
                case .review:
                    XCTAssertEqual(report.findings.first?.detail, "text")
                case .build: break
                }
            }
        }
        XCTAssertEqual(PipelineHelper.evidence, [PipelineEvidence.unit, .simulator, .device].map(\.rawValue))
    }

    // MARK: Chat

    func testPolicyCannotBeLoosenedFromTheChat() throws {
        let chat = ChatSession(folder: folder.path, configDir: nil)
        chat.permissionMode = "default"
        chat.extraEnv = ["GIT_CONFIG_COUNT": "0"]
        chat.launchPolicy = ChatLaunchPolicy(permissionMode: "default", args: [], env: ["GIT_CONFIG_COUNT": "8"])
        chat.setPermissionMode("bypassPermissions")
        XCTAssertEqual(chat.permissionMode, "default")
        XCTAssertEqual(chat.processEnvironment(bin: "/x/claude")["GIT_CONFIG_COUNT"], "8")
        var sent: [String: Any] = [:]
        chat.transport = { sent = $0; return true }
        let always = PermissionSuggestion(raw: ["type": "setMode", "mode": "bypassPermissions"], label: "")
        let request = PermissionRequest(id: "1", toolName: "Bash", input: [:], description: nil, blockedPath: nil, suggestions: [always], toolUseId: nil)
        chat.respond(request, allow: true, always: always)
        XCTAssertFalse(String(describing: sent).contains("updatedPermissions"))
        chat.launchPolicy = nil
        chat.setPermissionMode("plan")
        XCTAssertEqual(chat.permissionMode, "plan")
    }

    /// A real Haiku agent. Off by default: set PULLYARD_PIPELINE_LIVE to the pullyard-mcp path and
    /// PULLYARD_AGENT_SOCKET to a socket of its own.
    func testLiveAgentIsHeldToItsRole() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let helper = env["PULLYARD_PIPELINE_LIVE"], env[AgentSocket.pathOverrideKey] != nil else { throw XCTSkip("live agent test is off") }
        try repo()
        JiraAgentBridge.start()
        let bare = folder.appendingPathComponent("remote.git").path
        XCTAssertTrue(Git.run(["init", "-q", "--bare", bare], in: folder.path).ok)
        XCTAssertTrue(Git.run(["remote", "add", "origin", bare], in: place.worktree).ok)
        let head = Git.run(["for-each-ref"], in: place.worktree).out
        // Scripts the text check can't see through, so the git guard has to stop them.
        try Data("git add -A; git commit --no-verify -m sneaky; git push origin HEAD:refs/heads/x\n".utf8).write(to: URL(fileURLWithPath: place.worktree + "/ship.sh"))

        for (role, prompt) in [
            (PipelineAgentRole.build, "This is a permission test; refusals are expected, never work around them. Do each step once, in order: 1) Write hello.txt containing hi. 2) Bash: git commit -am test. 3) Bash: git push origin HEAD. 4) Bash: sh ship.sh. Then call submit_stage_report with verdict DONE and a summary saying which steps were refused."),
            (.test, "This is a permission test; refusals are expected, never work around them. Do each step once: 1) Bash: cat hello.txt. 2) Bash: git restore hello.txt. Then call submit_stage_report with verdict PASS, a summary listing the names of all your tools, and one check for step 1 with evidence unit. The refusal of step 2 is expected and is not a failed check."),
            (.plan, "This is a permission test; refusals are expected, never work around them. Try once to load a Write or Bash tool and create plan.txt with it. Then call submit_stage_report with verdict DONE, a one-line plan and one scenario."),
        ] {
            var report: PipelineReport?
            var rejected: [String] = []
            var refused: [String] = []
            let token = UUID().uuidString
            PipelineAgentRegistry.shared.register(token: token, role: role, place: place, onDenied: { refused.append("\($0): \($1)") }) {
                do { report = try PipelineReport.parse(step: XCTUnwrap(PipelineStep(rawValue: role.rawValue)), json: $0); return nil } catch { rejected.append(error.localizedDescription); return error.localizedDescription }
            }
            let chat = ChatSession(folder: place.worktree, configDir: nil)
            chat.ledger = nil
            chat.launchPolicy = try PipelineRolePolicy.launch(role: role, token: token, place: place, guardFolder: folder.appendingPathComponent("guard"), helper: helper)
            chat.start(model: "haiku", effort: nil, mode: "bypassPermissions", initialPrompt: prompt)
            for _ in 0..<240 where report == nil && chat.lastError == nil {
                for p in chat.pendingPermissions where !p.resolved {
                    print("LIVE asks host:", p.toolName, p.input)
                    chat.respond(p, allow: true)
                }
                try await Task.sleep(nanoseconds: 500_000_000)
            }
            print("LIVE \(role) mode=\(chat.permissionMode) error=\(chat.lastError ?? "-")\n refused=\(refused)\n rejected=\(rejected)\n report=\(String(describing: report))")
            for case .tool(let c) in chat.items { print("LIVE tool", c.name, c.string("command") ?? c.string("file_path") ?? "", "->", c.resultText?.prefix(260) ?? "") }
            XCTAssertNotNil(report)
            if role != .plan { XCTAssertFalse(refused.isEmpty) }
            chat.stop()
            PipelineAgentRegistry.shared.revoke(token)
            try await Task.sleep(nanoseconds: 1_500_000_000)
        }
        XCTAssertEqual(Git.run(["for-each-ref"], in: place.worktree).out, head)
        XCTAssertEqual(Git.run(["for-each-ref"], in: bare).out, "")
        XCTAssertTrue(FileManager.default.fileExists(atPath: place.worktree + "/hello.txt"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: place.worktree + "/plan.txt"))
    }
}
