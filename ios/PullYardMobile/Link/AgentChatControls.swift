import SwiftUI

struct AgentConfigBar: View {
    let config: PYLinkChatConfig
    let change: (_ model: String?, _ effort: String?, _ mode: String?) -> Void
    var worktree: ((Bool) -> Void)? = nil
    let command: (String) -> Void

    private var currentModel: PYLinkChoice? { config.models.first { $0.id == config.model } }
    private var efforts: [String] { currentModel?.efforts ?? config.models.first?.efforts ?? [] }
    private var currentMode: PYLinkChoice? { config.modes.first { $0.id == config.mode } }

    var body: some View {
        HStack(spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    modelMenu
                    if !efforts.isEmpty { effortMenu }
                    modeMenu
                    if let enabled = config.worktree, let worktree {
                        Button { worktree(!enabled) } label: {
                            AgentConfigChip(icon: "arrow.triangle.branch", title: L("Worktree"), tint: enabled ? MobileTheme.green : nil, trailing: enabled ? "checkmark" : nil)
                        }
                        .buttonStyle(.pyPlain)
                        .accessibilityLabel("Start in its own worktree")
                        .accessibilityValue(enabled ? L("On") : L("Off"))
                    }
                    if let servers = config.mcp, !servers.isEmpty { mcpMenu(servers) }
                }
                .padding(.horizontal, 2)
            }
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            if config.context != nil || config.cost != nil { contextMenu }
        }
        .sensoryFeedback(.selection, trigger: config.model)
        .sensoryFeedback(.selection, trigger: config.effort)
        .sensoryFeedback(.selection, trigger: config.mode)
    }

    private var modelTitle: String {
        if let currentModel { return currentModel.name }
        if let name = config.modelName, !name.isEmpty { return name.replacingOccurrences(of: "claude-", with: "") }
        return L("Model")
    }

    private var modelMenu: some View {
        Menu {
            Section("Model") {
                ForEach(config.models) { model in
                    Button { change(model.id, nil, nil) } label: {
                        if model.id == config.model { Label(model.name, systemImage: "checkmark") } else { Text(model.name) }
                        if !model.detail.isEmpty { Text(model.detail) }
                    }
                }
            }
        } label: {
            AgentConfigChip(icon: "cpu", title: modelTitle)
        }
        .disabled(config.models.isEmpty)
        .accessibilityLabel("Model")
        .accessibilityValue(modelTitle)
    }

    private var effortMenu: some View {
        Menu {
            Section("Effort") {
                Button { change(nil, "", nil) } label: {
                    if config.effort.isEmpty { Label("Default", systemImage: "checkmark") } else { Text("Default") }
                }
                ForEach(efforts, id: \.self) { level in
                    Button { change(nil, level, nil) } label: {
                        if config.effort == level { Label(level.capitalized, systemImage: "checkmark") } else { Text(level.capitalized) }
                    }
                }
            }
        } label: {
            AgentConfigChip(icon: "gauge.with.dots.needle.50percent", title: config.effort.isEmpty ? L("Effort") : config.effort.capitalized)
        }
        .accessibilityLabel("Effort")
        .accessibilityValue(config.effort.isEmpty ? L("Default") : config.effort)
    }

    private var modeMenu: some View {
        Menu {
            Section("Permissions") {
                ForEach(config.modes) { mode in
                    Button { change(nil, nil, mode.id) } label: {
                        if mode.id == config.mode { Label(mode.name, systemImage: "checkmark") } else { Label(mode.name, systemImage: Self.modeIcon(mode.id)) }
                        if !mode.detail.isEmpty { Text(mode.detail) }
                    }
                }
            }
        } label: {
            AgentConfigChip(icon: Self.modeIcon(config.mode), title: currentMode?.name ?? config.mode, tint: Self.modeTint(config.mode))
        }
        .accessibilityLabel("Permission mode")
        .accessibilityValue(currentMode?.name ?? config.mode)
    }

    private var contextMenu: some View {
        Menu {
            if let context = config.context {
                Text(String(format: L("Context %d%% used"), context))
            }
            if let cost = config.cost {
                Text(String(format: L("Session cost $%.2f"), cost))
            }
            if config.commands.contains(where: { $0.name == "compact" }) {
                Button { command("/compact") } label: { Label("Compact the conversation", systemImage: "arrow.down.right.and.arrow.up.left") }
            }
        } label: {
            AgentContextRing(percent: config.context ?? 0)
                .frame(width: 30, height: 30)
                .contentShape(Circle())
        }
        .accessibilityLabel("Context")
        .accessibilityValue(config.context.map { String(format: L("%d%% used"), $0) } ?? "")
    }

    private func mcpMenu(_ servers: [PYLinkChoice]) -> some View {
        let broken = servers.filter { $0.detail != "connected" && $0.detail != "pending" }
        return Menu {
            Section("MCP servers") {
                ForEach(servers) { server in
                    Label(server.name + " — " + Self.mcpStatus(server.detail), systemImage: server.detail == "connected" ? "checkmark.circle" : server.detail == "pending" ? "clock" : "exclamationmark.triangle")
                }
            }
            if !broken.isEmpty {
                Text("Sign in or fix a server with /mcp in a terminal on your Mac.")
            }
        } label: {
            AgentConfigChip(icon: broken.isEmpty ? "puzzlepiece.extension" : "exclamationmark.triangle", title: "MCP \(servers.count)", tint: broken.isEmpty ? nil : MobileTheme.amberInk)
        }
        .accessibilityLabel("MCP servers")
    }

    private static func mcpStatus(_ status: String) -> String {
        switch status {
        case "connected": L("connected")
        case "pending": L("connecting")
        case "needs-auth": L("needs sign-in")
        case "failed": L("failed")
        default: status
        }
    }

    static func modeIcon(_ mode: String) -> String {
        switch mode {
        case "plan": "list.bullet.clipboard"
        case "acceptEdits": "pencil.and.list.clipboard"
        case "auto": "bolt.fill"
        default: "hand.raised"
        }
    }

    static func modeTint(_ mode: String) -> Color? {
        switch mode {
        case "plan": MobileTheme.accent
        case "acceptEdits": MobileTheme.green
        case "auto": MobileTheme.amberInk
        default: nil
        }
    }
}

