import SwiftUI

extension PipelineReport.Verdict {
    var title: String {
        switch self {
        case .done: return "Done"
        case .blocked: return "Blocked"
        case .pass: return "Passed"
        case .fail: return "Failed"
        case .notTested: return "Not tested"
        case .green: return "No problems found"
        case .changes: return "Found problems"
        }
    }
}

/// The run waits for the user: what happened, the choices, and what each choice does.
struct PipelineGateCard: View {
    let run: PipelineRun
    let gate: PipelineGate
    let center: PipelineCenter
    /// The question is open in the agent's chat, so it is answered there.
    let answerInChat: Bool
    /// The most the whole card may take; the text in it scrolls.
    let height: CGFloat

    @State private var writing = false
    @State private var text = ""
    @State private var bodyHeight: CGFloat = 0
    @State private var fullPlan = false
    @FocusState private var focused: Bool

    private var plan: String { run.lastReport(.plan)?.planMarkdown ?? "" }
    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var answers: Bool { gate.actions.contains(.answer) && !answerInChat }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "hand.raised.fill").foregroundStyle(Color.syAmberInk).accessibilityHidden(true)
                Text(title).font(.syHeadline).foregroundStyle(Color.syText).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                if gate.kind == .approvePlan {
                    Button("Open full plan") { fullPlan = true }.controlSize(.small)
                }
            }
            ScrollView {
                details
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { bodyHeight = $0 }
            }
            .frame(height: min(bodyHeight, max(60, height - reserved)))
            actions
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .pyCardSurface(accent: .syAmber, selected: true)
        .sheet(isPresented: $fullPlan) { planSheet }
    }

    /// Title, buttons and padding.
    private var reserved: CGFloat {
        if gate.kind == .approvePlan { return writing ? 170 : 125 }
        if answers { return 190 }
        return 85 + CGFloat(choices.count) * 34
    }

    private var title: String {
        switch gate.kind {
        case .approvePlan: return "Is this plan right?"
        case .question: return "\(gate.step.agent) has a question"
        case .blocked: return "\(gate.step.agent) can’t go on without you"
        case .limit: return gate.step == .review ? "Review still has findings" : "Checks still fail"
        case .missingReport: return "\(gate.step.agent) stopped without a result"
        case .missingOutput: return gate.step == .plan ? "There is no plan" : "No code was changed"
        case .stageFailed: return gate.step == .ready ? "The last check didn’t work" : "\(gate.step.title) didn’t work"
        case .notTested: return "The changes were not tested"
        case .weakEvidence: return "Some checks were not done as planned"
        case .codeChanged: return "Files changed when they should not"
        case .gitChanged: return "The branch or its last commit changed"
        }
    }

    // MARK: Text

    @ViewBuilder
    private var details: some View {
        VStack(alignment: .leading, spacing: 10) {
            if gate.kind == .approvePlan {
                if plan.isEmpty { Text(gate.message).font(.syBody) } else { MarkdownView(text: plan) }
                if let scenarios = run.lastReport(.plan)?.scenarios, !scenarios.isEmpty { PipelineScenarioList(scenarios: scenarios) }
            } else {
                Text(gate.message).font(.syBody).foregroundStyle(Color.syText).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                if gate.kind == .limit, gate.step == .test, let checks = run.lastReport(.test)?.checks, !checks.isEmpty {
                    PipelineEvidenceList(checks: checks)
                } else if gate.kind == .limit, gate.step == .review, let findings = run.lastReport(.review)?.findings, !findings.isEmpty {
                    PipelineFindingList(findings: findings)
                } else if gate.kind == .notTested, let checks = run.lastReport(.test)?.checks, !checks.isEmpty {
                    PipelineEvidenceList(checks: checks)
                } else {
                    ForEach(Array(gate.items.enumerated()), id: \.offset) { _, item in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text("•").foregroundStyle(Color.syMuted).accessibilityHidden(true)
                            Text(item).foregroundStyle(Color.syText).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        }
                        .font(.syCallout)
                    }
                }
            }
        }
    }

    private var planSheet: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    MarkdownView(text: plan)
                    if let scenarios = run.lastReport(.plan)?.scenarios, !scenarios.isEmpty { PipelineScenarioList(scenarios: scenarios) }
                }
                .padding(24)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            HStack {
                Text("Nothing is built until you approve.").font(.syCaption).foregroundStyle(Color.syMuted)
                Spacer()
                Button("Close") { fullPlan = false }.keyboardShortcut(.cancelAction)
                Button("Approve and build") {
                    fullPlan = false
                    center.approvePlan(run.id)
                }
                .buttonStyle(AgentGradientButtonStyle())
            }
            .padding(14)
        }
        .frame(width: 720, height: 640)
        .background(Color.syWindow)
    }

    // MARK: Buttons

    private struct Choice: Identifiable {
        let id: PipelineGate.Action
        let title: String
        let result: String
        let run: () -> Void
    }

    @ViewBuilder
    private var actions: some View {
        if gate.kind == .approvePlan {
            if writing {
                field("What should change?")
                HStack {
                    Button("Send to Planner") { send(.requestPlanChanges(trimmed)) }
                        .buttonStyle(AgentGradientButtonStyle(enabled: !trimmed.isEmpty))
                        .disabled(trimmed.isEmpty)
                    Button("Cancel") { writing = false }
                }
            } else {
                HStack(spacing: 8) {
                    Button("Approve and build") { center.approvePlan(run.id) }.buttonStyle(AgentGradientButtonStyle())
                    Button("Ask for changes") {
                        writing = true
                        focused = true
                    }
                    Text("No code has been written yet. After you approve, Builder starts.")
                        .font(.syCaption).foregroundStyle(Color.syMuted).lineLimit(2)
                }
            }
        } else if gate.actions.contains(.answer) {
            if answerInChat {
                Label("Answer it in the chat below.", systemImage: "arrow.down").font(.syCallout.weight(.medium)).foregroundStyle(Color.syAmberInk)
            } else {
                field("Your answer")
                HStack(spacing: 8) {
                    Button("Send and go on") { send(.answer(trimmed)) }
                        .buttonStyle(AgentGradientButtonStyle(enabled: !trimmed.isEmpty))
                        .disabled(trimmed.isEmpty)
                    Text("\(gate.step.agent) gets your answer and goes on in the same chat.").font(.syCaption).foregroundStyle(Color.syMuted)
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(choices) { choice in
                    HStack(spacing: 12) {
                        if choice.id == choices.first?.id {
                            Button(action: choice.run) { Text(choice.title).frame(width: 144) }.buttonStyle(AgentGradientButtonStyle())
                        } else {
                            Button(action: choice.run) { Text(choice.title).frame(width: 160) }
                        }
                        Text(choice.result).font(.syCallout).foregroundStyle(Color.syMuted).lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    private func field(_ prompt: String) -> some View {
        TextField(prompt, text: $text, axis: .vertical)
            .textFieldStyle(.roundedBorder)
            .lineLimit(2...4)
            .focused($focused)
    }

    private func send(_ event: PipelineEvent) { center.send(event, to: run.id) }

    private var choices: [Choice] { gate.actions.compactMap(choice) }

    private func choice(_ action: PipelineGate.Action) -> Choice? {
        let step = gate.step
        switch action {
        case .addRounds:
            if step == .review {
                return Choice(id: action, title: "One more round", result: "Builder fixes the findings, then Test and Review run again") { send(.addRounds(1)) }
            }
            return Choice(id: action, title: "Try 2 more rounds", result: "Builder tries again, then Test runs again") { send(.addRounds(2)) }
        case .retry:
            if step == .ready {
                // Ready is not a stage; stopping and resuming takes the snapshot again.
                return Choice(id: action, title: "Check again", result: "PullYard compares the code once more") {
                    send(.stop)
                    send(.resume)
                }
            }
            return Choice(id: action, title: "Run \(step.title) again", result: "\(step.agent) starts over in a new chat") { send(.retry(step)) }
        case .skip:
            guard run.canSkip(step) else { return nil }
            return Choice(id: action, title: "Skip \(step.title)", result: "The task goes on. The result will say that \(step.title) was skipped") { send(.skip(step)) }
        case .accept:
            let result: String
            switch gate.kind {
            case .gitChanged: result = "Choose this if you made the change yourself"
            case .limit: result = "The findings stay in the result, marked as accepted by you"
            default: result = "The result will say that you accepted it without full proof"
            }
            return Choice(id: action, title: "Accept and go on", result: result) { send(.accept) }
        case .restore:
            return Choice(id: action, title: "Undo these changes", result: "Puts the files back as they were before \(step.title)") { send(.restoreChanges) }
        case .keep:
            let again = run.requires(.test) && step != .plan ? "Test runs again on the changed code" : step == .plan ? "The plan is used with the changed files" : "\(step.title) runs again on the changed code"
            return Choice(id: action, title: "Keep them", result: again) { send(.keepChanges) }
        case .stop:
            return Choice(id: action, title: "Stop here", result: "Files stay as they are. You can resume later") { send(.stop) }
        case .approve, .requestChanges, .answer:
            return nil
        }
    }
}

// MARK: Results

struct PipelineScenarioList: View {
    let scenarios: [PipelineReport.Scenario]

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("What will be checked").font(.syCallout.weight(.semibold)).foregroundStyle(Color.syMuted)
            ForEach(scenarios) { s in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(s.title).font(.syCallout).foregroundStyle(Color.syText).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    PipelineEvidenceBadge(evidence: s.evidence)
                }
            }
        }
    }
}

struct PipelineEvidenceBadge: View {
    let evidence: PipelineEvidence

    var body: some View {
        Label(evidence.title, systemImage: evidence.icon)
            .font(.syCaption.weight(.medium))
            .foregroundStyle(evidence.color)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Capsule().fill(evidence.color.opacity(0.12)))
            .fixedSize()
            .help(evidence == .unconfirmed ? "PullYard found no proof that this check ran" : "PullYard confirmed how this was checked")
    }
}

/// Every check with how it was done, failed ones first.
struct PipelineEvidenceList: View {
    let checks: [PipelineReport.Check]

    private var sorted: [PipelineReport.Check] { checks.filter { !$0.passed } + checks.filter(\.passed) }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            ForEach(Array(sorted.enumerated()), id: \.offset) { _, check in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: check.passed ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .foregroundStyle(!check.passed ? Color.syRed : check.confirmed ? Color.syGreen : Color.syAmberInk)
                        .accessibilityLabel(check.passed ? "Passed" : "Failed")
                    VStack(alignment: .leading, spacing: 2) {
                        Text(check.title).font(.syCallout).foregroundStyle(Color.syText).fixedSize(horizontal: false, vertical: true)
                        if !check.passed, let detail = check.detail {
                            Text(detail).font(.syCaption).foregroundStyle(Color.syMuted).fixedSize(horizontal: false, vertical: true)
                        }
                        Text(check.command).font(.syCaption.monospaced()).foregroundStyle(Color.syDim).lineLimit(1).truncationMode(.middle)
                            .help(check.command)
                    }
                    .textSelection(.enabled)
                    Spacer(minLength: 8)
                    PipelineEvidenceBadge(evidence: check.evidence)
                }
            }
        }
    }
}

