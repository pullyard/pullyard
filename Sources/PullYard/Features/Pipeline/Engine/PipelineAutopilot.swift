import Foundation

extension PipelineRun {
    /// The run decides by itself and never waits for an answer. Runs saved before this existed do so too.
    var isAuto: Bool { auto ?? true }
    var ownCopy: Bool { kind != .reviewOnly && baseCommit != nil }

    static let settledAlone = "The user is away and can’t answer. Take the most sensible option yourself, stay within the task, "
        + "and name the decision in your summary. A likely cause you can point to in the code is enough for a fix; call it suspected, not proven. "
        + "If there is no such place or nothing has to change, don’t build a guess: report BLOCKED again and say what you looked at."
    static let nothingChanged = "The Builder before you reported DONE, but no file had changed. Make the change. If nothing has to change, report BLOCKED and say why."

    /// Nobody looked at this result: the run went on without a full check.
    func wentOn(without step: PipelineStep) -> Bool { autoTries?["accept.\(step.rawValue)"] != nil }
}

/// The decisions a run takes for a user who is away. Each has a limit, so a run can't go round for ever.
/// Left to the user: used-up rounds, and a commit or branch change nobody asked for.
extension PipelineMachine {
    enum Alone: Equatable {
        case approve, goOn, retry, accept, restore, keep
    }

    static func alone(_ gate: PipelineGate, in run: PipelineRun) -> Alone? {
        func left(_ limit: Int) -> Bool { (run.autoTries?[key(gate)] ?? 0) < limit }
        switch gate.kind {
        case .approvePlan: return run.plan == nil ? nil : .approve
        case .blocked: return left(1) ? .goOn : nil
        case .missingReport, .missingOutput, .stageFailed: return gate.step != .ready && left(2) ? .retry : nil
        // A second round would repeat every check that passed, only to end at the same open point.
        case .weakEvidence: return .accept
        case .notTested where run.lastReport(.test)?.checks.contains(where: { $0.passed && $0.confirmed }) == true: return .accept
        case .notTested: return left(1) && run.roundsUsed(.test) < run.testLimit ? .retry : .accept
        case .codeChanged: return left(3) ? (run.ownCopy ? .restore : .keep) : nil
        case .question, .limit, .gitChanged: return nil
        }
    }

    static func key(_ gate: PipelineGate) -> String {
        let kind: PipelineGate.Kind = gate.kind == .weakEvidence ? .notTested : gate.kind
        return "\(kind.rawValue).\(gate.step.rawValue)"
    }
}
