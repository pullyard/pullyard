import SwiftUI

/// "How it works": every step of a pipeline in plain words.
struct PipelineHelpView: View {
    @State private var kind: PipelineKind

    init(kind: PipelineKind = .full) {
        _kind = State(initialValue: kind)
    }

    private var hasLoop: Bool { kind.steps.contains(.build) && kind.steps.contains(.test) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("How it works").font(.syTitle2.weight(.semibold)).foregroundStyle(Color.syText)
                        .accessibilityAddTraits(.isHeader)
                    Text("Each step has its own agent. PullYard moves the task to the next step, not the agent.")
                        .font(.syCallout).foregroundStyle(Color.syMuted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Picker("Pipeline", selection: Binding(get: { kind }, set: { next in withAnimation(Motion.fade) { kind = next } })) {
                    ForEach(PipelineKind.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .accessibilityLabel("Pipeline")
                VStack(alignment: .leading, spacing: 10) {
                    Text(kind.when).font(.syHeadline).foregroundStyle(Color.syText)
                    PipelineChain(kind: kind)
                }
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(kind.steps.enumerated()), id: \.element) { index, step in
                        PipelineHelpStep(number: index + 1, step: step, kind: kind, last: step == kind.steps.last)
                        if step == .plan {
                            marker("person.fill", .syAmberInk, title: "You approve the plan", text: "Only when “Run without me” is off. No code is written before that, and you can ask for changes.")
                        }
                        if step == .test, hasLoop {
                            marker("arrow.triangle.2.circlepath", .syTeal, title: "If a check fails, the task goes back to Build", text: "Up to \(PipelineKind.maxTestRounds) rounds. Then PullYard asks you what to do.")
                        }
                        if step == .review, kind != .reviewOnly {
                            marker("arrow.uturn.backward", .sySky, title: "If the reviewer finds a problem, it goes back to Build", text: "Then it is tested and reviewed again, up to \(PipelineKind.maxReviewRounds) reviews. Then PullYard asks you.")
                        }
                    }
                }
                rules
            }
            .frame(maxWidth: 720, alignment: .leading)
            .padding(28)
            .frame(maxWidth: .infinity)
        }
    }

    /// Something that happens between two steps, hung on the same line.
    private func marker(_ icon: String, _ color: Color, title: String, text: String) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: icon)
                .font(.syCaption.weight(.semibold))
                .foregroundStyle(color)
                .frame(width: 32, height: 24)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.syCallout.weight(.semibold)).foregroundStyle(color)
                Text(text).font(.syCallout).foregroundStyle(Color.syMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, 3)
            .padding(.bottom, 18)
        }
        .accessibilityElement(children: .combine)
    }

    private var rules: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Always true").font(.syHeadline).foregroundStyle(Color.syText)
                .accessibilityAddTraits(.isHeader)
            rule("lock.fill", "Agents never commit, push or open a pull request.")
            if kind.steps.contains(.build) { rule("person.fill", "Only one agent changes the code at a time.") }
            if kind.steps.contains(.test) { rule("checkmark.seal", "Every passed check shows how it was done: unit test, simulator or real device.") }
            rule("stop.circle", "You can stop at any time. Your files stay as they are.")
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.syText.opacity(0.04)))
    }

    private func rule(_ icon: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: icon).foregroundStyle(Color.syGreen).frame(width: 18).accessibilityHidden(true)
            Text(text).font(.syCallout).foregroundStyle(Color.syText)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}

private struct PipelineHelpStep: View {
    let number: Int
    let step: PipelineStep
    let kind: PipelineKind
    let last: Bool

    private var receives: String {
        switch (step, kind) {
        case (.build, .quick): return "The task and any failed checks"
        case (.build, .prototype): return "The task and the approved plan"
        case (.review, .reviewOnly): return "The changes and your task"
        case (.ready, .reviewOnly): return "The list of findings"
        default: return step.receives
        }
    }

    private var job: String {
        step == .ready && kind == .reviewOnly ? "You read the findings and decide what to fix." : step.job
    }

    private var limit: String {
        step == .ready && kind == .reviewOnly ? "The code was not changed" : step.limit
    }

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            VStack(spacing: 6) {
                IconTile(systemImage: step.icon, color: step.color, size: 32)
                if !last {
                    Capsule().fill(Color.syLineStrong).frame(width: 2).frame(maxHeight: .infinity)
                }
            }
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("\(number). \(step.title)").font(.syBody.weight(.semibold)).foregroundStyle(Color.syText)
                    Text(step.agent).font(.syCallout).foregroundStyle(step.color)
                }
                Text(job).font(.syCallout).foregroundStyle(Color.syText)
                    .fixedSize(horizontal: false, vertical: true)
                fact("tray.and.arrow.down", "Gets: " + receives)
                fact(step == .ready ? "hand.raised" : "nosign", limit)
            }
            .padding(.top, 6)
            .padding(.bottom, last ? 0 : 18)
            Spacer(minLength: 0)
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
    }

    private func fact(_ icon: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: icon).font(.syCaption).frame(width: 14)
            Text(text).font(.syCallout).fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(Color.syMuted)
    }
}