struct PipelineFindingList: View {
    let findings: [PipelineReport.Finding]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(findings.enumerated()), id: \.offset) { _, f in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(Color.syAmberInk).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(f.title).font(.syCallout.weight(.medium)).foregroundStyle(Color.syText)
                        if let file = f.file {
                            Text(file + (f.line.map { ":\($0)" } ?? "")).font(.syCaption.monospaced()).foregroundStyle(Color.syMuted)
                        }
                        if let detail = f.detail { Text(detail).font(.syCallout).foregroundStyle(Color.syMuted) }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                }
            }
        }
    }
}

/// The report of one round, opened from the bar above its chat.
struct PipelineReportView: View {
    let report: PipelineReport

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(report.verdict.title).font(.syHeadline).foregroundStyle(Color.syText)
                MarkdownView(text: report.summary)
                if !report.checks.isEmpty { PipelineEvidenceList(checks: report.checks) }
                if !report.scenarios.isEmpty { PipelineScenarioList(scenarios: report.scenarios) }
                if !report.findings.isEmpty { PipelineFindingList(findings: report.findings) }
                PipelineNoteList(title: "Questions", notes: report.questions)
                PipelineNoteList(title: "Not checked, or for later", notes: report.followUps)
                if let plan = report.planMarkdown {
                    Divider()
                    MarkdownView(text: plan)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(width: 460)
        .frame(maxHeight: 480)
    }
}

