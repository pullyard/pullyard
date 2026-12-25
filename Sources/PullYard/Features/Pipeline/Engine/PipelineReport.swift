import Foundation

/// An error whose text goes back to the agent (a rejected report) or to the user (a refused action).
struct PipelineError: LocalizedError, Equatable {
    let message: String
    var errorDescription: String? { message }
}

extension PipelineEvidence {
    /// How convincing the evidence is, for comparing with what the plan asked for.
    var rank: Int {
        switch self {
        case .unconfirmed: return 0
        case .unit: return 1
        case .simulator: return 2
        case .device: return 3
        }
    }
}

/// What an agent hands in at the end of a stage. The agent never moves the run; the engine does.
struct PipelineReport: Codable, Equatable {
    enum Verdict: String, Codable {
        case done = "DONE", blocked = "BLOCKED"
        case pass = "PASS", fail = "FAIL", notTested = "NOT_TESTED"
        case green = "GREEN", changes = "CHANGES"

        static func allowed(_ step: PipelineStep) -> [Verdict] {
            switch step {
            case .plan: return [.done]
            case .build: return [.done, .blocked]
            case .test: return [.pass, .fail, .notTested]
            case .review: return [.green, .changes]
            case .ready: return []
            }
        }
    }

    /// Something the plan says must be checked, and how convincingly.
    struct Scenario: Codable, Equatable, Identifiable {
        let id: String
        let title: String
        let evidence: PipelineEvidence
    }

    struct Check: Codable, Equatable {
        var scenario: String?
        let title: String
        let passed: Bool
        /// What the agent says. Use `evidence` for display and decisions.
        let claimed: PipelineEvidence
        let command: String
        var deviceID: String?
        var detail: String?
        /// Set by the app after it found the command in the session and the device on this Mac.
        var confirmed = false
        /// The earlier round this result was kept from; the code was fixed elsewhere since.
        var keptFrom: Int?

        var evidence: PipelineEvidence { confirmed ? claimed : .unconfirmed }
    }

    struct Finding: Codable, Equatable {
        let title: String
        let file: String?
        let line: Int?
        let detail: String?
    }

    /// Scenarios in a running app take minutes each, and every Test round repeats them.
    static let liveScenarioLimit = 2

    let step: PipelineStep
    let verdict: Verdict
    let summary: String
    var round: Int?
    var planMarkdown: String?
    var scenarios: [Scenario] = []
    var checks: [Check] = []
    var findings: [Finding] = []
    var questions: [String] = []
    var followUps: [String] = []

    /// Marks each check the app could verify itself.
    mutating func confirm(_ verify: (Check) -> Bool) {
        for i in checks.indices where checks[i].keptFrom == nil { checks[i].confirmed = verify(checks[i]) }
    }

    /// Fills scenarios a later round left out with what passed in the round before, and says so.
    mutating func keep(from last: PipelineReport?, round: Int, scenarios: [Scenario]) {
        guard step == .test, let last else { return }
        for s in scenarios where !checks.contains(where: { $0.scenario == s.id }) {
            let old = last.checks.filter { $0.scenario == s.id }
            guard !old.isEmpty, old.allSatisfy({ $0.passed && $0.confirmed && $0.evidence.rank >= s.evidence.rank }) else { continue }
            checks += old.map { check in
                var check = check
                check.keptFrom = check.keptFrom ?? round
                check.detail = "Checked in round \(check.keptFrom ?? round), before the last fix."
                return check
            }
        }
    }

    /// Takes over what the Builder proved on exactly this code.
    mutating func add(built: [Check], scenarios: [Scenario]) {
        guard step == .test else { return }
        if scenarios.isEmpty { checks += built.filter { b in !checks.contains { $0.command == b.command } } }
        for s in scenarios where !checks.contains(where: { $0.scenario == s.id }) { checks += built.filter { $0.scenario == s.id } }
    }

