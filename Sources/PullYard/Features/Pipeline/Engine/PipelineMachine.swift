import Foundation

/// Something that happened: an agent, the app or the user.
enum PipelineEvent {
    struct Launch {
        var sessionID: String?
        var pid: Int32?
        var processStarted: Date?
        var tree: String?
        var git: PipelineGitState?
    }

    /// What the app saw after a stage's process was gone.
    struct Observation {
        var tree: String?
        var git: PipelineGitState?
        /// Plan stage only: the plan file, checked on disk after the app wrote it.
        var planFile: PipelinePlanFile?
        /// Set when the process could not start or crashed.
        var failure: String?
    }

    case start
    case launched(stage: UUID, Launch)
    case session(stage: UUID, id: String)
    case report(stage: UUID, PipelineReport)
    case ended(stage: UUID, Observation)
    case question(stage: UUID, id: String, text: String)
    /// The code right now, answering `.checkReady`.
    case snapshot(tree: String?)
    /// The code after `.restore` ran.
    case restored(tree: String?)

    /// `file` is the plan checked on disk at the moment of the click.
    case approvePlan(file: PipelinePlanFile?)
    case requestPlanChanges(String)
    case answer(String)
    case addRounds(Int)
    case accept
    case restoreChanges
    case keepChanges
    /// Whether the run decides by itself.
    case setAuto(Bool)
    case stop, resume
    case retry(PipelineStep)
    case skip(PipelineStep)
}

/// What the app has to do next, in this order. `.terminate` must finish before a later `.launch`:
/// that is what keeps a single writer.
enum PipelineEffect: Equatable {
    /// Starts the stage's agent, in `session` when given. `message` replaces the usual handoff text.
    case launch(stage: UUID, session: String?, message: String?)
    /// Asks the same session once for the report it forgot.
    case nudge(stage: UUID)
    case terminate(stage: UUID)
    /// The report is in: let the turn end, close the process, then send `.ended`.
    case finish(stage: UUID)
    /// The process is already gone: only take the observation and send `.ended`.
    case observe(stage: UUID)
    case answer(stage: UUID, questionID: String, text: String)
    case restore(tree: String)
    case checkReady
    case needsUser(PipelineGate)
    case ready
}

/// The rules of the pipeline. No I/O: an event goes in, the new run and the work to do come out.
struct PipelineMachine {
    private(set) var run: PipelineRun
    private var effects: [PipelineEffect] = []
    private let now: Date

    static func apply(_ event: PipelineEvent, to run: PipelineRun, now: Date = Date()) throws -> (run: PipelineRun, effects: [PipelineEffect]) {
        var m = PipelineMachine(run: run, now: now)
        try m.handle(event)
        try m.decideAlone(event)
        m.run.updatedAt = now
        return (m.run, m.effects)
    }

    private init(run: PipelineRun, now: Date) {
        self.run = run
        self.now = now
    }

    // MARK: Events

