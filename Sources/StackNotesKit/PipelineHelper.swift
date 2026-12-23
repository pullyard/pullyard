import Foundation

/// The two ways a pipeline agent talks to PullYard. Both carry the token of one stage, and the
/// app decides what that stage may do:
///
/// - `pullyard-mcp --pipeline-stage <token> --role <role>` is an MCP server with
///   `submit_stage_report` and the read-only Jira tools, nothing else.
/// - `pullyard-mcp --pipeline-hook <token>` is a PreToolUse hook. It asks the app about every tool
///   call and refuses the call when the app doesn't answer.
public enum PipelineHelper {
    public static let stageFlag = "--pipeline-stage"
    public static let hookFlag = "--pipeline-hook"
    public static let reportTool = "submit_stage_report"
    public static let hookTool = "pipeline_tool_check"

    /// Verdicts a role may report. This and the report fields below are what `PipelineReport.parse`
    /// in the app accepts; PipelinePolicyTests keeps the two in step.
    public static let verdicts: [String: [String]] = [
        "plan": ["DONE"],
        "build": ["DONE", "BLOCKED"],
        "test": ["PASS", "FAIL", "NOT_TESTED"],
        "review": ["GREEN", "CHANGES"],
    ]

    /// How a check may be done.
    public static let evidence = ["unit", "simulator", "device"]

    // MARK: Hook

    static func runHook(token: String, socket: String) -> Never {
        let input = FileHandle.standardInput.readDataToEndOfFile()
        let out = hookOutput(input: input, token: token) { AgentSocket.call($0, path: socket, timeout: 20) }
        if let out { try? FileHandle.standardOutput.write(contentsOf: out + Data("\n".utf8)) }
        exit(0)
    }

    /// What the hook prints. Nil means "no opinion": Claude Code's own permission rules decide.
    public static func hookOutput(input: Data, token: String, ask: ([String: Any]) -> [String: Any]?) -> Data? {
        guard let event = (try? JSONSerialization.jsonObject(with: input)) as? [String: Any], let tool = event["tool_name"] as? String else {
            return decision("deny", "PullYard couldn’t read this tool call, so it was refused.")
        }
        var args: [String: Any] = ["tool_name": tool, "tool_input": event["tool_input"] as? [String: Any] ?? [:]]
        if let cwd = event["cwd"] as? String { args["cwd"] = cwd }
        guard let reply = ask(["tool": hookTool, "stage": token, "args": args]), let answer = reply["decision"] as? String else {
            return decision("deny", "PullYard isn’t answering, so this tool call was refused. Stop and wait for the user.")
        }
        switch answer {
        case "allow": return decision("allow", nil)
        case "pass": return nil
        default: return decision("deny", reply["text"] as? String ?? "PullYard refused this tool call.")
        }
    }

    private static func decision(_ value: String, _ reason: String?) -> Data? {
        var output: [String: Any] = ["hookEventName": "PreToolUse", "permissionDecision": value]
        if let reason { output["permissionDecisionReason"] = reason }
        return try? JSONSerialization.data(withJSONObject: ["hookSpecificOutput": output])
    }

    // MARK: Stage server

    public struct StageServer {
        let token: String
        let role: String
        let ask: ([String: Any]) -> [String: Any]?

        public init(token: String, role: String, ask: @escaping ([String: Any]) -> [String: Any]?) {
            self.token = token
            self.role = role
            self.ask = ask
        }

        public func handle(_ message: [String: Any]) -> [String: Any]? {
            guard let id = message["id"] else { return nil }
            let params = message["params"] as? [String: Any] ?? [:]
            switch message["method"] as? String {
            case "initialize":
                let asked = params["protocolVersion"] as? String ?? ""
                let versions = StackNotesMCPServer.Server.versions
                return result(id, [
                    "protocolVersion": versions.contains(asked) ? asked : versions[0],
                    "capabilities": ["tools": [String: Any]()],
                    "serverInfo": ["name": "pullyard", "version": "1.0"],
                    "instructions": "You are one stage of a PullYard pipeline. When your work is finished, call \(reportTool) once. PullYard, not you, decides what happens next. The jira_ tools read the user's Jira sites.",
                ])
            case "ping":
                return result(id, [:])
            case "tools/list":
                return result(id, ["tools": Self.tools(role: role)])
            case "tools/call":
                let name = params["name"] as? String ?? ""
                guard Self.names.contains(name) else { return text(id, "Unknown tool", error: true) }
                guard let reply = ask(["tool": name, "stage": token, "args": params["arguments"] as? [String: Any] ?? [:]]) else {
                    return text(id, "PullYard isn't answering. Wait a moment, then try again.", error: true)
                }
                return text(id, reply["text"] as? String ?? "", error: reply["error"] as? Bool ?? false)
            default:
                return ["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Method not found"]]
            }
        }

