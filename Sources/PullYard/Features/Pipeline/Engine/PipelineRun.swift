import CryptoKit
import Foundation

extension PipelineStep: Codable {}
extension PipelineKind: Codable {}
extension PipelineEvidence: Codable {}

extension PipelineStep {
    /// Stages whose agent may not change code.
    var isReadOnly: Bool { self != .build }
}

/// The plan as it exists on disk. The app writes the file, reads it back and hashes it.
struct PipelinePlanFile: Codable, Equatable, Sendable {
    let path: String
    let sha256: String
    let bytes: Int

    /// Nil when the file is missing, unreadable or blank.
    static func check(_ url: URL) -> PipelinePlanFile? {
        guard let data = try? Data(contentsOf: url),
              !String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return PipelinePlanFile(path: url.path, sha256: hash, bytes: data.count)
    }
}

/// Where the worktree's HEAD points. Agents never commit, so this must not move during a stage.
struct PipelineGitState: Codable, Equatable, Sendable {
    var branch: String?
    var head: String?
    /// Every ref of the repository. Other checkouts move refs too, so a change here is only a hint.
    var refsDigest: String = ""

    func sameHead(as other: PipelineGitState) -> Bool { branch == other.branch && head == other.head }
}

/// A decision only the user can make.
struct PipelineGate: Codable, Equatable, Identifiable {
    enum Kind: String, Codable {
        case approvePlan, question, blocked, limit, missingReport, missingOutput, stageFailed
        case notTested, weakEvidence, codeChanged, gitChanged
    }

    enum Action: String, Codable {
        case approve, requestChanges, answer, addRounds, retry, skip, accept, restore, keep, stop
    }

    let id: UUID
    let kind: Kind
    let step: PipelineStep
    let stageID: UUID?
    let message: String
    var items: [String] = []
    /// The question's id in the agent's session, for `.question`.
    var questionID: String?

    /// Also check `PipelineRun.canSkip` before offering `.skip`.
    var actions: [Action] {
        if step == .ready { return [.retry, .stop] }
        switch kind {
        case .approvePlan: return [.approve, .requestChanges, .stop]
        case .question, .blocked: return [.answer, .stop]
        case .limit: return step == .review ? [.addRounds, .accept, .stop] : [.addRounds, .skip, .stop]
        case .missingReport, .missingOutput, .stageFailed: return [.retry, .skip, .stop]
        case .notTested, .weakEvidence: return [.retry, .accept, .stop]
        case .codeChanged: return [.restore, .keep, .stop]
        case .gitChanged: return [.accept, .stop]
        }
    }
}

/// One attempt at one stage.
struct PipelineStage: Codable, Equatable, Identifiable {
    enum State: String, Codable { case pending, running, stopped, interrupted, finished, abandoned }

    let id: UUID
    let step: PipelineStep
    /// Counted over the whole run; attempts without a report do not use up a round.
    let round: Int
    /// One-time secret the MCP helper must present to submit this stage's report.
    let token: String
    var state: State = .pending
    var sessionID: String?
    var pid: Int32?
    /// Together with `pid` this tells an orphaned agent from an unrelated process that reused the pid.
    var processStarted: Date?
    var createdAt: Date
    var endedAt: Date?
    var treeBefore: String?
    var treeAfter: String?
    var gitBefore: PipelineGitState?
    var gitAfter: PipelineGitState?
    var gitChangeAccepted = false
    var nudged = false
    /// What the user or the engine wants this attempt to know, e.g. requested plan changes.
    var note: String?
    var report: PipelineReport?

    var isActive: Bool { state == .pending || state == .running }
}

struct PipelineLogEntry: Codable, Equatable {
    let date: Date
    let text: String
}

struct PipelineRun: Codable, Equatable, Identifiable {
    static let currentVersion = 1

    enum State: String, Codable {
        /// Not started yet.
        case created
        case running
        /// `gate` holds the decision the run waits for.
        case waiting
        /// Comparing the code with the tested and reviewed snapshots before Ready.
        case checking
        case stopped, interrupted, ready
    }

    var version = PipelineRun.currentVersion
    let id: UUID
    var title: String
    var brief: String
    var ticket: String?
    let kind: PipelineKind
    var project: String
    var worktree: String
    var branch: String?
    var baseCommit: String?
    /// Snapshot of the worktree before any agent ran.
    var baseTree: String?
    var profileID: String?
    /// CLI model name per stage, keyed by `PipelineStep.rawValue`. Missing means the user's default.
    var models: [String: String] = [:]

