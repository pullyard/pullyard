import AppKit
import SwiftUI

enum ChatTaskState {
    case running, stopping, done, failed, stopped

    init(_ call: ChatToolCall) {
        if call.backgrounded || call.taskStatus != nil {
            switch call.taskStatus {
            case nil, "running", "pending": self = call.backgrounded || call.status == .running ? .running : Self(status: call.status)
            case "stopping": self = .stopping
            case "completed": self = .done
            case "failed": self = .failed
            default: self = .stopped
            }
        } else {
            self = Self(status: call.status)
        }
    }

    var isActive: Bool { self == .running || self == .stopping }

    private init(status: ChatToolCall.Status) {
        switch status {
        case .running: self = .running
        case .done: self = .done
        case .error: self = .failed
        case .denied: self = .stopped
        }
    }
}

extension ChatSession {
    static let taskTools: Set<String> = ["Bash", "Agent", "Task"]

    /// A command or sub-agent is still running in the background after the turn ended.
    var hasRunningTasks: Bool {
        items.contains { item in
            guard case .tool(let call) = item, Self.taskTools.contains(call.name) else { return false }
            return ChatTaskState(call).isActive
        }
    }

    var taskCalls: [ChatToolCall] {
        items.compactMap { item in
            guard case .tool(let call) = item, Self.taskTools.contains(call.name) else { return nil }
            return call
        }
    }
}

struct ChatTasksPanel: View {
    let chat: ChatSession
    @AppStorage("agents.tasks.showFinished") private var showFinished = true
    @State private var expanded: Set<String> = []
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    /// Glass inspector (mockup `.tsec` / `.task`): headers 12pt semibold at 16pt from the
    /// panel edge, rows 8pt in with padding 7 8, 12.5pt titles, 11.5pt dim trailing text.
    private var glass: Bool { GlassChrome.isActive(reduceTransparency: reduceTransparency) }