    private mutating func handle(_ event: PipelineEvent) throws {
        switch event {
        case .start:
            guard run.state == .created else { throw PipelineError(message: "This run has already started.") }
            begin(run.kind.steps[0])
        case .launched(let id, let info):
            guard let i = current(id), run.stages[i].isActive else { return }
            run.stages[i].state = .running
            run.stages[i].pid = info.pid
            run.stages[i].processStarted = info.processStarted
            if let s = info.sessionID { run.stages[i].sessionID = s }
            // A resumed attempt keeps its first snapshot, so changes made before the pause still count.
            if run.stages[i].treeBefore == nil { run.stages[i].treeBefore = info.tree }
            if run.stages[i].gitBefore == nil { run.stages[i].gitBefore = info.git }
            if run.baseTree == nil { run.baseTree = info.tree }
            if let tree = info.tree { run.lastTree = tree }
        case .session(let id, let session):
            guard let i = current(id) else { return }
            run.stages[i].sessionID = session
        case .report(let id, let report):
            try accept(report, for: id)
        case .ended(let id, let seen):
            ended(id, seen)
        case .question(let id, let questionID, let text):
            guard let i = current(id), run.state == .running else { return }
            ask(.question, step: run.stages[i].step, stage: id, message: text, questionID: questionID)
        case .snapshot(let tree):
            guard run.state == .checking else { return }
            finishIfFresh(tree)
        case .restored(let tree):
            try restored(tree)
        case .approvePlan(let file):
            try requireGate([.approvePlan])
            guard let plan = run.plan, let file, file.sha256 == plan.sha256 else {
                throw PipelineError(message: "The plan file is missing or was changed after the Planner handed it in. Ask for changes or retry Plan.")
            }
            run.planApproved = true
            note("You approved the plan")
            next(after: .plan)
        case .requestPlanChanges(let text):
            try requireGate([.approvePlan])
            let text = try nonEmpty(text, "Say what should change in the plan.")
            let session = run.stages.last { $0.step == .plan }?.sessionID
            note("You asked for changes to the plan")
            begin(.plan, session: session, message: text)
        case .answer(let text):
            try answer(text)
        case .addRounds(let count):
            let gate = try requireGate([.limit])
            guard count > 0 else { throw PipelineError(message: "Add at least one round.") }
            if gate.step == .review { run.reviewLimit = max(run.reviewLimit, run.roundsUsed(.review)) + count }
            // A new Review round also needs a Test round behind it.
            run.testLimit = max(run.testLimit, run.roundsUsed(.test) + count)
            note("You added \(count) more \(count == 1 ? "round" : "rounds") of \(gate.step.title)")
            // Back to Build only when there is something to fix; otherwise just the check is missing.
            let last = run.stages.last { $0.report != nil }?.report?.verdict
            if last == .fail || last == .changes { continueLoop() } else { begin(gate.step) }
        case .accept:
            try acceptResult()
        case .restoreChanges:
            let gate = try requireGate([.codeChanged])
            guard let tree = gate.stageID.flatMap({ run.stage($0) })?.treeBefore else { throw PipelineError(message: "The snapshot to go back to is missing.") }
            effects.append(.restore(tree: tree))
        case .keepChanges:
            try keepChanges()
        case .setAuto(let on):
            run.auto = on
            note(on ? "You let the task run without you" : "You want to be asked")
        case .stop:
            guard [.running, .waiting, .checking, .interrupted].contains(run.state) else { return }
            deactivate(.stopped)
            run.state = .stopped
            note("Stopped by you")
        case .resume:
            try resume()
        case .retry(let step):
            guard run.canRetry(step) else { throw PipelineError(message: "\(step.title) has not run yet.") }
            if step == .ready { return begin(.ready) }
            deactivate(.abandoned)
            let later = run.kind.steps.drop { $0 != step }
            run.skipped.subtract(later)
            run.accepted.subtract(later)
            if step == .plan { run.planApproved = false }
            // The user asked for this round, so it does not count against the limit.
            if step == .test { run.testLimit = max(run.testLimit, run.roundsUsed(.test) + 1) }
            if step == .review { run.reviewLimit = max(run.reviewLimit, run.roundsUsed(.review) + 1) }
            note("You restarted \(step.title)")
            begin(step)
        case .skip(let step):
            guard run.canSkip(step) else {
                throw PipelineError(message: step == .build && step == run.step ? "Build can’t be skipped: there are no changes yet." : "\(step.title) can’t be skipped now.")
            }
            deactivate(.abandoned)
            run.skipped.insert(step)
            note("You skipped \(step.title)")
            next(after: step)
        }
    }

    private mutating func accept(_ report: PipelineReport, for id: UUID) throws {
        guard let i = current(id), run.state == .running || run.state == .waiting, run.stages[i].isActive else {
            throw PipelineError(message: "This stage is over, so its report was not taken. Stop working.")
        }
        let stage = run.stages[i]
        guard run.gate == nil else { throw PipelineError(message: "Wait for the user's answer before you report.") }
        guard report.step == stage.step else { throw PipelineError(message: "This is the \(stage.step.title) stage; the report is for \(report.step.title).") }
        if let round = report.round, round != stage.round { throw PipelineError(message: "The report is for round \(round), but this is round \(stage.round).") }
        run.stages[i].report = report
        note("\(stage.step.agent) reported \(report.verdict.rawValue)")
        effects.append(.finish(stage: id))
    }

    private mutating func ended(_ id: UUID, _ seen: PipelineEvent.Observation) {
        guard let i = current(id), run.state == .running || (run.state == .waiting && run.gate?.kind == .question), run.stages[i].isActive else { return }
        run.gate = nil
        run.state = .running
        run.stages[i].pid = nil
        run.stages[i].processStarted = nil
        run.stages[i].treeAfter = seen.tree
        run.stages[i].gitAfter = seen.git
        if let tree = seen.tree { run.lastTree = tree }
        if run.stages[i].step == .plan { run.plan = seen.planFile }
        if run.stages[i].report == nil {
            if let failure = seen.failure { return fail(i, .stageFailed, failure) }
            if !run.stages[i].nudged {
                run.stages[i].nudged = true
                effects.append(.nudge(stage: id))
                return
            }
            return fail(i, .missingReport, "\(run.stages[i].step.agent) finished without a report, also after a reminder.")
        }
        run.stages[i].state = .finished
        run.stages[i].endedAt = now
        settle(i)
    }

