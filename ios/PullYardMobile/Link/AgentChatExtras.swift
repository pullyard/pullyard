import SwiftUI

struct AgentTodo: Identifiable, Equatable {
    enum State { case done, active, pending }
    let id: Int
    let text: String
    let state: State

    static func parse(_ items: [PYLinkItem]) -> [AgentTodo] {
        guard let last = items.last(where: { $0.kind == "tool" && $0.tool == "TodoWrite" }) else { return [] }
        return last.text.split(separator: "\n").enumerated().map { index, line in
            if line.hasPrefix("✓ ") { return AgentTodo(id: index, text: String(line.dropFirst(2)), state: .done) }
            if line.hasPrefix("▸ ") { return AgentTodo(id: index, text: String(line.dropFirst(2)), state: .active) }
            if line.hasPrefix("• ") { return AgentTodo(id: index, text: String(line.dropFirst(2)), state: .pending) }
            return AgentTodo(id: index, text: String(line), state: .pending)
        }
    }
}

struct AgentTodoPanel: View {
    let todos: [AgentTodo]
    @AppStorage("agent.todos.expanded") private var expanded = false

    private var done: Int { todos.filter { $0.state == .done }.count }
    private var current: AgentTodo? { todos.first { $0.state == .active } ?? todos.first { $0.state == .pending } }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { withAnimation(.snappy) { expanded.toggle() } } label: {
                HStack(spacing: 10) {
                    ZStack {
                        Circle().stroke(MobileTheme.ink.opacity(0.1), lineWidth: 3)
                        Circle()
                            .trim(from: 0, to: todos.isEmpty ? 0 : CGFloat(done) / CGFloat(todos.count))
                            .stroke(MobileTheme.green, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                    }
                    .frame(width: 20, height: 20)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(String(format: L("Tasks %d of %d"), done, todos.count))
                            .mobileFont(size: 12, weight: .semibold).foregroundStyle(MobileTheme.muted).monospacedDigit()
                        if let current, !expanded {
                            Text(current.text).mobileFont(size: 13, weight: .medium).foregroundStyle(MobileTheme.ink).lineLimit(1)
                        }
                    }
                    Spacer(minLength: 6)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(MobileTheme.muted)
                        .rotationEffect(.degrees(expanded ? 180 : 0))
                }
                .padding(.horizontal, 14).padding(.vertical, 9)
                .contentShape(Rectangle())
            }
            .buttonStyle(.pyPlain)
            .accessibilityLabel(String(format: L("Tasks %d of %d"), done, todos.count))
            .accessibilityValue(expanded ? L("Expanded") : L("Collapsed"))
            if expanded {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(todos) { todo in
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Image(systemName: todo.state == .done ? "checkmark.circle.fill" : todo.state == .active ? "circle.dotted.circle" : "circle")
                                    .font(.system(size: 13))
                                    .foregroundStyle(todo.state == .done ? MobileTheme.green : todo.state == .active ? MobileTheme.accent : MobileTheme.muted)
                                Text(todo.text)
                                    .mobileFont(size: 13, weight: todo.state == .active ? .semibold : .regular)
                                    .foregroundStyle(todo.state == .done ? MobileTheme.muted : MobileTheme.ink)
                                    .strikethrough(todo.state == .done, color: MobileTheme.muted)
                            }
                        }
                    }
                    .padding(.horizontal, 14).padding(.bottom, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 220)
                .fixedSize(horizontal: false, vertical: true)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .background(MobileTheme.readingRaised, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(MobileTheme.line))
        .padding(.horizontal, 12).padding(.top, 6).padding(.bottom, 4)
        .background(MobileTheme.readingCanvas)
    }
}