private struct AgentConfigChip: View {
    let icon: String
    let title: String
    var tint: Color?
    var trailing: String? = "chevron.down"

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: icon).font(.system(size: 11, weight: .semibold))
            Text(title).mobileFont(size: 12, weight: .semibold).lineLimit(1)
            if let trailing { Image(systemName: trailing).font(.system(size: 8, weight: .bold)).opacity(0.6) }
        }
        .foregroundStyle(tint ?? MobileTheme.ink.opacity(0.8))
        .padding(.horizontal, 10)
        .frame(height: 28)
        .background((tint ?? MobileTheme.ink).opacity(tint == nil ? 0.06 : 0.12), in: Capsule())
        .contentShape(Capsule())
    }
}

struct AgentContextRing: View {
    let percent: Int

    private var color: Color {
        percent >= 90 ? MobileTheme.red : percent >= 70 ? MobileTheme.amber : MobileTheme.accent
    }

    var body: some View {
        ZStack {
            Circle().stroke(MobileTheme.ink.opacity(0.1), lineWidth: 3)
            Circle()
                .trim(from: 0, to: CGFloat(min(max(percent, 0), 100)) / 100)
                .stroke(color, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .rotationEffect(.degrees(-90))
            Text("\(percent)")
                .font(.system(size: 9, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(MobileTheme.ink.opacity(0.75))
        }
        .padding(3)
        .animation(.smooth, value: percent)
    }
}

struct AgentSlashSuggestions: View {
    let commands: [PYLinkCommand]
    let query: String
    let pick: (PYLinkCommand) -> Void

    static func query(in draft: String) -> String? {
        guard draft.hasPrefix("/"), !draft.contains(where: \.isWhitespace) else { return nil }
        return String(draft.dropFirst())
    }

    static func matches(_ commands: [PYLinkCommand], query: String) -> [PYLinkCommand] {
        let q = query.lowercased()
        guard !q.isEmpty else { return commands }
        let prefix = commands.filter { $0.name.lowercased().hasPrefix(q) }
        let contains = commands.filter { !$0.name.lowercased().hasPrefix(q) && ($0.name.lowercased().contains(q) || $0.detail.lowercased().contains(q)) }
        return prefix + contains
    }

    private static let rowHeight: CGFloat = 42

    var body: some View {
        let found = Self.matches(commands, query: query)
        if !found.isEmpty {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(found) { command in
                            Button { pick(command) } label: {
                                HStack(alignment: .firstTextBaseline, spacing: 8) {
                                    Text("/" + command.name).font(.system(size: 14, weight: .semibold, design: .monospaced)).foregroundStyle(MobileTheme.accent)
                                    Text(command.detail).mobileFont(size: 12).foregroundStyle(MobileTheme.muted).lineLimit(1)
                                    Spacer(minLength: 0)
                                }
                                .padding(.horizontal, 12)
                                .frame(height: Self.rowHeight)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.pyPlain)
                            .id(command.id)
                            .overlay(alignment: .bottom) {
                                if command.id != found.last?.id { Divider().padding(.leading, 12) }
                            }
                        }
                    }
                }
                .scrollIndicatorsFlash(trigger: found.count)
                .scrollDismissesKeyboard(.never)
                .frame(height: min(CGFloat(found.count), 5.5) * Self.rowHeight)
                .onChange(of: query) { _, _ in
                    if let first = found.first { proxy.scrollTo(first.id, anchor: .top) }
                }
            }
            .background(MobileTheme.sunken.opacity(0.6), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
    }
}

struct AgentToolSheet: View {
    let item: PYLinkItem
    let session: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            AgentToolDetail(item: item, session: session)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                }
        }
    }
}