    /// `proven`: earlier results count, so a PASS needs no check of its own.
    static func parse(step: PipelineStep, json: [String: Any], proven: Bool = false) throws -> PipelineReport {
        let allowed = Verdict.allowed(step)
        guard !allowed.isEmpty else { throw PipelineError(message: "This stage does not take a report.") }
        let choices = allowed.map(\.rawValue).joined(separator: ", ")
        guard let raw = text(json["verdict"]) else { throw PipelineError(message: "verdict is missing. Use one of: \(choices).") }
        guard let verdict = Verdict(rawValue: raw.uppercased()), allowed.contains(verdict) else {
            throw PipelineError(message: "verdict \"\(raw)\" is not valid for the \(step.title) stage. Use one of: \(choices).")
        }
        guard let summary = text(json["summary"]) else { throw PipelineError(message: "summary is missing. Describe the result in one to three sentences.") }
        guard summary.count <= 4000 else { throw PipelineError(message: "summary is too long (\(summary.count) characters). Keep it under 4000.") }
        var report = PipelineReport(step: step, verdict: verdict, summary: summary)
        report.round = json["round"] as? Int
        report.questions = try strings(json["questions"], "questions")
        report.followUps = try strings(json["follow_ups"], "follow_ups")

        switch step {
        case .plan:
            guard let plan = text(json["plan_markdown"]) else { throw PipelineError(message: "plan_markdown is missing or empty. Pass the whole plan as Markdown text; PullYard writes the file.") }
            guard plan.utf8.count <= 400_000 else { throw PipelineError(message: "plan_markdown is too long. Keep it under 400 KB.") }
            report.planMarkdown = plan
            report.scenarios = try scenarios(json["scenarios"])
            if let real = report.scenarios.first(where: { $0.evidence == .device }) {
                throw PipelineError(message: "Scenario \(real.id) asks for a real device, but the Tester has only simulators. Use simulator if it can show this. If it can't, remove the scenario and put it into follow_ups as \"Check on a real device: …\".")
            }
            let live = report.scenarios.filter { $0.evidence != .unit }.count
            guard live <= liveScenarioLimit else {
                throw PipelineError(message: "scenarios has \(live) for a simulator or device; at most \(liveScenarioLimit) are allowed because each takes minutes. Keep the most important ones, prove the rest with unit, or leave them to the user in the plan.")
            }
        case .build:
            report.checks = try checks(json["checks"])
            if verdict == .blocked, report.questions.isEmpty {
                throw PipelineError(message: "BLOCKED needs questions: list what the user has to answer or do so you can go on.")
            }
        case .test:
            report.checks = try checks(json["checks"])
            let failed = report.checks.filter { !$0.passed }
            if verdict == .pass {
                guard proven || !report.checks.isEmpty else { throw PipelineError(message: "PASS needs checks: list every check you ran. If you ran none, use NOT_TESTED.") }
                if let bad = failed.first { throw PipelineError(message: "PASS is not possible while the check \"\(bad.title)\" has passed: false. Use FAIL.") }
            }
            if verdict == .fail, failed.isEmpty {
                throw PipelineError(message: "FAIL needs at least one check with passed: false, so the Builder knows what to fix.")
            }
        case .review:
            report.findings = try findings(json["findings"])
            if verdict == .changes, report.findings.isEmpty {
                throw PipelineError(message: "CHANGES needs findings: list each problem with title, file, line and detail.")
            }
            if verdict == .green, !report.findings.isEmpty {
                throw PipelineError(message: "GREEN means nothing has to change, but findings has \(report.findings.count). Use CHANGES, or move optional ideas to follow_ups.")
            }
        case .ready:
            break
        }
        return report
    }

    private static func text(_ value: Any?) -> String? {
        guard let s = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        return s
    }

    private static func strings(_ value: Any?, _ field: String) throws -> [String] {
        guard let value, !(value is NSNull) else { return [] }
        guard let list = value as? [String] else { throw PipelineError(message: "\(field) must be a list of strings.") }
        return list.compactMap { text($0) }
    }

    private static func objects(_ value: Any?, _ field: String) throws -> [[String: Any]] {
        guard let value, !(value is NSNull) else { return [] }
        guard let list = value as? [[String: Any]] else { throw PipelineError(message: "\(field) must be a list of objects.") }
        return list
    }

    private static func evidence(_ value: Any?, _ place: String) throws -> PipelineEvidence {
        guard let e = text(value).flatMap({ PipelineEvidence(rawValue: $0.lowercased()) }), e != .unconfirmed else {
            throw PipelineError(message: "\(place).evidence must be one of: unit, simulator, device.")
        }
        return e
    }

    private static func scenarios(_ value: Any?) throws -> [Scenario] {
        var seen = Set<String>()
        return try objects(value, "scenarios").enumerated().map { i, o in
            let place = "scenarios[\(i)]"
            guard let id = text(o["id"]), let title = text(o["title"]) else { throw PipelineError(message: "\(place) needs id (short, e.g. \"S1\") and title.") }
            guard seen.insert(id).inserted else { throw PipelineError(message: "\(place).id \"\(id)\" is used twice. Give each scenario its own id.") }
            return Scenario(id: id, title: title, evidence: try evidence(o["evidence"], place))
        }
    }

    private static func checks(_ value: Any?) throws -> [Check] {
        try objects(value, "checks").enumerated().map { i, o in
            let place = "checks[\(i)]"
            guard let title = text(o["title"]) else { throw PipelineError(message: "\(place).title is missing.") }
            guard let passed = o["passed"] as? Bool else { throw PipelineError(message: "\(place).passed must be true or false.") }
            let evidence = try evidence(o["evidence"], place)
            guard let command = text(o["command"]) else { throw PipelineError(message: "\(place).command is missing. Give the exact command you ran; PullYard looks it up in this session.") }
            let device = text(o["device_id"])
            if evidence != .unit, device == nil { throw PipelineError(message: "\(place).device_id is missing. Give the id of the \(evidence == .device ? "device" : "simulator") you used.") }
            return Check(scenario: text(o["scenario"]), title: title, passed: passed, claimed: evidence, command: command, deviceID: device, detail: text(o["detail"]))
        }
    }

    private static func findings(_ value: Any?) throws -> [Finding] {
        try objects(value, "findings").enumerated().map { i, o in
            guard let title = text(o["title"]) else { throw PipelineError(message: "findings[\(i)].title is missing.") }
            return Finding(title: title, file: text(o["file"]), line: o["line"] as? Int, detail: text(o["detail"]))
        }
    }
}
