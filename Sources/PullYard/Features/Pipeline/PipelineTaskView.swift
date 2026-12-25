import SwiftUI

/// Where a step stands, as the user sees it.
enum PipelineStepStatus: Equatable {
    case waiting, working, needsYou, done, skipped, accepted, stopped

    var icon: String? {
        switch self {
        case .waiting, .working: return nil
        case .needsYou: return "hand.raised.fill"
        case .done: return "checkmark"
        case .skipped: return "forward.fill"
        case .accepted: return "person.fill.checkmark"
        case .stopped: return "pause.fill"
        }
    }

    var ink: Color {
        switch self {
        case .needsYou, .skipped, .accepted: return .syAmberInk
        case .done: return .syOnAccent
        case .stopped: return .syMuted
        case .waiting, .working: return .syDim
        }
    }

    var fill: Color {
        switch self {
        case .done: return .syGreenFill
        case .needsYou, .skipped, .accepted: return .syAmber.opacity(0.18)
        default: return .syText.opacity(0.07)
        }
    }
}

extension PipelineRun {
    var isWorking: Bool { state == .running || state == .checking }
    var isPaused: Bool { state == .stopped || state == .interrupted }
    var canStop: Bool { isWorking || state == .waiting }

    /// `asking`: the agent waits for an answer or a permission in its chat.
    func status(of s: PipelineStep, asking: Bool = false) -> PipelineStepStatus {
        if skipped.contains(s) { return .skipped }
        if s == step {
            switch state {
            case .created: return .waiting
            case .running, .checking: return asking ? .needsYou : .working
            case .waiting: return .needsYou
            case .stopped, .interrupted: return .stopped
            case .ready: return .done
            }
        }
        if accepted.contains(s) { return .accepted }
        let order = kind.steps
        return (order.firstIndex(of: s) ?? 0) < (order.firstIndex(of: step) ?? 0) ? .done : .waiting
    }

    /// "2 of 6" while rounds count, nil for the first round of a step without a limit.
    func roundText(_ s: PipelineStep) -> String? {
        guard let stage = stages.last(where: { $0.step == s }) else { return nil }
        if let limit = limit(s) { return "Round \(stage.round) of \(limit)" }
        return stage.round > 1 ? "Round \(stage.round)" : nil
    }

    /// One line under the step's name.
    func detail(of s: PipelineStep, asking: Bool = false) -> String {
        switch status(of: s, asking: asking) {
        case .skipped: return "Skipped by you"
        case .accepted: return wentOn(without: s) ? "Not fully checked" : "Accepted by you"
        case .stopped: return state == .stopped ? "Stopped by you" : "Interrupted"
        case .needsYou:
            guard let gate else { return "Answer in the chat" }
            return gate.kind == .approvePlan ? "Waiting for your approval" : "Needs your decision"
        case .working: return roundText(s) ?? (s == .ready ? "Last check" : "Working")
        case .done: return result(of: s)
        case .waiting: return lastReport(s) == nil ? "Not started" : "Last round: " + result(of: s).lowercasedFirst
        }
    }

    private func result(of s: PipelineStep) -> String {
        switch s {
        case .plan: return planApproved && !isAuto ? "Approved by you" : "Plan written"
        case .build: return "Code written"
        case .test:
            guard let checks = lastReport(.test)?.checks, !checks.isEmpty else { return "No checks ran" }
            return "\(checks.filter(\.passed).count) of \(checks.count) checks passed"
        case .review:
            let count = lastReport(.review)?.findings.count ?? 0
            return count == 0 ? "No problems found" : plural(count, "finding", "findings")
        case .ready: return kind == .reviewOnly ? "Findings are ready" : "Look at the diff"
        }
    }

