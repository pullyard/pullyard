import SwiftUI

/// The steps of a pipeline in one line: what runs, what loops and where the user is asked.
struct PipelineChain: View {
    let kind: PipelineKind
    var compact = false
    /// Nobody approves the plan then.
    var auto = false

    private var spoken: String {
        kind.steps.map { step in
            switch step {
            case .plan: return auto ? "Plan" : "Plan, then you approve"
            case .build where kind.steps.contains(.test): return "Build, repeats with Test"
            default: return step.title
            }
        }
        .joined(separator: ", then ")
    }

    var body: some View {
        // Narrow places get a second line instead of cut-off ends.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: compact ? 5 : 7) { parts }.fixedSize()
            FlowLayout(spacing: compact ? 5 : 7, lineSpacing: 7) { parts }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Steps: " + spoken)
    }

    private var parts: some View {
        ForEach(Array(kind.steps.enumerated()), id: \.element) { index, step in
            if index > 0 { link(into: step) }
            chip(step.title, icon: step.icon, color: step.color)
            if step == .plan, !auto {
                arrow("arrow.right")
                approval
            }
        }
    }

    private func link(into step: PipelineStep) -> some View {
        arrow(step == .test ? "arrow.left.arrow.right" : "arrow.right")
    }

    private func arrow(_ name: String) -> some View {
        Image(systemName: name)
            .font(.syCaption2.weight(.semibold))
            .foregroundStyle(Color.syDim)
    }

    private func chip(_ title: String, icon: String, color: Color) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon).foregroundStyle(color)
            Text(title).foregroundStyle(Color.syText)
        }
        .font((compact ? Font.syCaption2 : .syCaption).weight(.medium))
        .padding(.horizontal, compact ? 6 : 8)
        .padding(.vertical, compact ? 3 : 4)
        .background(Capsule().fill(Color.syText.opacity(0.06)))
    }

    /// Outlined, not filled: this is the user's turn, not an agent's.
    private var approval: some View {
        HStack(spacing: 4) {
            Image(systemName: "person.fill")
            Text("You approve")
        }
        .font((compact ? Font.syCaption2 : .syCaption).weight(.semibold))
        .foregroundStyle(Color.syAmberInk)
        .padding(.horizontal, compact ? 6 : 8)
        .padding(.vertical, compact ? 3 : 4)
        .overlay(Capsule().strokeBorder(Color.syAmber.opacity(0.6), lineWidth: 1))
    }
}

struct PipelineNewTaskView: View {
    struct Project: Identifiable, Hashable {
        /// The folder's path.
        let id: String
        let name: String
    }

    struct Account: Identifiable, Hashable {
        let id: String
        let name: String
    }

    let projects: [Project]
    let accounts: [Account]
    let models: [AgentModelChoice]
    /// Creates the task. Returns what went wrong, or nil.
    let onStart: (PipelineDraft) async -> String?
    let onCancel: () -> Void

    @State private var text: String
    @State private var project: String
    @State private var account: String
    @State private var kind: PipelineKind
    @State private var chosen: [String: String]
    @State private var worktree: String?
    @AppStorage(PipelineAutoToggle.key) private var auto = true
    @State private var added: [Project] = []
    @State private var showAdvanced = false
    @State private var starting = false
    @State private var error: String?
    @FocusState private var editing: Bool
    private let ticket: String?

    /// `draft` fills the form in, for example from a Jira ticket.
    init(projects: [Project], accounts: [Account], models: [AgentModelChoice] = [], draft: PipelineDraft? = nil, onStart: @escaping (PipelineDraft) async -> String?, onCancel: @escaping () -> Void) {
        self.projects = projects
        self.accounts = accounts
        self.models = models
        self.onStart = onStart
        self.onCancel = onCancel
        ticket = draft?.ticket
        _text = State(initialValue: draft?.text ?? "")
        _project = State(initialValue: draft?.project ?? projects.first?.id ?? "")
        _account = State(initialValue: draft?.profileID ?? accounts.first?.id ?? "")
        _kind = State(initialValue: draft?.kind ?? .full)
        _chosen = State(initialValue: draft?.models ?? [:])
        _worktree = State(initialValue: draft?.worktree)
        if let path = draft?.project, !path.isEmpty, !projects.contains(where: { $0.id == path }) {
            _added = State(initialValue: [Project(id: path, name: (path as NSString).lastPathComponent)])
        }
    }

