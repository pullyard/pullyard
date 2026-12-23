import SwiftUI

/// "New task" and the list of tasks at the top of the Agents column.
struct PipelineSidebarSection: View {
    let center: PipelineCenter
    let glass: Bool

    @AppStorage("agents.tasksCollapsed") private var collapsed = false
    @State private var removing: PipelineRun?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PipelineNewTaskRow(selected: center.composing, glass: glass) { center.composing = true }
                .padding(.horizontal, 4)
                .padding(.top, glass ? 6 : 4)
            if !center.runs.isEmpty {
                AgentSectionHeader(title: "Tasks", collapsed: $collapsed, count: center.runs.count) {
                    let waiting = center.runs.filter(center.needsYou).count
                    if waiting > 0 {
                        Text("\(waiting) \(waiting == 1 ? "needs" : "need") you").font(.syCaption2.weight(.semibold)).foregroundStyle(Color.syAmberInk)
                    }
                }
                ForEach(collapsed ? [] : center.runs) { run in
                    let selected = !center.composing && center.selectedRunID == run.id
                    PipelineRunRow(run: run, needsYou: center.needsYou(run), selected: selected, glass: glass)
                        .modifier(AgentRowChrome(glass: glass, glassRadius: 10, selected: selected, focused: false))
                        .onTapGesture { center.open(run.id) }
                        .accessibilityElement(children: .combine)
                        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
                        .accessibilityAction { center.open(run.id) }
                        .contextMenu { menu(run) }
                        .transition(.opacity)
                }
            }
        }
        .confirmationDialog(
            "Remove “\(removing?.title ?? "")” from the list?",
            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
            presenting: removing
        ) { run in
            Button("Remove", role: .destructive) { center.remove(run.id) }
            Button("Cancel", role: .cancel) {}
        } message: { run in
            Text((run.canStop ? "The agent stops. " : "") + "The plan and the reports of this task are deleted. The code stays in \(run.worktree).")
        }
    }

    @ViewBuilder
    private func menu(_ run: PipelineRun) -> some View {
        if run.isPaused {
            Button("Resume", systemImage: "play.fill") { center.send(.resume, to: run.id) }
        } else if run.canStop {
            Button("Stop", systemImage: "stop.fill") { center.send(.stop, to: run.id) }
        }
        Button("Show in Finder", systemImage: "folder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: run.worktree)]) }
        Divider()
        Button("Remove from List…", systemImage: "trash", role: .destructive) { removing = run }
    }
}

private struct PipelineRunRow: View {
    let run: PipelineRun
    let needsYou: Bool
    let selected: Bool
    let glass: Bool

    private var status: String {
        if needsYou { return run.gate?.kind == .approvePlan ? "Approve plan" : "Needs you" }
        switch run.state {
        case .created: return "Starting"
        case .running, .checking:
            guard run.step != .ready else { return "Last check" }
            let round = run.stages.last?.round ?? 1
            return round > 1 ? "\(run.step.title), round \(round)" : run.step.title
        case .waiting: return "Needs you"
        case .stopped: return "Stopped"
        case .interrupted: return "Interrupted"
        case .ready: return "Ready"
        }
    }

    var body: some View {
        HStack(spacing: glass ? 9 : 8) {
            glyph.frame(width: 12, height: 14)
            Text(run.title)
                .font(glass ? .sy(size: 13, weight: .semibold) : .syBody.weight(selected ? .semibold : .regular))
                .foregroundStyle(Color.syText)
                .lineLimit(1)
            Spacer(minLength: 6)
            Text(status)
                .font(glass ? .sy(size: 11.5) : .syCaption)
                .foregroundStyle(needsYou ? Color.syAmberInk : run.state == .ready ? Color.syGreen : Color.syMuted)
                .lineLimit(1)
                .fixedSize()
        }
        .padding(.horizontal, glass ? 10 : 2)
        .frame(height: glass ? 33 : 28)
        .help([run.title, run.ticket, (run.project as NSString).lastPathComponent, run.kind.title].compactMap { $0 }.joined(separator: "\n"))
    }

    @ViewBuilder
    private var glyph: some View {
        if needsYou {
            Circle().fill(Color.syAmber).frame(width: 7, height: 7)
        } else if run.isWorking || run.state == .created {
            GlassSpinner(size: 11)
        } else if run.state == .ready {
            Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)).foregroundStyle(Color.syGreen)
        } else {
            Image(systemName: "pause.fill").font(.system(size: 8, weight: .bold)).foregroundStyle(Color.syDim)
        }
    }
}

/// The twin of `AgentNewSessionRow`.
private struct PipelineNewTaskRow: View {
    let selected: Bool
    let glass: Bool
    let action: () -> Void
    @Environment(\.colorScheme) private var scheme
    @State private var hover = false

    var body: some View {
        Group {
            if glass {
                Button(action: action) {
                    label
                        .padding(.horizontal, 14)
                        .frame(height: 36)
                        .background { if hover || selected { Capsule().fill(AgentGlass.hover(dark: scheme == .dark)) } }
                        .contentShape(Capsule())
                        .pyGlassCapsule(outline: false)
                }
            } else {
                Button(action: action) {
                    label
                        .padding(.horizontal, 10)
                        .frame(height: 32)
                        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(hover || selected ? Color.syHover : Color.syRaised))
                        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(hover || selected ? Color.syLineStrong : Color.syLine))
                        .contentShape(Rectangle())
                }
            }
        }
        .buttonStyle(PYPress())
        .onScrollSafeHover { hover = $0 }
        .help("Agents plan, build, test and review a task step by step")
    }

    private var label: some View {
        HStack(spacing: glass ? 10 : 8) {
            Image(systemName: "checklist")
                .font(glass ? .sy(size: 14) : .syCallout.weight(.medium))
                .foregroundStyle(glass ? AgentGlass.coral : Color.syMuted)
                .frame(width: 15, height: 15)
            Text("New task")
                .font(glass ? .sy(size: 13, weight: .semibold) : .syBody.weight(.medium))
                .foregroundStyle(Color.syText)
            Spacer(minLength: 6)
            Text("Step by step").font(glass ? .sy(size: 11) : .syCaption).foregroundStyle(Color.syDim)
        }
    }
}