    /// The one sentence that says what is happening.
    func now(asking: Bool = false) -> String {
        switch state {
        case .created: return "Getting ready"
        case .checking: return "Checking that nothing changed after the last step"
        case .stopped: return "Stopped. Your files are kept as they are."
        case .interrupted: return "Interrupted during \(step.title). Nothing runs until you press Resume."
        case .ready: return kind == .reviewOnly ? "Done. The findings are ready." : "Done. Nothing was committed or pushed."
        case .waiting:
            guard let gate else { return "Waiting for you" }
            return gate.kind == .approvePlan ? "Waiting for you to approve the plan" : gate.kind == .question ? "\(gate.step.agent) has a question" : gate.kind == .blocked ? "\(gate.step.agent) needs an answer from you" : "Waiting for your decision"
        case .running:
            if asking { return "\(step.agent) needs an answer from you" }
            let round = stages.last?.round ?? 1
            switch step {
            case .plan: return "Planner is reading the code and writing a plan"
            case .build:
                let previous = stages.dropLast().last { $0.report != nil }
                if previous?.step == .test { return "Builder is fixing the failed checks" }
                if previous?.step == .review { return "Builder is fixing what Reviewer found" }
                return "Builder is writing the code"
            case .test: return "Tester is checking the changes" + (round > 1 ? " again" : "")
            case .review: return "Reviewer is reading the changes" + (round > 1 ? " again" : "")
            case .ready: return "Almost ready"
            }
        }
    }

    /// "Round 2", or "Round 2, attempt 2" when an attempt ended without a result.
    func roundLabel(_ stage: PipelineStage) -> String {
        let same = stages.filter { $0.step == stage.step && $0.round == stage.round }
        guard same.count > 1, let i = same.firstIndex(where: { $0.id == stage.id }) else { return "Round \(stage.round)" }
        return "Round \(stage.round), attempt \(i + 1)"
    }
}

private extension String {
    var lowercasedFirst: String { prefix(1).lowercased() + dropFirst() }
}

struct PipelineStepMarker: View {
    let step: PipelineStep
    let status: PipelineStepStatus
    var size: CGFloat = 24
    @State private var spin = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var working: Bool { status == .working }