    private mutating func fail(_ i: Int, _ kind: PipelineGate.Kind, _ message: String) {
        run.stages[i].state = .finished
        run.stages[i].endedAt = now
        ask(kind, step: run.stages[i].step, stage: run.stages[i].id, message: message)
    }

    /// Checks what a finished stage did, then acts on its report. Runs again after the user settled
    /// a git or code change.
    private mutating func settle(_ i: Int) {
        let stage = run.stages[i]
        guard let report = stage.report else { return }
        guard let after = stage.treeAfter, let before = stage.treeBefore else {
            return ask(.stageFailed, step: stage.step, stage: stage.id, message: "PullYard couldn’t take a snapshot of the code, so this result can’t be trusted.")
        }
        if !stage.gitChangeAccepted {
            guard let a = stage.gitBefore, let b = stage.gitAfter else {
                return ask(.stageFailed, step: stage.step, stage: stage.id, message: "PullYard couldn’t read the state of git, so this result can’t be trusted.")
            }
            if !a.sameHead(as: b) {
                return ask(.gitChanged, step: stage.step, stage: stage.id, message: "The branch or its last commit changed during \(stage.step.title). Agents are not allowed to do that.")
            }
        }
        if stage.step.isReadOnly, before != after {
            return ask(.codeChanged, step: stage.step, stage: stage.id, message: "Files changed during \(stage.step.title), which must not change code. It may have been the agent, or you.")
        }
        switch stage.step {
        case .plan:
            guard run.plan != nil else {
                return ask(.missingOutput, step: .plan, stage: stage.id, message: "The Planner reported DONE, but there is no plan file.")
            }
            run.planApproved = false
            ask(.approvePlan, step: .plan, stage: stage.id, message: report.summary)
        case .build:
            if report.verdict == .blocked { return ask(.blocked, step: .build, stage: stage.id, message: report.summary, items: report.questions) }
            guard after != run.baseTree else {
                return ask(.missingOutput, step: .build, stage: stage.id, message: "The Builder reported DONE, but no file has changed.")
            }
            // The Builder explained instead of changing anything: this exact code has already passed.
            next(after: run.requires(.test) && run.passTree == after ? .test : .build)
        case .test:
            tested(stage, report, after)
        case .review:
            if report.verdict == .green || run.kind == .reviewOnly {
                run.greenTree = after
                return next(after: .review)
            }
            continueLoop()
        case .ready:
            break
        }
    }

    private mutating func tested(_ stage: PipelineStage, _ report: PipelineReport, _ tree: String) {
        switch report.verdict {
        case .fail:
            continueLoop()
        case .pass:
            guard report.checks.contains(where: \.confirmed) else {
                return ask(.notTested, step: .test, stage: stage.id, message: "The Tester said PASS, but PullYard found no proof that any check ran.", items: report.checks.map(\.title))
            }
            let weak = (run.lastReport(.plan)?.scenarios ?? []).filter { scenario in
                !report.checks.contains { $0.scenario == scenario.id && $0.passed && $0.evidence.rank >= scenario.evidence.rank }
            }
            guard weak.isEmpty else {
                return ask(.weakEvidence, step: .test, stage: stage.id, message: "All checks passed, but some were not checked the way the plan asked.", items: weak.map { "\($0.title) (\($0.evidence.title))" })
            }
            run.passTree = tree
            next(after: .test)
        default:
            ask(.notTested, step: .test, stage: stage.id, message: report.summary, items: report.checks.map(\.title))
        }
    }

    // MARK: Moving

    /// Back to Build after a failed Test or a Review with findings, unless the rounds are used up.
    private mutating func continueLoop() {
        if run.requires(.review), run.roundsUsed(.review) >= run.reviewLimit, run.step == .review {
            return ask(.limit, step: .review, stage: run.stages.last?.id, message: "Review still has findings after \(run.reviewLimit) rounds.", items: run.lastReport(.review)?.findings.map(\.title) ?? [])
        }
        if testLimitReached() { return }
        begin(.build, session: run.stages.last { $0.step == .build }?.sessionID)
    }