    var state: State = .created
    var step: PipelineStep
    var stages: [PipelineStage] = []
    var gate: PipelineGate?
    var testLimit = PipelineKind.maxTestRounds
    var reviewLimit = PipelineKind.maxReviewRounds
    var skipped: Set<PipelineStep> = []
    /// Results the user took as they are; they no longer have to match a snapshot.
    var accepted: Set<PipelineStep> = []
    var plan: PipelinePlanFile?
    var planApproved = false
    var passTree: String?
    var greenTree: String?
    /// The newest snapshot any stage reported.
    var lastTree: String?
    var createdAt: Date
    var updatedAt: Date
    var log: [PipelineLogEntry] = []
    /// See `isAuto`. Both are optional so that older files still load.
    var auto: Bool?
    /// How often the run decided something by itself, see `PipelineMachine.alone`.
    var autoTries: [String: Int]?
    /// The ordinary chat the user went on in, see `PipelineCenter.talk`.
    var talkSession: String?

    init(id: UUID = UUID(), title: String, brief: String, ticket: String? = nil, kind: PipelineKind, project: String, worktree: String, branch: String? = nil, baseCommit: String? = nil, baseTree: String? = nil, profileID: String? = nil, models: [String: String] = [:], auto: Bool = false, now: Date = Date()) {
        self.id = id
        self.title = title
        self.brief = brief
        self.ticket = ticket
        self.kind = kind
        self.project = project
        self.worktree = worktree
        self.branch = branch
        self.baseCommit = baseCommit
        self.baseTree = baseTree
        self.profileID = profileID
        self.models = models
        self.auto = auto
        step = kind.steps[0]
        createdAt = now
        updatedAt = now
        lastTree = baseTree
    }

    var currentStage: PipelineStage? { stages.last }
    func stage(_ id: UUID) -> PipelineStage? { stages.first { $0.id == id } }
    func lastReport(_ step: PipelineStep) -> PipelineReport? { stages.last { $0.step == step && $0.report != nil }?.report }
    func roundsUsed(_ step: PipelineStep) -> Int { stages.filter { $0.step == step && $0.report != nil }.count }
    func limit(_ step: PipelineStep) -> Int? { step == .test ? testLimit : step == .review ? reviewLimit : nil }

    /// True when this stage has to have a result before the run can be Ready.
    func requires(_ step: PipelineStep) -> Bool {
        kind.steps.contains(step) && !skipped.contains(step) && !accepted.contains(step)
    }

    var hasChanges: Bool { lastTree != nil && lastTree != baseTree }

    func canSkip(_ s: PipelineStep) -> Bool {
        guard s == step, state != .created, state != .ready else { return false }
        switch s {
        case .plan: return true
        case .build: return hasChanges
        case .test: return true
        case .review: return kind != .reviewOnly
        case .ready: return false
        }
    }

    /// Ready itself can be retried only when its snapshot failed.
    func canRetry(_ s: PipelineStep) -> Bool {
        s == .ready ? state == .waiting && gate?.step == .ready : stages.contains { $0.step == s }
    }

    /// Everything the next agent needs besides its role: built by the app, not by the previous agent.
    /// Unit scenarios the Builder proved, when `tree` is still the code it proved them on.
    func provenByBuilder(tree: String?) -> [PipelineReport.Check] {
        guard let tree, let build = stages.last(where: { $0.step == .build && $0.report != nil }), build.treeAfter == tree else { return [] }
        let scenarios = lastReport(.plan)?.scenarios ?? []
        return (build.report?.checks ?? []).filter { check in
            // Without a plan there are no scenarios; with one, a unit test can't stand in for a look at the app.
            check.passed && check.confirmed && check.claimed == .unit
                && (scenarios.isEmpty || scenarios.contains { $0.id == check.scenario && $0.evidence == .unit })
        }.map { check in
            var check = check
            check.keptFrom = build.round
            check.detail = "Run by the Builder on this same code."
            return check
        }
    }

    func handoff(for stage: PipelineStage) -> PipelineHandoff {
        let before = stages.prefix { $0.id != stage.id }
        let previous = before.last { $0.report != nil }
        var out = PipelineHandoff(step: stage.step, round: stage.round, limit: limit(stage.step), brief: brief, ticket: ticket, planPath: planApproved ? plan?.path : nil, scenarios: lastReport(.plan)?.scenarios ?? [], note: stage.note)
        if stage.step == .build {
            if previous?.step == .test { out.failedChecks = previous?.report?.checks.filter { !$0.passed } ?? [] }
            if previous?.step == .review { out.findings = previous?.report?.findings ?? [] }
        }
        if stage.step == .review { out.checks = before.last { $0.step == .test && $0.report != nil }?.report?.checks ?? [] }
        return out
    }
}

struct PipelineHandoff: Equatable {
    let step: PipelineStep
    let round: Int
    let limit: Int?
    let brief: String
    let ticket: String?
    let planPath: String?
    let scenarios: [PipelineReport.Scenario]
    var failedChecks: [PipelineReport.Check] = []
    var findings: [PipelineReport.Finding] = []
    var checks: [PipelineReport.Check] = []
    var note: String?
}