    var body: some View {
        ZStack {
            Circle().fill(working ? step.color.opacity(0.16) : status.fill)
            Image(systemName: status.icon ?? step.icon)
                .font(.system(size: size * 0.42, weight: working ? .semibold : .bold))
                .foregroundStyle(working ? step.color : status.ink)
            if working {
                Circle().inset(by: 1).stroke(step.color.opacity(0.25), lineWidth: 2)
                Circle().inset(by: 1).trim(from: 0, to: 0.3)
                    .stroke(step.color, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    .rotationEffect(.degrees(spin ? 360 : 0))
                    .animation(reduceMotion ? nil : .linear(duration: 1.2).repeatForever(autoreverses: false), value: spin)
                    .onAppear { spin = true }
                    .onDisappear { spin = false }
            } else if status == .needsYou {
                Circle().inset(by: 1).stroke(Color.syAmber.opacity(0.7), lineWidth: 1.5)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// One task in the Agents section: the chat of the chosen step. The steps are in the right panel
/// (`PipelinePanel`), or in a line above the chat while that panel is not on screen.
struct PipelineTaskView<Chat: View>: View {
    let run: PipelineRun
    let center: PipelineCenter
    /// The steps are on screen in the right panel.
    let stepsInPanel: Bool
    @ViewBuilder let chat: (ClaudeTab) -> Chat

    @State private var showHelp = false
    @State private var showResult = false

    init(run: PipelineRun, center: PipelineCenter, stepsInPanel: Bool = false, @ViewBuilder chat: @escaping (ClaudeTab) -> Chat) {
        self.run = run
        self.center = center
        self.stepsInPanel = stepsInPanel
        self.chat = chat
    }

    // MARK: What is shown

    private var currentStage: PipelineStage? { center.stageOfStep(run) }
    private var shownStage: PipelineStage? { center.displayedStage(run) }
    private var shownStep: PipelineStep { center.displayedStep(run) }
    private var showsCurrent: Bool { shownStep == run.step && shownStage?.id == currentStage?.id }
    private var currentTab: ClaudeTab? { currentStage.flatMap { center.tab(for: $0, in: run) } }
    private var asking: Bool { center.isAsking(run) }

    private func follow() {
        showResult = false
        center.open(run.id)
    }

    // MARK: Body

    var body: some View {
        VStack(spacing: 0) {
            header
            if let error = center.errors[run.id] { errorBar(error) }
            line
            if !stepsInPanel {
                strip
                line
            }
            middle
        }
        .onChange(of: run.id) { _, _ in
            showResult = false
            center.confirmRetry = nil
            center.confirmSkip = nil
        }
        .onChange(of: shownStep) { _, _ in showResult = false }
        .confirmationDialog(
            "Run \(center.confirmRetry?.title ?? "") again?",
            isPresented: Binding(get: { center.confirmRetry != nil }, set: { if !$0 { center.confirmRetry = nil } }),
            presenting: center.confirmRetry
        ) { step in
            Button("Run Again") {
                follow()
                center.send(.retry(step), to: run.id)
            }
            Button("Cancel", role: .cancel) {}
        } message: { step in
            Text(retryMessage(step))
        }
        .confirmationDialog(
            "Skip \(center.confirmSkip?.title ?? "")?",
            isPresented: Binding(get: { center.confirmSkip != nil }, set: { if !$0 { center.confirmSkip = nil } }),
            presenting: center.confirmSkip
        ) { step in
            Button("Skip") {
                follow()
                center.send(.skip(step), to: run.id)
            }
            Button("Cancel", role: .cancel) {}
        } message: { step in
            Text("The task goes on without \(step.title). The result will say that it was skipped.")
        }
    }

    private func retryMessage(_ step: PipelineStep) -> String {
        let later = run.kind.steps.drop { $0 != step }.dropFirst().filter { $0 != .ready }.map(\.title)
        let then = later.isEmpty ? "" : " Then \(later.joined(separator: " and ")) \(later.count == 1 ? "runs" : "run") again."
        return "\(step.agent) starts over in a new chat.\(then) The code stays as it is now."
    }

    private var line: some View { Rectangle().fill(Color.syLine).frame(height: 1) }

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(run.title).font(.syHeadline).foregroundStyle(Color.syText).lineLimit(1)
                        .layoutPriority(1)
                        .help(run.title)
                    Text([run.ticket, (run.project as NSString).lastPathComponent, run.kind.title].compactMap { $0 }.joined(separator: "  ·  "))
                        .font(.syCaption).foregroundStyle(Color.syMuted).lineLimit(1)
                }
                HStack(spacing: 7) {
                    nowGlyph.frame(width: 13, height: 13)
                    Text(run.now(asking: asking)).font(.syCallout).foregroundStyle(Color.syText).lineLimit(1)
                }
                .accessibilityElement(children: .combine)
            }
            Spacer(minLength: 8)
            Button { showHelp.toggle() } label: { Image(systemName: "questionmark.circle") }
                .buttonStyle(.borderless)
                .foregroundStyle(Color.syMuted)
                .help("How it works")
                .accessibilityLabel("How it works")
                .popover(isPresented: $showHelp, arrowEdge: .bottom) {
                    PipelineHelpView(kind: run.kind).frame(width: 560, height: 560)
                }
            if !run.isWorking, run.state != .created {
                Button { center.askArchive(run.id, from: .task) } label: { Label(center.archiving.contains(run.id) ? "Archiving…" : "Archive", systemImage: "archivebox") }
                    .disabled(center.archiving.contains(run.id))
                    .help("Deletes the chats, worktree, simulators and files this task made. It asks first.")
                    .pipelineArchiveDialog(center, place: .task)
            }
            if run.isPaused {
                Button("Resume") { center.send(.resume, to: run.id) }
                    .buttonStyle(AgentGradientButtonStyle())
                    .help("Goes on from \(run.step.title)")
            } else if run.canStop {
                Button { center.send(.stop, to: run.id) } label: { Label("Stop", systemImage: "stop.fill") }
                    .help("Stops the agent. Your files stay as they are.")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private var nowGlyph: some View {
        if asking || run.state == .waiting {
            Image(systemName: "hand.raised.fill").foregroundStyle(Color.syAmberInk).font(.syCaption)
        } else if run.isPaused {
            Image(systemName: "pause.circle.fill").foregroundStyle(Color.syMuted).font(.syCaption)
        } else if run.state == .ready {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.syGreen).font(.syCaption)
        } else {
            GlassSpinner(size: 11)
        }
    }

    private func errorBar(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Color.syRed).accessibilityHidden(true)
            Text(text).font(.syCallout).foregroundStyle(Color.syText).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button { center.clearError(run.id) } label: { Image(systemName: "xmark") }
                .buttonStyle(.borderless)
                .accessibilityLabel("Dismiss")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Color.syRed.opacity(0.08))
    }

    // MARK: Steps

    private var strip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(run.kind.steps) { step in
                    let status = run.status(of: step, asking: asking)
                    let shown = step == shownStep
                    if step != run.kind.steps.first {
                        Image(systemName: "chevron.right").font(.syCaption2).foregroundStyle(Color.syDim).accessibilityHidden(true)
                    }
                    Button { center.select(step, in: run) } label: {
                        HStack(spacing: 6) {
                            PipelineStepMarker(step: step, status: status, size: 18)
                            Text(step.title)
                                .font(.syCallout.weight(shown ? .semibold : .medium))
                                .foregroundStyle(status == .waiting ? Color.syMuted : Color.syText)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(Capsule().fill(shown ? Color.sySelected : .clear))
                        .contentShape(Capsule())
                    }
                    .buttonStyle(PYPress())
                    .contextMenu { PipelineStepActions(step: step, run: run, center: center) }
                    .accessibilityLabel("\(step.title), \(run.detail(of: step, asking: asking))")
                    .accessibilityAddTraits(shown ? .isSelected : [])
                    .help(run.detail(of: step, asking: asking))
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: Middle

    private var middle: some View {
        GeometryReader { geo in
            VStack(spacing: 0) {
                viewingBar
                line
                if showsCurrent, run.state == .waiting, let gate = run.gate {
                    PipelineGateCard(run: run, gate: gate, center: center, answerInChat: currentTab?.needsAttention == true, height: geo.size.height * 0.45)
                        .id(gate.id)
                        .padding(12)
                    line
                } else if showsCurrent, asking {
                    notice("\(run.step.agent) needs an answer from you. Give it in the chat below.")
                    line
                }
                content.frame(maxWidth: .infinity, maxHeight: .infinity)
                if center.canTalk(run) {
                    PipelineTalkField(run: run, center: center).id(run.id)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func notice(_ text: String) -> some View {
        Label(text, systemImage: "hand.raised.fill")
            .font(.syCallout.weight(.medium))
            .foregroundStyle(Color.syAmberInk)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Color.syAmber.opacity(0.10))
    }

    /// Says whose chat this is, and leads back to the step that runs now.
    private var viewingBar: some View {
        HStack(spacing: 8) {
            Image(systemName: shownStep.icon).foregroundStyle(shownStep.color).accessibilityHidden(true)
            Text(shownStep == .ready ? shownStep.title : "\(shownStep.title) · \(shownStep.agent)")
                .font(.syCallout.weight(.semibold)).foregroundStyle(Color.syText).lineLimit(1)
            rounds
            if let report = shownStage?.report, shownStep != .ready {
                Button("Result") { showResult.toggle() }
                    .controlSize(.small)
                    .popover(isPresented: $showResult, arrowEdge: .bottom) { PipelineReportView(report: report) }
            }
            Spacer(minLength: 6)
            if !showsCurrent {
                Button(action: follow) {
                    Label("Go to current step: \(run.step.title)", systemImage: "arrow.right")
                }
                .controlSize(.small)
                .help(run.now(asking: asking))
            }
            if run.canRetry(shownStep) || run.canSkip(shownStep) {
                Menu { PipelineStepActions(step: shownStep, run: run, center: center) } label: { Image(systemName: "ellipsis") }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("Run again or skip")
                    .accessibilityLabel("Step actions")
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 36)
        .background(showsCurrent ? Color.clear : Color.syText.opacity(0.04))
    }

    @ViewBuilder
    private var rounds: some View {
        let all = run.stages.filter { $0.step == shownStep }
        if let shownStage, all.count > 1 {
            Menu {
                ForEach(all.reversed()) { stage in
                    Button {
                        if stage.id == currentStage?.id { return follow() }
                        center.display(stage, in: run)
                    } label: {
                        let text = run.roundLabel(stage) + (stage.report.map { ": " + $0.verdict.title } ?? "")
                        if stage.id == shownStage.id { Label(text, systemImage: "checkmark") } else { Text(text) }
                    }
                }
            } label: {
                Text(run.roundLabel(shownStage)).font(.syCallout)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Look at an earlier round")
        }
    }

    @ViewBuilder
    private var content: some View {
        if shownStep == .ready {
            if run.state == .ready {
                PipelineReadyCard(run: run, onDiff: { center.showDiff(run.id) }, onPullRequest: { center.openPullRequest(run.id) })
            } else if run.state == .checking {
                VStack(spacing: 12) {
                    GlassSpinner(size: 18)
                    Text("Checking that the code is still the code that was tested and reviewed").font(.syCallout).foregroundStyle(Color.syMuted)
                }
                .multilineTextAlignment(.center)
                .padding(24)
            } else {
                PipelineStepIntro(step: .ready, note: nil)
            }
        } else if let stage = shownStage {
            if let tab = center.tab(for: stage, in: run) {
                chat(tab).id(tab.id)
            } else {
                PipelineStepIntro(step: shownStep, note: stage.isActive ? "\(shownStep.agent) is starting" : "The chat of this round is not available.")
            }
        } else {
            PipelineStepIntro(step: shownStep, note: run.skipped.contains(shownStep) ? "You skipped this step." : "This step has not started yet.")
        }
    }
}

/// Writing to a task whose agents are done or stopped. The answer comes in an ordinary chat.
private struct PipelineTalkField: View {
    let run: PipelineRun
    let center: PipelineCenter
    @State private var text = ""
    @FocusState private var focused: Bool

    private var empty: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        HStack(alignment: .bottom, spacing: 10) {
            TextField("Ask a question or say what to do, for example commit and push", text: $text, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.syBody)
                .foregroundStyle(Color.syText)
                .lineLimit(1...8)
                .focused($focused)
                .onSubmit(send)
                .padding(.vertical, 5)
                .accessibilityLabel("Message about this task")
            Button(action: send) {
                Image(systemName: "arrow.up").font(.system(size: 13, weight: .bold)).foregroundStyle(empty ? Color.syMuted : Color.white)
                    .frame(width: 28, height: 28)
                    .background(Circle().fill(empty ? Color.syText.opacity(0.08) : Color.syAgentFill))
            }
            .buttonStyle(PYPress())
            .disabled(empty)
            .help("Send. Opens a chat that knows this task.")
            .accessibilityLabel("Send")
        }
        .padding(.leading, 14)
        .padding(.trailing, 6)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(Color.syText.opacity(0.06)))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(focused ? Color.syAccent.opacity(0.6) : Color.syLine))
        .contentShape(Rectangle())
        .onTapGesture { focused = true }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private func send() {
        guard !empty else { return }
        let message = text
        text = ""
        center.talk(message, run: run.id)
    }
}

/// What a step does, shown while it has no chat.
private struct PipelineStepIntro: View {
    let step: PipelineStep
    let note: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 10) {
                    Image(systemName: step.icon).font(.syTitle3).foregroundStyle(step.color).accessibilityHidden(true)
                    Text(step.title).font(.syTitle3.weight(.semibold)).foregroundStyle(Color.syText)
                }
                if let note { Text(note).font(.syBody).foregroundStyle(Color.syMuted) }
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 8) {
                    fact("Does", step.job)
                    fact("Gets", step.receives)
                    fact("Limits", step.limit)
                }
            }
            .padding(28)
            .frame(maxWidth: 560, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
    }

    private func fact(_ name: String, _ text: String) -> some View {
        GridRow {
            Text(name).font(.syCallout.weight(.semibold)).foregroundStyle(Color.syMuted)
            Text(text).font(.syCallout).foregroundStyle(Color.syText).fixedSize(horizontal: false, vertical: true)
        }
    }
}