    var body: some View {
        let calls = chat.taskCalls.reversed()
        let running = calls.filter { ChatTaskState($0).isActive }
        let finished = calls.filter { !ChatTaskState($0).isActive }
        Group {
            if calls.isEmpty {
                InspectorEmptyState(icon: "terminal", title: "No tasks yet", message: "Commands and sub-agents the agent runs will show up here, live.")
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: glass ? 0 : 2) {
                        if !running.isEmpty {
                            sectionHeader("Running \(running.count)", collapsible: false)
                            ForEach(running) { row($0) }
                        }
                        if !finished.isEmpty {
                            sectionHeader("Finished \(finished.count)", collapsible: true)
                            if showFinished {
                                ForEach(finished) { row($0) }
                            }
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.top, glass ? 0 : 8)
                    .padding(.bottom, 8)
                }
            }
        }
    }

    private func sectionHeader(_ title: String, collapsible: Bool) -> some View {
        Button {
            guard collapsible else { return }
            withAnimation(Motion.fade) { showFinished.toggle() }
        } label: {
            HStack(spacing: 4) {
                Text(title)
                    .font(.sy(size: glass ? 12 : 10, weight: .semibold))
                    .foregroundStyle(glass && collapsible ? Color.syDim : Color.syMuted)
                if collapsible {
                    Image(systemName: glass ? "chevron.right" : "chevron.down")
                        .font(.system(size: 9, weight: glass ? .regular : .semibold))
                        .foregroundStyle(Color.syDim)
                        .rotationEffect(.degrees(glass ? (showFinished ? 90 : 0) : (showFinished ? 0 : -90)))
                }
                Spacer()
            }
            .padding(.horizontal, glass ? 8 : 6)
            .padding(.top, glass ? 12 : 8)
            .padding(.bottom, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(PYPress())
        .accessibilityValue(collapsible ? (showFinished ? "Expanded" : "Collapsed") : "")
    }

    private func row(_ call: ChatToolCall) -> some View {
        ChatTaskRow(call: call, chat: chat, open: expanded.contains(call.id), glass: glass) {
            withAnimation(Motion.fade) {
                if expanded.contains(call.id) { expanded.remove(call.id) } else { expanded.insert(call.id) }
            }
        }
    }
}

private struct ChatTaskRow: View {
    let call: ChatToolCall
    let chat: ChatSession
    let open: Bool
    var glass = false
    let toggle: () -> Void
    @State private var hover = false

    private var state: ChatTaskState { ChatTaskState(call) }
    private var isAgent: Bool { call.name != "Bash" }
    private var command: String { call.string("command") ?? "" }

    private var title: String {
        if let d = call.string("description"), !d.isEmpty { return d }
        if let first = command.split(separator: "\n").first { return String(first) }
        return call.string("prompt").map { String($0.prefix(80)) } ?? call.name
    }

    private var subtitle: String? {
        guard isAgent else {
            let hasDescription = !(call.string("description") ?? "").isEmpty
            let line = command.split(separator: "\n").first.map(String.init)
            let parts = [call.backgrounded ? "Background" : nil, hasDescription ? line : nil].compactMap { $0 }
            return parts.isEmpty ? nil : parts.joined(separator: " · ")
        }
        var parts: [String] = []
        if let type = call.string("subagent_type") { parts.append(type) }
        if let tokens = call.taskTokens { parts.append(Self.tokens(tokens) + " tokens") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Full name and command for the hover tooltip; the row truncates both.
    private var tooltip: String {
        var lines = [title]
        if isAgent {
            if let type = call.string("subagent_type") { lines.append(type) }
        } else if !command.isEmpty, command != title {
            let shown = command.count > 600 ? String(command.prefix(600)) + "…" : command
            lines.append(shown)
        }
        if call.backgrounded { lines.append("Runs in the background") }
        return lines.joined(separator: "\n\n")
    }

    private var output: String? {
        if let s = call.structured {
            let out = [s["stdout"] as? String, s["stderr"] as? String].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
            if !out.isEmpty { return out }
        }
        if let summary = call.taskSummary { return summary }
        if isAgent, let text = call.agentText { return text }
        return call.resultText
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                Button(action: toggle) {
                    HStack(alignment: .firstTextBaseline, spacing: glass ? 9 : 8) {
                        Image(systemName: isAgent ? "person.2" : "terminal")
                            .font(.syCaption)
                            .foregroundStyle(Color.syDim)
                            .frame(width: 14)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(title)
                                .font(glass ? .sy(size: 12.5) : .syCallout)
                                .foregroundStyle(Color.syText)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            if let subtitle {
                                Text(subtitle).font(isAgent ? .syCaption : .sy(size: 11, design: .monospaced)).foregroundStyle(Color.syMuted).lineLimit(1).truncationMode(.tail)
                            }
                        }
                        Spacer(minLength: 6)
                        trailing
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(Color.syDim)
                            .rotationEffect(.degrees(open ? 90 : 0))
                    }
                    .padding(.horizontal, glass ? 8 : 6)
                    .padding(.vertical, glass ? 7 : 6)
                    .contentShape(Rectangle())
                }
                .buttonStyle(PYPress())
                .hoverTip(tooltip, delay: 0.3)
                .accessibilityValue(open ? "Expanded" : "Collapsed")
                if ToolStopButton.shows(call) {
                    ToolStopButton(call: call, chat: chat)
                        .padding(.trailing, 4)
                        .transition(.opacity)
                }
            }
            .animation(Motion.fade, value: ToolStopButton.shows(call))
            if open { details }
        }
        .background(RoundedRectangle(cornerRadius: glass ? 9 : 8, style: glass ? .continuous : .circular).fill(Color.syText.opacity(hover || open ? (glass ? 0.06 : 0.05) : 0)))
        .onScrollSafeHover { hover = $0 }
        .contextMenu {
            if !command.isEmpty {
                Button("Copy Command") { copy(command) }
            }
            if let output {
                Button("Copy Output") { copy(output) }
            }
        }
    }

    private var trailingFont: Font { glass ? .sy(size: 11.5) : .syCaption }
    private var trailingColor: Color { glass ? .syDim : .syMuted }

    @ViewBuilder
    private var trailing: some View {
        switch state {
        case .running:
            HStack(spacing: 6) {
                if let start = call.startedAt {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        Text(Self.duration(context.date.timeIntervalSince(start)))
                            .font(trailingFont.monospacedDigit())
                            .foregroundStyle(trailingColor)
                    }
                }
                PYLoader(size: 12)
            }
        case .stopping:
            HStack(spacing: 6) {
                Text("Stopping…").font(trailingFont).foregroundStyle(trailingColor)
                PYLoader(size: 12)
            }
        case .failed:
            Text("Failed").font(trailingFont.weight(.medium)).foregroundStyle(Color.syRed)
        case .stopped:
            Text("Stopped").font(trailingFont).foregroundStyle(trailingColor)
        case .done:
            if let start = call.startedAt, let end = call.finishedAt {
                Text(Self.duration(end.timeIntervalSince(start)))
                    .font(trailingFont.monospacedDigit())
                    .foregroundStyle(trailingColor)
            }
        }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !command.isEmpty {
                MonoOutputText(text: "$ " + command, size: 11, maxHeight: 160)
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.syLine))
            }
            if let output, !output.isEmpty {
                MonoOutputText(text: output, color: state == .failed ? .syRed : .syMuted, size: 11, maxHeight: 220)
            }
        }
        .padding(.horizontal, 6)
        .padding(.bottom, 8)
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    static func duration(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds.rounded()))
        if s < 60 { return "\(s)s" }
        if s < 3600 { return "\(s / 60)m \(s % 60)s" }
        return "\(s / 3600)h \((s % 3600) / 60)m"
    }

    static func tokens(_ n: Int) -> String {
        n >= 1000 ? String(format: "%.1fk", Double(n) / 1000) : "\(n)"
    }
}

struct ToolStopButton: View {
    let call: ChatToolCall
    let chat: ChatSession
    @State private var hover = false

    static func shows(_ call: ChatToolCall) -> Bool {
        guard ChatSession.taskTools.contains(call.name), ChatTaskState(call) == .running else { return false }
        return call.taskId != nil || call.status == .running
    }

    var body: some View {
        Button { chat.stop(call) } label: {
            Image(systemName: "stop.fill")
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(hover ? Color.white : Color.syRed)
                .frame(width: 20, height: 20)
                .background(Circle().fill(Color.syRed.opacity(hover ? 0.9 : 0.14)))
                .contentShape(Circle())
        }
        .buttonStyle(PYPress())
        .onScrollSafeHover { h in withAnimation(Motion.fade) { hover = h } }
        .help(call.taskId == nil ? "Stop — interrupts Claude’s current turn" : "Stop this task")
        .accessibilityLabel("Stop")
    }
}