    private var allProjects: [Project] { added + projects }
    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canStart: Bool { !trimmed.isEmpty && !project.isEmpty && !starting }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("New task").font(.syTitle2.weight(.semibold)).foregroundStyle(Color.syText)
                            .accessibilityAddTraits(.isHeader)
                        Text("Say what you need. Agents do the work step by step, and you decide at the end.")
                            .font(.syCallout).foregroundStyle(Color.syMuted)
                    }
                    taskSection
                    kindSection
                    PipelinePlaceCard(project: project.isEmpty ? nil : project, kind: kind, worktree: $worktree)
                    if kind != .reviewOnly { PipelineAutoToggle(auto: $auto) }
                    promise
                    advanced
                }
                .frame(maxWidth: 720, alignment: .leading)
                .padding(28)
                .frame(maxWidth: .infinity)
            }
            Divider()
            footer
        }
        .onAppear { editing = true }
    }

    // MARK: Task

    private var taskSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            heading("What should be done?")
            ZStack(alignment: .topLeading) {
                TextEditor(text: $text)
                    .font(.syBody)
                    .scrollContentBackground(.hidden)
                    .focused($editing)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 10)
                    .accessibilityLabel("Task")
                if text.isEmpty {
                    Text("For example: the app crashes when I log in without a network. Show an error instead.\nYou can also paste a ticket.")
                        .font(.syBody)
                        .foregroundStyle(Color.syDim)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .frame(height: 116)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.syRaised))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(editing ? Color.syAccent.opacity(0.55) : Color.syLineStrong, lineWidth: 1)
            )
            HStack(spacing: 20) {
                HStack(spacing: 8) {
                    if !allProjects.isEmpty {
                        picker("Project", icon: "folder", selection: $project, options: allProjects.map { ($0.id, $0.name) })
                    }
                    Button("Choose folder…", action: chooseFolder)
                }
                if accounts.count > 1 {
                    picker("Claude account", icon: "person.crop.circle", selection: $account, options: accounts.map { ($0.id, $0.name) })
                }
                Spacer(minLength: 0)
            }
        }
    }

    private func picker(_ title: String, icon: String, selection: Binding<String>, options: [(id: String, name: String)]) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon).foregroundStyle(Color.syMuted).accessibilityHidden(true)
            Picker(title, selection: selection) {
                ForEach(options, id: \.id) { Text($0.name).tag($0.id) }
            }
            .pickerStyle(.menu)
            .fixedSize()
        }
        .font(.syCallout)
    }

    // MARK: Pipeline

    private var kindSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            heading("How should agents work on it?")
            VStack(spacing: 8) {
                ForEach(PipelineKind.allCases) { option in
                    PipelineKindCard(kind: option, auto: auto, selected: option == kind) {
                        withAnimation(Motion.fade) { kind = option }
                    }
                }
            }
        }
    }

    private var promise: some View {
        VStack(alignment: .leading, spacing: 10) {
            note("person.fill.questionmark", .syAmberInk, title: "When you’ll be asked", text: kind.asks(auto: auto))
            note("lock.fill", .syGreen, title: "Nothing is committed or pushed", text: kind == .reviewOnly ? "Reviewer only reads." : "You look at the diff and commit yourself.")
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.syText.opacity(0.04)))
    }

    private func note(_ icon: String, _ color: Color, title: String, text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: icon).foregroundStyle(color).frame(width: 18).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.syCallout.weight(.semibold)).foregroundStyle(Color.syText)
                Text(text).font(.syCallout).foregroundStyle(Color.syMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: Advanced

    private var advanced: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button {
                withAnimation(Motion.smooth) { showAdvanced.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.syCaption.weight(.semibold))
                        .rotationEffect(.degrees(showAdvanced ? 90 : 0))
                    Text("Advanced").font(.syCallout.weight(.medium))
                    Text("Models").font(.syCallout).foregroundStyle(Color.syDim)
                }
                .foregroundStyle(Color.syMuted)
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(PYPress())
            .accessibilityLabel("Advanced: models")
            .accessibilityValue(showAdvanced ? "Expanded" : "Collapsed")
            if showAdvanced {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 10) {
                    ForEach(kind.steps.filter { $0 != .ready }) { step in
                        GridRow {
                            Text(step.agent).foregroundStyle(Color.syMuted)
                            Picker(step.agent, selection: Binding(get: { chosen[step.rawValue] ?? "" }, set: { chosen[step.rawValue] = $0.isEmpty ? nil : $0 })) {
                                Text("Default").tag("")
                                ForEach(models, id: \.value) { Text($0.displayName).tag($0.value) }
                            }
                            .labelsHidden()
                            .fixedSize()
                        }
                    }
                }
                .font(.syCallout)
                .padding(.leading, 18)
                .transition(.reveal)
            }
        }
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: 12) {
            if starting {
                GlassSpinner(size: 13)
                Text(kind == .reviewOnly ? "Starting" : worktree == nil ? "Making a copy of the project" : "Starting").font(.syCaption).foregroundStyle(Color.syMuted)
            } else if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill").font(.syCallout).foregroundStyle(Color.syRed)
                    .lineLimit(3).textSelection(.enabled)
            } else if trimmed.isEmpty {
                Text("Describe the task to start").font(.syCaption).foregroundStyle(Color.syMuted)
            } else if project.isEmpty {
                Text("Choose a project folder to start").font(.syCaption).foregroundStyle(Color.syMuted)
            }
            Spacer(minLength: 0)
            Button("Cancel", action: onCancel)
                .keyboardShortcut(.cancelAction)
                .controlSize(.large)
                .disabled(starting)
            Button(action: start) { Label("Start", systemImage: "play.fill") }
                .buttonStyle(AgentGradientButtonStyle(enabled: canStart))
                .disabled(!canStart)
                .keyboardShortcut(.return, modifiers: .command)
                .help("Start (⌘↩)")
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 14)
    }

    private func start() {
        guard canStart else { return }
        starting = true
        error = nil
        let steps = Set(kind.steps.map(\.rawValue))
        let draft = PipelineDraft(text: trimmed, project: project, kind: kind, profileID: account.isEmpty ? nil : account, ticket: ticket, models: chosen.filter { steps.contains($0.key) }, worktree: worktree, auto: auto)
        Task {
            error = await onStart(draft)
            starting = false
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Choose"
        panel.message = "Choose the project folder. It has to be a git repository."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        if !allProjects.contains(where: { $0.id == url.path }) { added.insert(Project(id: url.path, name: url.lastPathComponent), at: 0) }
        project = url.path
    }

    private func heading(_ title: String) -> some View {
        Text(title).font(.syHeadline).foregroundStyle(Color.syText)
            .accessibilityAddTraits(.isHeader)
    }
}

private struct PipelineKindCard: View {
    let kind: PipelineKind
    let auto: Bool
    let selected: Bool
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.syTitle3)
                    .foregroundStyle(selected ? Color.syAccent : Color.syDim)
                VStack(alignment: .leading, spacing: 9) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(kind.title).font(.syBody.weight(.semibold)).foregroundStyle(Color.syText)
                        Text(kind.when).font(.syCallout).foregroundStyle(Color.syMuted)
                    }
                    PipelineChain(kind: kind, auto: auto)
                }
                Spacer(minLength: 0)
            }
            .padding(12)
            .pyCardSurface(hover: hover, selected: selected)
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(PYPress(radius: 12))
        .onHover { hover = $0 }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }
}