struct AgentToolDetail: View {
    let item: PYLinkItem
    let session: String
    @ObservedObject private var link = LinkClient.shared
    @AppStorage("mobile.tool.wrap") private var wrap = true
    @State private var input = ""
    @State private var output = ""
    @State private var children: [PYLinkItem] = []
    @State private var child: PYLinkItem?
    @State private var loaded = false
    @State private var error: String?

    private static let chunkLines = 120

    var body: some View {
            Group {
                if let error, !loaded {
                    PYEmptyState(title: "Couldn't load this step", message: error)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if !loaded {
                    PullYardLoader(title: "Loading the step…", size: 56)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 18) {
                            header
                            let media = AgentMediaEntry.entries(for: item)
                            if !media.isEmpty {
                                AgentMediaGrid(entries: media, item: item.id, session: session)
                            }
                            if !children.isEmpty { steps }
                            if !input.isEmpty { block(title: "Input", text: input) }
                            block(title: "Output", text: output.isEmpty ? L("No output.") : output)
                        }
                        .padding(16)
                    }
                }
            }
            .background(ReadingBackdrop())
            .navigationTitle(item.tool ?? L("Step"))
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(isPresented: Binding(get: { child != nil }, set: { if !$0 { child = nil } })) {
                if let child { AgentToolDetail(item: child, session: session) }
            }
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    Button { wrap.toggle() } label: { Image(systemName: wrap ? "text.alignleft" : "arrow.left.and.right.text.vertical") }
                        .accessibilityLabel(wrap ? "Don't wrap lines" : "Wrap lines")
                    if loaded {
                        ShareLink(item: shareText) { Image(systemName: "square.and.arrow.up") }
                            .accessibilityLabel("Share")
                    }
                }
            }
        .task {
            do {
                let detail = try await link.toolDetail(item, in: session)
                input = detail.input
                output = detail.output
                children = detail.children
                loaded = true
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private var steps: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(String(format: L("%d steps"), children.count)).mobileFont(size: 13, weight: .semibold).foregroundStyle(MobileTheme.muted).textCase(.uppercase)
            VStack(spacing: 0) {
                ForEach(children) { step in
                    Button { child = step } label: {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: step.status == "error" ? "xmark.circle.fill" : step.status == "running" ? "gearshape.fill" : "checkmark.circle.fill")
                                .font(.system(size: 13))
                                .foregroundStyle(step.status == "error" ? MobileTheme.red : step.status == "running" ? MobileTheme.amber : MobileTheme.green)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(step.tool ?? L("Tool")).mobileFont(size: 13, weight: .semibold).foregroundStyle(MobileTheme.ink)
                                if !step.text.isEmpty {
                                    Text(step.text).font(.system(size: 12, design: .monospaced)).foregroundStyle(MobileTheme.muted).lineLimit(2)
                                }
                            }
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold)).foregroundStyle(MobileTheme.muted).padding(.top, 2)
                        }
                        .padding(.horizontal, 12).padding(.vertical, 9)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.pyPlain)
                    if step.id != children.last?.id { Divider().padding(.leading, 34) }
                }
            }
            .background(MobileTheme.readingSurface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
    }

    private var shareText: String {
        [item.text, output].filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: statusIcon).font(.system(size: 18)).foregroundStyle(statusColor)
            VStack(alignment: .leading, spacing: 4) {
                Text(item.tool ?? L("Tool")).mobileFont(size: 16, weight: .semibold).foregroundStyle(MobileTheme.ink)
                if !item.text.isEmpty {
                    Text(item.text).font(.system(size: 13, design: .monospaced)).foregroundStyle(MobileTheme.muted).textSelection(.enabled)
                }
            }
        }
    }

    private func block(title: LocalizedStringKey, text: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title).mobileFont(size: 13, weight: .semibold).foregroundStyle(MobileTheme.muted).textCase(.uppercase)
                Spacer()
                CopyChip(text: text)
            }
            let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
            let chunks = stride(from: 0, to: lines.count, by: Self.chunkLines).map { lines[$0..<min($0 + Self.chunkLines, lines.count)].joined(separator: "\n") }
            ScrollView(wrap ? [] : .horizontal, showsIndicators: !wrap) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(chunks.enumerated()), id: \.offset) { _, chunk in
                        Text(chunk)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(MobileTheme.ink)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: !wrap, vertical: true)
                            .frame(maxWidth: wrap ? .infinity : nil, alignment: .leading)
                    }
                }
                .padding(12)
            }
            .background(MobileTheme.sunken, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(MobileTheme.line))
        }
    }

    private var statusIcon: String {
        switch item.status {
        case "error": "xmark.circle.fill"
        case "denied": "hand.raised.fill"
        case "running": "gearshape.fill"
        default: "checkmark.circle.fill"
        }
    }

    private var statusColor: Color {
        switch item.status {
        case "error": MobileTheme.red
        case "denied": MobileTheme.slate
        case "running": MobileTheme.amber
        default: MobileTheme.green
        }
    }
}

private struct CopyChip: View {
    let text: String
    @State private var copied = false

    var body: some View {
        Button {
            UIPasteboard.general.string = text
            copied = true
            Task {
                try? await Task.sleep(for: .seconds(1.4))
                copied = false
            }
        } label: {
            Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                .mobileFont(size: 12, weight: .semibold)
                .foregroundStyle(copied ? MobileTheme.green : MobileTheme.accent)
                .contentTransition(.symbolEffect(.replace))
        }
        .buttonStyle(.pyPlain)
        .sensoryFeedback(.success, trigger: copied) { _, new in new }
    }
}
