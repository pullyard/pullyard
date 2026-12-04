import SwiftUI

struct AgentQuestionCard: View {
    let permission: PYLinkPermission
    let questions: [PYLinkQuestion]
    let submit: ([String: String]) -> Void
    let skip: () -> Void
    @State private var picked: [String: [String]] = [:]
    @State private var other: [String: String] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label(questions.count > 1 ? "The agent has questions" : "The agent has a question", systemImage: "questionmark.bubble.fill")
                .mobileFont(size: 14, weight: .semibold)
                .foregroundStyle(MobileTheme.accent)
            ForEach(Array(questions.enumerated()), id: \.offset) { _, question in
                questionView(question)
            }
            PYGlassGroup(spacing: 8) {
                HStack(spacing: 8) {
                    Button { submit(answers) } label: {
                        Text("Send answer").mobileFont(size: 15, weight: .semibold).foregroundStyle(.white)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .contentShape(Capsule())
                            .pyGlass(in: Capsule(), tint: MobileTheme.accentFill, interactive: true, fallback: MobileTheme.accentFill)
                    }
                    .buttonStyle(.pyPlain)
                    .disabled(!complete)
                    .opacity(complete ? 1 : 0.5)
                    Button(action: skip) {
                        Text("Skip").mobileFont(size: 15, weight: .semibold).foregroundStyle(MobileTheme.ink)
                            .padding(.horizontal, 20)
                            .frame(minHeight: 44)
                            .contentShape(Capsule())
                            .pyGlass(in: Capsule(), interactive: true, fallback: MobileTheme.card)
                    }
                    .buttonStyle(.pyPlain)
                }
            }
        }
        .padding(16)
        .background(MobileTheme.accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(MobileTheme.accent.opacity(0.25)))
        .sensoryFeedback(.warning, trigger: permission.id)
    }

    private func questionView(_ question: PYLinkQuestion) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let header = question.header, !header.isEmpty {
                Text(header.uppercased())
                    .mobileFont(size: 10, weight: .bold)
                    .foregroundStyle(MobileTheme.accent)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(MobileTheme.accent.opacity(0.12), in: Capsule())
            }
            Text(question.question).mobileFont(size: 15, weight: .semibold).foregroundStyle(MobileTheme.ink)
            if question.multi {
                Text("Pick any").mobileFont(size: 12).foregroundStyle(MobileTheme.muted)
            }
            VStack(spacing: 6) {
                ForEach(question.options, id: \.label) { option in
                    optionRow(option, in: question)
                }
            }
            TextField("Other answer…", text: Binding(get: { other[question.question] ?? "" }, set: { value in
                other[question.question] = value
                if !question.multi, !value.isEmpty { picked[question.question] = [] }
            }), axis: .vertical)
            .lineLimit(1...4)
            .mobileFont(size: 14)
            .padding(.horizontal, 12).padding(.vertical, 10)
            .background(MobileTheme.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(MobileTheme.line))
        }
    }

    private func optionRow(_ option: PYLinkOption, in question: PYLinkQuestion) -> some View {
        let selected = picked[question.question, default: []].contains(option.label)
        return Button {
            toggle(option.label, in: question)
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: question.multi ? (selected ? "checkmark.square.fill" : "square") : (selected ? "largecircle.fill.circle" : "circle"))
                    .font(.system(size: 17))
                    .foregroundStyle(selected ? MobileTheme.accent : MobileTheme.muted)
                    .contentTransition(.symbolEffect(.replace))
                VStack(alignment: .leading, spacing: 2) {
                    Text(option.label).mobileFont(size: 14, weight: .semibold).foregroundStyle(MobileTheme.ink)
                    if let detail = option.detail, !detail.isEmpty {
                        Text(detail).mobileFont(size: 12).foregroundStyle(MobileTheme.muted)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(12)
            .background(selected ? MobileTheme.accent.opacity(0.12) : MobileTheme.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(selected ? MobileTheme.accent.opacity(0.5) : MobileTheme.line))
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.pyPlain)
        .sensoryFeedback(.selection, trigger: selected)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func toggle(_ label: String, in question: PYLinkQuestion) {
        var current = picked[question.question, default: []]
        if question.multi {
            if let index = current.firstIndex(of: label) { current.remove(at: index) } else { current.append(label) }
        } else {
            current = current == [label] ? [] : [label]
            other[question.question] = ""
        }
        withAnimation(.snappy) { picked[question.question] = current }
    }

    private var answers: [String: String] {
        var result: [String: String] = [:]
        for question in questions {
            let labels = question.options.map(\.label).filter { picked[question.question, default: []].contains($0) }
            let extra = (other[question.question] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let parts = labels + (extra.isEmpty ? [] : [extra])
            if !parts.isEmpty { result[question.question] = parts.joined(separator: ", ") }
        }
        return result
    }

    private var complete: Bool {
        let given = answers
        return questions.allSatisfy { given[$0.question] != nil }
    }
}

struct AgentPlanCard: View {
    let permission: PYLinkPermission
    let approve: (String) -> Void
    let revise: (String) -> Void
    @State private var feedback = ""
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("The agent has a plan", systemImage: "list.bullet.clipboard.fill")
                .mobileFont(size: 14, weight: .semibold)
                .foregroundStyle(MobileTheme.accent)
            if let plan = permission.plan, !plan.isEmpty {
                MarkdownView(markdown: plan, collapsible: true)
                    .padding(14)
                    .background(MobileTheme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(MobileTheme.line))
            }
            Text("Start implementing?").mobileFont(size: 15, weight: .semibold).foregroundStyle(MobileTheme.ink)
            VStack(spacing: 8) {
                choice("Yes, auto-accept edits", icon: "bolt.fill", tint: MobileTheme.accentFill, primary: true) { approve("acceptEdits") }
                choice("Yes, ask before edits", icon: "hand.raised", tint: nil, primary: false) { approve("default") }
            }
            HStack(alignment: .bottom, spacing: 8) {
                TextField("What to change in the plan…", text: $feedback, axis: .vertical)
                    .focused($focused)
                    .lineLimit(1...5)
                    .mobileFont(size: 14)
                    .padding(.horizontal, 12).padding(.vertical, 10)
                    .background(MobileTheme.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(focused ? MobileTheme.accent.opacity(0.4) : MobileTheme.line))
                let ready = !feedback.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                Button {
                    revise(feedback.trimmingCharacters(in: .whitespacesAndNewlines))
                    feedback = ""
                } label: {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 40, height: 40)
                        .background(ready ? MobileTheme.accentFill : MobileTheme.muted.opacity(0.4), in: Circle())
                }
                .buttonStyle(.pyPlain)
                .disabled(!ready)
                .accessibilityLabel("Ask for changes")
            }
        }
        .padding(16)
        .background(MobileTheme.accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(MobileTheme.accent.opacity(0.25)))
        .sensoryFeedback(.warning, trigger: permission.id)
    }

    private func choice(_ title: LocalizedStringKey, icon: String, tint: Color?, primary: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .mobileFont(size: 15, weight: .semibold)
                .foregroundStyle(primary ? .white : MobileTheme.ink)
                .frame(maxWidth: .infinity, minHeight: 46)
                .contentShape(Capsule())
                .pyGlass(in: Capsule(), tint: tint, interactive: true, fallback: tint ?? MobileTheme.card)
        }
        .buttonStyle(.pyPlain)
    }
}
