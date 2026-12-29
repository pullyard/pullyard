import SwiftUI

/// The Pipeline tab of the right panel: every step of the task from top to bottom.
/// Clicking a step shows its chat in the middle.
struct PipelinePanel: View {
    let run: PipelineRun
    let center: PipelineCenter

    private var asking: Bool { center.isAsking(run) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                summary
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(run.kind.steps) { step in
                        row(step)
                        if step != run.kind.steps.last { connector(after: step) }
                    }
                }
                if run.kind.steps.contains(.test) {
                    Label("A failed check or a finding sends the task back to Build.", systemImage: "arrow.uturn.up")
                        .font(.syCaption).foregroundStyle(Color.syDim)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 10)
                }
            }
            .padding(12)
        }
    }

    // MARK: Summary

    private var summary: some View {
        let steps = run.kind.steps
        let index = (steps.firstIndex(of: run.step) ?? 0) + 1
        return VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .firstTextBaseline) {
                Text(run.kind.title).font(.syCallout.weight(.semibold)).foregroundStyle(Color.syText)
                Spacer(minLength: 8)
                Text(run.state == .ready ? "Done" : "Step \(index) of \(steps.count)")
                    .font(.syCaption.monospacedDigit()).foregroundStyle(Color.syMuted)
            }
            HStack(spacing: 4) {
                ForEach(steps) { step in
                    Capsule().fill(barColor(step)).frame(height: 4)
                }
            }
            .accessibilityHidden(true)
            Text(run.now(asking: asking))
                .font(.syCaption)
                .foregroundStyle(asking || run.state == .waiting ? Color.syAmberInk : Color.syMuted)
                .fixedSize(horizontal: false, vertical: true)
            if run.state != .ready, run.kind != .reviewOnly {
                Divider()
                Toggle(isOn: Binding(get: { run.isAuto }, set: { center.setAuto($0, run: run.id) })) {
                    Text("Run without me").font(.syCallout).foregroundStyle(Color.syText)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .toggleStyle(.switch)
                .controlSize(.small)
                .help("On: agents never wait for you, also not to approve the plan. Off: you are asked")
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.syText.opacity(0.05)))
        .animation(Motion.smooth, value: run.step)
    }

    private func barColor(_ step: PipelineStep) -> Color {
        switch run.status(of: step, asking: asking) {
        case .done: return .syGreen
        case .working: return step.color
        case .needsYou, .skipped, .accepted: return .syAmber
        case .stopped: return .syMuted
        case .waiting: return .syText.opacity(0.10)
        }
    }

    // MARK: Steps

    private func row(_ step: PipelineStep) -> some View {
        let status = run.status(of: step, asking: asking)
        let shown = step == center.displayedStep(run)
        return Button { center.select(step, in: run) } label: {
            HStack(spacing: 12) {
                PipelineStepMarker(step: step, status: status, size: 32)
                VStack(alignment: .leading, spacing: 2) {
                    Text(step.title)
                        .font(.syBody.weight(.semibold))
                        .foregroundStyle(status == .waiting ? Color.syMuted : Color.syText)
                    Text(run.detail(of: step, asking: asking))
                        .font(.syCaption)
                        .foregroundStyle(status == .needsYou ? Color.syAmberInk : status == .working ? step.color : Color.syMuted)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 4)
                time(step)
            }
            .multilineTextAlignment(.leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(shown ? Color.sySelected : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(PYPress(radius: 12))
        .contextMenu { PipelineStepActions(step: step, run: run, center: center) }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(shown ? [.isButton, .isSelected] : .isButton)
        .help(step.job)
    }

    /// Runs from one marker to the next, over the rows' own padding.
    private func connector(after step: PipelineStep) -> some View {
        let passed = [.done, .skipped, .accepted].contains(run.status(of: step))
        return Capsule()
            .fill(passed ? Color.syGreen.opacity(0.7) : Color.syLineStrong)
            .frame(width: 2, height: 20)
            .padding(.vertical, -5)
            .padding(.leading, 25)
            .accessibilityHidden(true)
    }

    /// How long the agents of this step have worked, over all rounds.
    @ViewBuilder
    private func time(_ step: PipelineStep) -> some View {
        let stages = run.stages.filter { $0.step == step }
        if stages.contains(where: { $0.isActive }), run.isWorking {
            TimelineView(.periodic(from: .now, by: 1)) { context in timeText(Self.seconds(stages, now: context.date)) }
        } else if !stages.isEmpty {
            timeText(Self.seconds(stages, now: nil))
        }
    }

    @ViewBuilder
    private func timeText(_ seconds: Int) -> some View {
        if seconds > 0 {
            Text(Duration.seconds(seconds).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .narrow, maximumUnitCount: 2)))
                .font(.syCaption.monospacedDigit())
                .foregroundStyle(Color.syDim)
                .fixedSize()
        }
    }

    /// Attempts without an end count only while they run (`now`).
    static func seconds(_ stages: [PipelineStage], now: Date?) -> Int {
        Int(stages.reduce(0.0) { sum, stage in
            guard let end = stage.endedAt ?? (stage.isActive ? now : nil) else { return sum }
            return sum + max(0, end.timeIntervalSince(stage.createdAt))
        })
    }
}

/// "Run again" and "Skip" for a step. `PipelineTaskView` asks before either happens.
struct PipelineStepActions: View {
    let step: PipelineStep
    let run: PipelineRun
    let center: PipelineCenter

    var body: some View {
        if run.canRetry(step) {
            Button("Run \(step.title) Again…", systemImage: "arrow.counterclockwise") { center.confirmRetry = step }
        }
        if run.canSkip(step) {
            Button("Skip \(step.title)…", systemImage: "forward") { center.confirmSkip = step }
        }
    }
}