    private mutating func testLimitReached() -> Bool {
        guard run.requires(.test), run.roundsUsed(.test) >= run.testLimit else { return false }
        run.step = .test
        ask(.limit, step: .test, stage: run.stages.last?.id, message: "All \(run.testLimit) rounds of Test are used.", items: run.lastReport(.test)?.checks.filter { !$0.passed }.map(\.title) ?? [])
        return true
    }

    private mutating func next(after step: PipelineStep) {
        let following = run.kind.steps.drop { $0 != step }.dropFirst().first { $0 == .ready || !run.skipped.contains($0) } ?? .ready
        if following == .test, testLimitReached() { return }
        begin(following)
    }

    private mutating func begin(_ step: PipelineStep, session: String? = nil, message: String? = nil) {
        run.gate = nil
        run.step = step
        guard step != .ready else {
            run.state = .checking
            effects.append(.checkReady)
            return
        }
        if step == .build { run.accepted.subtract([.test, .review]) }
        let stage = PipelineStage(id: UUID(), step: step, round: run.roundsUsed(step) + 1, token: UUID().uuidString + UUID().uuidString, sessionID: session, createdAt: now, note: message)
        run.stages.append(stage)
        run.state = .running
        note("\(step.title) started")
        effects.append(.launch(stage: stage.id, session: session, message: nil))
    }

    /// Ready only for the exact code that was tested and reviewed.
    private mutating func finishIfFresh(_ tree: String?) {
        guard let tree else {
            return ask(.stageFailed, step: .ready, stage: nil, message: "PullYard couldn’t take a snapshot of the code.")
        }
        run.lastTree = tree
        if run.requires(.test), run.passTree != tree {
            note("The code changed after the last PASS")
            if !testLimitReached() { begin(.test) }
            return
        }
        if run.requires(.review), run.greenTree != tree {
            note("The code changed after the last Review")
            if run.roundsUsed(.review) >= run.reviewLimit {
                run.step = .review
                return ask(.limit, step: .review, stage: nil, message: "The code changed after Review, and all \(run.reviewLimit) rounds are used.")
            }
            return begin(.review)
        }
        run.state = .ready
        note("Ready for you")
        effects.append(.ready)
    }

    // MARK: Without the user

    /// Settles a gate that has just come up, or the open one when the user leaves.
    private mutating func decideAlone(_ event: PipelineEvent) throws {
        var leaving = false
        if case .setAuto(true) = event { leaving = true }
        while run.isAuto, run.state == .waiting, let gate = run.gate, let choice = Self.alone(gate, in: run) {
            guard leaving || effects.contains(.needsUser(gate)) else { return }
            effects.removeAll { $0 == .needsUser(gate) }
            if !leaving, run.log.last?.text == "Waiting for you: \(gate.message)" { run.log.removeLast() }
            run.autoTries = (run.autoTries ?? [:]).merging([Self.key(gate): 1], uniquingKeysWith: +)
            switch choice {
            case .approve:
                run.planApproved = true
                note("Plan approved without you")
                next(after: .plan)
            case .goOn:
                note("\(gate.step.agent) was told to decide by itself")
                begin(gate.step, session: run.stages.last?.sessionID, message: PipelineRun.settledAlone)
            case .retry:
                note("\(gate.step.title) started again without you")
                begin(gate.step, message: gate.kind == .missingOutput && gate.step == .build ? PipelineRun.nothingChanged : nil)
            case .accept:
                note("Went on without a full \(gate.step.title)")
                run.autoTries?["accept.\(gate.step.rawValue)"] = 1
                run.accepted.insert(gate.step)
                next(after: gate.step)
            case .restore:
                guard let tree = gate.stageID.flatMap({ run.stage($0) })?.treeBefore else { return effects.append(.needsUser(gate)) }
                note("Files changed by \(gate.step.agent) are put back")
                // The gate stays until `.restored`.
                return effects.append(.restore(tree: tree))
            case .keep:
                try keepChanges()
            }
        }
    }

    // MARK: User decisions

    private mutating func answer(_ raw: String) throws {
        let gate = try requireGate([.question, .blocked])
        let text = try nonEmpty(raw, "Write an answer first.")
        guard let i = gate.stageID.flatMap({ current($0) }) else { throw PipelineError(message: "The stage that asked is no longer running.") }
        let stage = run.stages[i]
        note("You answered a question from \(stage.step.agent)")
        if gate.kind == .blocked { return begin(.build, session: stage.sessionID, message: text) }
        run.gate = nil
        run.state = .running
        if stage.isActive {
            effects.append(.answer(stage: stage.id, questionID: gate.questionID ?? "", text: text))
        } else {
            // The process that asked is gone (the app restarted): continue its session with the answer.
            run.stages[i].state = .pending
            effects.append(.launch(stage: stage.id, session: stage.sessionID, message: "You asked: \(gate.message)\nThe user's answer: \(text)"))
        }
    }