        private func result(_ id: Any, _ value: [String: Any]) -> [String: Any] {
            ["jsonrpc": "2.0", "id": id, "result": value]
        }

        private func text(_ id: Any, _ s: String, error: Bool) -> [String: Any] {
            result(id, ["content": [["type": "text", "text": s]], "isError": error])
        }

        private static let jira = StackNotesMCPServer.Server.tools.filter { ($0["name"] as? String)?.hasPrefix("jira_") == true }
        static let names = Set(jira.compactMap { $0["name"] as? String } + [reportTool])

        private static func checks(_ description: String) -> [String: Any] {
            ["type": "array", "description": description, "items": [
                "type": "object",
                "properties": [
                    "scenario": ["type": "string", "description": "Id of the plan's scenario this checks, if there is one"],
                    "title": ["type": "string"],
                    "passed": ["type": "boolean"],
                    "evidence": ["type": "string", "enum": evidence, "description": "How you checked it: unit for automated tests and commands, simulator or device when the app ran there"],
                    "command": ["type": "string", "description": "The exact command you ran. PullYard looks it up in this session."],
                    "device_id": ["type": "string", "description": "Id of the simulator, emulator or device. Required when evidence is simulator or device."],
                    "detail": ["type": "string", "description": "For a failure: steps, expected and actual result"],
                ],
                "required": ["title", "passed", "evidence", "command"],
            ]]
        }

        public static func tools(role: String) -> [[String: Any]] {
            var props: [String: Any] = [
                "verdict": ["type": "string", "enum": verdicts[role] ?? [], "description": "The result of this stage"],
                "summary": ["type": "string", "description": "What you did and what the user should know, in a few plain sentences"],
                "round": ["type": "integer", "description": "The round you were given, if any"],
                "questions": ["type": "array", "items": ["type": "string"], "description": role == "build"
                    ? "What the user has to answer or do so you can go on. Required with BLOCKED."
                    : "Open questions for the user, if any"],
                "follow_ups": ["type": "array", "items": ["type": "string"], "description": "What was not checked or is left for a person, and ideas outside this task. The user sees this list at the end."],
            ]
            var required = ["verdict", "summary"]
            switch role {
            case "plan":
                props["plan_markdown"] = ["type": "string", "description": "The whole plan as Markdown. PullYard writes the file and shows it to the user."]
                props["scenarios"] = ["type": "array", "description": "What Tester has to check, and how", "items": [
                    "type": "object",
                    "properties": [
                        "id": ["type": "string", "description": "Short and unique, e.g. S1"],
                        "title": ["type": "string"],
                        "evidence": ["type": "string", "enum": ["unit", "simulator"], "description": "The least evidence that is enough"],
                    ],
                    "required": ["id", "title", "evidence"],
                ]]
                required += ["plan_markdown", "scenarios"]
            case "test":
                props["checks"] = checks("Every check you ran. Leave out a check you could not run and explain it in the summary; if you ran none, pass an empty list.")
                required.append("checks")
            case "build":
                props["checks"] = checks("The unit scenarios of the plan you proved, on the final code. PullYard passes them on, so the Tester doesn't run them again.")
            case "review":
                props["findings"] = ["type": "array", "description": "Problems that have to be fixed. Empty with GREEN.", "items": [
                    "type": "object",
                    "properties": [
                        "title": ["type": "string"],
                        "file": ["type": "string"],
                        "line": ["type": "integer"],
                        "detail": ["type": "string"],
                    ],
                    "required": ["title", "detail"],
                ]]
                required.append("findings")
            default:
                break
            }
            let report: [String: Any] = [
                "name": reportTool,
                "description": "Hand in the result of your stage. Call it once, when the work is finished, then stop. If it is refused, fix what the reply says and call it again.",
                "inputSchema": ["type": "object", "properties": props, "required": required],
            ]
            return [report] + jira
        }
    }
}
