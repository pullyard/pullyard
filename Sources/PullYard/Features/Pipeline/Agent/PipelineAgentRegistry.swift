import Foundation
import StackNotesKit

/// The stages that are running now, by token. Tool checks and reports from `pullyard-mcp` end up
/// here; a token that isn't registered gets nothing.
@MainActor
final class PipelineAgentRegistry {
    static let shared = PipelineAgentRegistry()

    /// Takes a report whose verdict fits the role. Returns nil to accept it, or the reason it was
    /// refused, which the agent reads and can fix.
    typealias ReportHandler = @MainActor (_ report: [String: Any]) -> String?

    private struct Stage {
        let role: PipelineAgentRole
        let place: PipelineStagePlace
        let onReport: ReportHandler
        var onDenied: (@MainActor (_ tool: String, _ reason: String) -> Void)?
        var reported = false
    }

    private var stages: [String: Stage] = [:]

    /// `token` is the stage's own, made and saved by the engine. Registering it again (a resumed
    /// stage) starts afresh, so one more report is taken.
    func register(token: String, role: PipelineAgentRole, place: PipelineStagePlace, onDenied: (@MainActor (String, String) -> Void)? = nil, onReport: @escaping ReportHandler) {
        stages[token] = Stage(role: role, place: place, onReport: onReport, onDenied: onDenied)
    }

    /// Ends the stage: from now on every tool call and report with this token is refused.
    func revoke(_ token: String) { stages[token] = nil }

    /// The reply for the helper, or nil when a live stage uses one of the shared `jira_` tools.
    func answer(_ tool: String, stage token: String, args data: Data) -> [String: Any]? {
        let args = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard let stage = stages[token] else {
            return ["decision": "deny", "text": "This pipeline stage has ended. Stop here.", "error": true]
        }
        switch tool {
        case PipelineHelper.hookTool:
            let name = args["tool_name"] as? String ?? ""
            let decision: PipelineToolDecision = stage.reported && name != "mcp__\(StackNotesMCP.serverName)__\(PipelineHelper.reportTool)"
                ? .deny("Your report was accepted and this stage is finished. Stop here.")
                : PipelineRolePolicy.decide(stage.role, tool: name, input: args["tool_input"] as? [String: Any] ?? [:], cwd: args["cwd"] as? String, place: stage.place)
            switch decision {
            case .allow: return ["decision": "allow"]
            case .pass: return ["decision": "pass"]
            case .deny(let reason):
                stage.onDenied?(name, reason)
                return ["decision": "deny", "text": reason]
            }
        case PipelineHelper.reportTool:
            if let problem = report(args, token: token, stage: stage) { return ["text": problem, "error": true] }
            return ["text": "Report accepted. Your stage is finished; stop here."]
        default:
            return tool.hasPrefix("jira_") ? nil : ["text": "Unknown tool", "error": true]
        }
    }

    private func report(_ args: [String: Any], token: String, stage: Stage) -> String? {
        guard !stage.reported else { return "A report for this stage was already accepted." }
        guard let verdict = args["verdict"] as? String, stage.role.verdicts.contains(verdict) else {
            return "verdict must be one of: " + stage.role.verdicts.joined(separator: ", ")
        }
        guard let summary = args["summary"] as? String, !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "summary is empty." }
        if let reason = stage.onReport(args) { return reason }
        stages[token]?.reported = true
        return nil
    }
}