struct AgentSearchBar: View {
    @Binding var query: String
    let count: Int
    let index: Int
    let move: (Int) -> Void
    let close: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").font(.system(size: 13, weight: .semibold)).foregroundStyle(MobileTheme.muted)
                TextField("Search in chat", text: $query)
                    .focused($focused)
                    .submitLabel(.search)
                    .onSubmit { move(1) }
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .mobileFont(size: 15)
                if !query.isEmpty {
                    Text(count == 0 ? L("No results") : "\(index + 1)/\(count)")
                        .mobileFont(size: 12, weight: .medium).monospacedDigit().foregroundStyle(MobileTheme.muted)
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 38)
            .background(MobileTheme.ink.opacity(0.06), in: Capsule())
            Button { move(-1) } label: { Image(systemName: "chevron.up").frame(width: 32, height: 38) }
                .disabled(count == 0).accessibilityLabel("Previous result")
            Button { move(1) } label: { Image(systemName: "chevron.down").frame(width: 32, height: 38) }
                .disabled(count == 0).accessibilityLabel("Next result")
            Button("Done", action: close).mobileFont(size: 15, weight: .semibold)
        }
        .font(.system(size: 14, weight: .semibold))
        .padding(.horizontal, 12).padding(.vertical, 6)
        .onAppear { focused = true }
    }
}

struct AgentSuggestionList<Item: Identifiable>: View {
    let items: [Item]
    let title: (Item) -> String
    let detail: (Item) -> String
    var monospaced = true
    let pick: (Item) -> Void

    private static var rowHeight: CGFloat { 42 }

    var body: some View {
        if !items.isEmpty {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(items) { item in
                        Button { pick(item) } label: {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(title(item))
                                    .font(.system(size: 14, weight: .semibold, design: monospaced ? .monospaced : .default))
                                    .foregroundStyle(MobileTheme.accent)
                                    .lineLimit(1)
                                Text(detail(item)).mobileFont(size: 12).foregroundStyle(MobileTheme.muted).lineLimit(1).truncationMode(.head)
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 12)
                            .frame(height: Self.rowHeight)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.pyPlain)
                        .overlay(alignment: .bottom) {
                            if item.id != items.last?.id { Divider().padding(.leading, 12) }
                        }
                    }
                }
            }
            .scrollDismissesKeyboard(.never)
            .frame(height: min(CGFloat(items.count), 5.5) * Self.rowHeight)
            .background(MobileTheme.sunken.opacity(0.6), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
    }
}

struct AgentFileSuggestion: Identifiable {
    let path: String
    var id: String { path }
    var name: String { (path as NSString).lastPathComponent }
    var folder: String { (path as NSString).deletingLastPathComponent }
}

enum AgentMention {
    static func query(in draft: String) -> String? {
        guard let at = draft.lastIndex(of: "@") else { return nil }
        if at != draft.startIndex, !draft[draft.index(before: at)].isWhitespace { return nil }
        let token = draft[draft.index(after: at)...]
        guard !token.contains(where: \.isWhitespace) else { return nil }
        return String(token)
    }

    static func insert(_ path: String, into draft: String) -> String {
        guard let at = draft.lastIndex(of: "@") else { return draft }
        return String(draft[..<at]) + "@" + path + " "
    }
}

struct AgentTimeSeparator: View {
    let date: Date

    var body: some View {
        HStack(spacing: 10) {
            Rectangle().fill(MobileTheme.line).frame(height: 1)
            Text(date.formatted(Calendar.current.isDateInToday(date) ? .dateTime.hour().minute() : .dateTime.day().month().hour().minute()))
                .mobileFont(size: 11, weight: .medium)
                .foregroundStyle(MobileTheme.muted)
                .fixedSize()
            Rectangle().fill(MobileTheme.line).frame(height: 1)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }

    static func marks(_ items: [PYLinkItem]) -> [String: Date] {
        var marks: [String: Date] = [:]
        var last: Date?
        for item in items {
            guard let at = item.at else { continue }
            if last == nil || at.timeIntervalSince(last!) > 10 * 60 { marks[item.id] = at }
            last = at
        }
        return marks
    }
}

enum AgentDuration {
    static func text(_ seconds: Double) -> String {
        if seconds < 1 { return String(format: "%.1fs", seconds) }
        if seconds < 60 { return "\(Int(seconds.rounded()))s" }
        let minutes = Int(seconds) / 60
        return "\(minutes)m \(Int(seconds) % 60)s"
    }
}