    private mutating func acceptResult() throws {
        let gate = try requireGate([.notTested, .weakEvidence, .gitChanged, .limit])
        switch gate.kind {
        case .gitChanged:
            guard let i = gate.stageID.flatMap({ current($0) }) else { throw PipelineError(message: "The stage is no longer current.") }
            run.stages[i].gitChangeAccepted = true
            note("You accepted the git change")
            run.gate = nil
            run.state = .running
            settle(i)
        case .limit where gate.step != .review:
            throw PipelineError(message: "Add rounds or skip Test.")
        default:
            run.accepted.insert(gate.step)
            note("You accepted the \(gate.step.title) result as it is")
            next(after: gate.step)
        }
    }

    private mutating func restored(_ tree: String?) throws {
        guard run.gate?.kind == .codeChanged, let i = run.gate?.stageID.flatMap({ current($0) }) else { return }
        guard let tree, tree == run.stages[i].treeBefore else { throw PipelineError(message: "The files could not be put back exactly as they were.") }
        run.stages[i].treeAfter = tree
        run.lastTree = tree
        run.gate = nil
        run.state = .running
        note(run.isAuto ? "The code was restored" : "You restored the code")
        settle(i)
    }

    private mutating func keepChanges() throws {
        let gate = try requireGate([.codeChanged])
        guard let i = gate.stageID.flatMap({ current($0) }) else { throw PipelineError(message: "The stage is no longer current.") }
        note(run.isAuto ? "The changed files were kept" : "You kept the changed files")
        if gate.step == .plan {
            run.stages[i].treeBefore = run.stages[i].treeAfter
            run.gate = nil
            run.state = .running
            return settle(i)
        }
        // The result was for other code, so check the code that is there now.
        if run.requires(.test) {
            if !testLimitReached() { begin(.test) }
        } else {
            begin(gate.step)
        }
    }

    private mutating func resume() throws {
        guard run.state == .stopped || run.state == .interrupted else { throw PipelineError(message: "The run is not stopped.") }
        note("Resumed by you")
        if let gate = run.gate {
            run.state = .waiting
            effects.append(.needsUser(gate))
            return
        }
        if run.step == .ready {
            run.state = .checking
            effects.append(.checkReady)
            return
        }
        guard let i = run.stages.indices.last else { return begin(run.step) }
        run.state = .running
        let stage = run.stages[i]
        run.stages[i].state = stage.report == nil ? .pending : .running
        effects.append(stage.report == nil ? .launch(stage: stage.id, session: stage.sessionID, message: nil) : .observe(stage: stage.id))
    }

    // MARK: Helpers

    /// Only the newest stage can move the run; late news from older ones is ignored.
    private func current(_ id: UUID) -> Int? {
        guard let i = run.stages.indices.last, run.stages[i].id == id else { return nil }
        return i
    }

    private mutating func deactivate(_ state: PipelineStage.State) {
        guard let i = run.stages.indices.last, run.stages[i].state != .finished else { return }
        if run.stages[i].isActive { effects.append(.terminate(stage: run.stages[i].id)) }
        run.stages[i].state = state
        if state == .abandoned { run.stages[i].endedAt = now }
    }

    private mutating func ask(_ kind: PipelineGate.Kind, step: PipelineStep, stage: UUID?, message: String, items: [String] = [], questionID: String? = nil) {
        let gate = PipelineGate(id: UUID(), kind: kind, step: step, stageID: stage, message: message, items: items, questionID: questionID)
        run.gate = gate
        run.state = .waiting
        note("Waiting for you: \(message)")
        effects.append(.needsUser(gate))
    }

    @discardableResult
    private func requireGate(_ kinds: [PipelineGate.Kind]) throws -> PipelineGate {
        guard run.state == .waiting, let gate = run.gate, kinds.contains(gate.kind) else { throw PipelineError(message: "There is nothing to decide here any more.") }
        return gate
    }

    private func nonEmpty(_ text: String, _ message: String) throws -> String {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { throw PipelineError(message: message) }
        return t
    }

    private mutating func note(_ text: String) {
        run.log.append(PipelineLogEntry(date: now, text: text))
        if run.log.count > 500 { run.log.removeFirst(run.log.count - 500) }
    }
}