struct PipelineNoteList: View {
    let title: String
    let notes: [String]

    var body: some View {
        if !notes.isEmpty {
            VStack(alignment: .leading, spacing: 5) {
                Text(title).font(.syCallout.weight(.semibold)).foregroundStyle(Color.syMuted)
                ForEach(Array(notes.enumerated()), id: \.offset) { _, note in
                    Text("• " + note).font(.syCallout).foregroundStyle(Color.syText).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

/// The end of a run: what was proven, what was not, and the way to the diff.
struct PipelineReadyCard: View {
    let run: PipelineRun
    var onDiff: () -> Void
    var onPullRequest: () -> Void

    private var findingsOnly: Bool { run.kind == .reviewOnly }
    private var tested: Bool { run.requires(.test) && run.passTree != nil }
    private var checks: [PipelineReport.Check] { run.lastReport(.test)?.checks ?? [] }
    private var findings: [PipelineReport.Finding] { run.lastReport(.review)?.findings ?? [] }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.syTitle3.weight(.semibold)).foregroundStyle(Color.syText).accessibilityAddTraits(.isHeader)
                    Text(findingsOnly ? "The code was not changed." : "Nothing was committed or pushed. Look at the diff, then write below what to do next.")
                        .font(.syCallout).foregroundStyle(Color.syMuted)
                }
                warnings
                if let summary = run.lastReport(findingsOnly ? .review : .build)?.summary {
                    MarkdownView(text: summary)
                }
                if !checks.isEmpty {
                    section("Checks") { PipelineEvidenceList(checks: checks) }
                }
                if !findings.isEmpty {
                    section(findingsOnly ? "Findings" : "Open findings") { PipelineFindingList(findings: findings) }
                }
                PipelineNoteList(title: "Not checked, or for later", notes: run.kind.steps.compactMap { run.lastReport($0) }.flatMap(\.followUps))
                if !findingsOnly {
                    HStack(spacing: 10) {
                        Button("Review diff", action: onDiff).buttonStyle(AgentGradientButtonStyle())
                        Button(action: onPullRequest) { Label("Open pull request", systemImage: "arrow.triangle.pull") }
                            .controlSize(.large)
                            .help("An agent commits this task’s changes, pushes them and opens a pull request")
                    }
                }
            }
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .pyCardSurface(accent: .syGreen, selected: true)
            .frame(maxWidth: 680)
            .padding(20)
            .frame(maxWidth: .infinity)
        }
    }

    private var title: String {
        guard findingsOnly else { return "The changes are ready" }
        return findings.isEmpty ? "No problems found" : plural(findings.count, "thing", "things") + " to look at"
    }

    @ViewBuilder
    private var warnings: some View {
        let skipped = run.kind.steps.filter { run.skipped.contains($0) && $0 != .test }
        let accepted = run.kind.steps.filter { run.accepted.contains($0) && !run.skipped.contains($0) && $0 != .test }
        if !findingsOnly, !tested {
            warning(run.skipped.contains(.test) ? "Not tested. You skipped Test." : run.wentOn(without: .test) ? "Not fully tested. The task went on without it, so check this part yourself." : run.accepted.contains(.test) ? "Not tested as planned. You accepted this result." : "Not tested. Check it yourself before you commit.")
        }
        ForEach(skipped) { warning("You skipped \($0.title).") }
        ForEach(accepted) { warning("You accepted the \($0.title) result as it was.") }
    }

    private func warning(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle.fill")
            .font(.syCallout.weight(.medium)).foregroundStyle(Color.syAmberInk)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func section<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(title).font(.syCallout.weight(.semibold)).foregroundStyle(Color.syMuted).accessibilityAddTraits(.isHeader)
            content()
        }
    }
}
