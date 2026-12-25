import SwiftUI

/// Where a prompt goes: a new agent session (the caller's own folder/account/mode controls) or a
/// session that already exists (an open agent tab, or a past session of the matching folder).
enum SessionDestination: Hashable {
    case new
    /// A pipeline: separate agents plan, build, test and review. Only where the form offers it.
    case pipeline
    case existing
}

enum AgentSessionChoice: Hashable {
    case tab(UUID)
    case history(String)
}

/// Which sessions count as "this repo/project": the local folder (and anything inside it or in
/// its legacy `-worktrees` sibling), or, with no folder, a folder with the same name.
struct AgentSessionMatch: Equatable {
    var folder: String?
    var name: String?

    func contains(_ path: String) -> Bool {
        let p = URL(fileURLWithPath: path).standardizedFileURL.path
        guard let folder else {
            guard let name, !name.isEmpty else { return false }
            return (p as NSString).lastPathComponent.lowercased() == name.lowercased()
        }
        let f = URL(fileURLWithPath: folder).standardizedFileURL.path
        return p == f || p.hasPrefix(f + "/") || p.hasPrefix(f + "-worktrees/")
    }
}

/// Session lookup and sending, shared by "Fix with agent" and "Implement with agent".
@MainActor
enum AgentSessionDestination {
    /// Open agent tabs, matching ones first (then most recently started).
    static func openTabs(_ ws: ClaudeWorkspace, match: AgentSessionMatch) -> [ClaudeTab] {
        ws.tabs.filter { $0.pipeline == nil }.sorted { a, b in
            let ra = match.contains(a.folder), rb = match.contains(b.folder)
            if ra != rb { return ra }
            return a.startedAt > b.startedAt
        }
    }

    /// Past sessions of the matching folder that are not open in a tab, newest first.
    static func history(_ ws: ClaudeWorkspace, match: AgentSessionMatch) -> [ClaudeSessionInfo] {
        let open = Set(ws.tabs.map(\.sessionId))
        return ws.projects
            .filter { match.contains($0.path) }
            .flatMap(\.sessions)
            .filter { !open.contains($0.id) && !$0.archived }
            .sorted { $0.modified > $1.modified }
            .prefix(10)
            .map { $0 }
    }

    /// Keeps a valid choice: the first matching chat tab, else the newest matching past session,
    /// else any open chat tab.
    static func preselect(_ current: AgentSessionChoice?, ws: ClaudeWorkspace, match: AgentSessionMatch) -> AgentSessionChoice? {
        let past = history(ws, match: match)
        switch current {
        case .tab(let id)? where ws.tabs.contains(where: { $0.id == id && $0.chat != nil }): return current
        case .history(let id)? where past.contains(where: { $0.id == id }): return current
        default: break
        }
        let tabs = openTabs(ws, match: match)
        if let tab = tabs.first(where: { $0.chat != nil && match.contains($0.folder) }) { return .tab(tab.id) }
        if let s = past.first { return .history(s.id) }
        return tabs.first(where: { $0.chat != nil }).map { .tab($0.id) }
    }

    /// Sends the prompt to the chosen session: selects the open tab (or reopens the past
    /// session), shows Agents, wakes the agent if asleep and sends; a busy agent queues it.
    /// Returns the tab, or nil when the choice can't receive prompts (terminal, gone).
    @discardableResult
    static func send(_ prompt: String, to choice: AgentSessionChoice?, match: AgentSessionMatch, app: AppModel) -> ClaudeTab? {
        let ws = app.claude
        var tab: ClaudeTab?
        switch choice {
        case .tab(let id)?:
            tab = ws.tabs.first { $0.id == id }
        case .history(let id)?:
            if let s = history(ws, match: match).first(where: { $0.id == id }) { tab = ws.resume(s, kind: .chat) }
        case nil:
            break
        }
        guard let tab, tab.chat != nil else { return nil }
        ws.selectedTabID = tab.id
        app.section = .claude
        ws.send(prompt, to: tab)
        return tab
    }

    static let unavailableMessage = "That session can’t receive prompts. Pick a chat session."
}

/// "New session" / "Existing session": GlassSegmented under glass, native segmented otherwise.
struct AgentSessionDestinationPicker: View {
    @Binding var selection: SessionDestination
    var offersPipeline = false
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        if PRGlass.isOn(reduceTransparency) {
            GlassSegmented(selection: $selection, options: [(SessionDestination.new, "New session")] + (offersPipeline ? [(.pipeline, "Pipeline")] : []) + [(.existing, "Existing session")])
        } else {
            Picker("", selection: $selection) {
                Text("New session").tag(SessionDestination.new)
                if offersPipeline { Text("Pipeline").tag(SessionDestination.pipeline) }
                Text("Existing session").tag(SessionDestination.existing)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
        }
    }
}

/// The list of sessions a prompt can go to: open agent tabs (matching ones first) and recent
/// past sessions of the matching folder. Terminal tabs are shown but disabled.
struct AgentSessionList: View {
    @Binding var choice: AgentSessionChoice?
    let match: AgentSessionMatch
    /// Section title for past sessions, e.g. "Recent in pullyard".
    let historyTitle: String
    /// Shown when there is nothing to pick, e.g. "…for this repository".
    let emptyText: String
    var height: CGFloat = 170
    @Environment(AppModel.self) private var app
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        let ws = app.claude
        let tabs = AgentSessionDestination.openTabs(ws, match: match)
        let history = AgentSessionDestination.history(ws, match: match)
        return VStack(alignment: .leading, spacing: 4) {
            Text("Send to").font(.syCaption.weight(.semibold)).foregroundStyle(Color.syMuted)
            PYScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    if tabs.isEmpty && history.isEmpty {
                        Text(ws.loadingProjects ? "Loading sessions…" : emptyText)
                            .font(.syCallout)
                            .foregroundStyle(Color.syDim)
                            .padding(6)
                    }
                    if !tabs.isEmpty {
                        sectionHeader("Open")
                        ForEach(tabs) { tab in
                            row(.tab(tab.id), title: tab.title, folder: tab.folder, detail: stateTitle(tab), dot: stateColor(tab), disabled: tab.chat == nil, disabledReason: "Terminal sessions can’t receive prompts from here")
                        }
                    }
                    if !history.isEmpty {
                        sectionHeader(historyTitle)
                        ForEach(history) { s in
                            row(.history(s.id), title: AgentSessionPrefs.shared.title(s), folder: s.cwd, detail: Fmt.rel(s.modified), dot: .syDim, disabled: false, disabledReason: nil)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(4)
            }
            .frame(height: height)
            .glassCardOr(radius: 8)
        }
        .task { await app.claude.reloadProjects(force: false) }
        .onAppear(perform: preselect)
        .onChange(of: tabs.map(\.id)) { preselect() }
        .onChange(of: history.map(\.id)) { preselect() }
        .onChange(of: match) { preselect() }
    }

    private func preselect() {
        let next = AgentSessionDestination.preselect(choice, ws: app.claude, match: match)
        if next != choice { choice = next }
    }

    private func sectionHeader(_ text: String) -> some View {
        Text(text)
            .font(.syCaption2.weight(.semibold))
            .foregroundStyle(Color.syDim)
            .padding(.horizontal, 8)
            .padding(.top, 6)
            .padding(.bottom, 2)
    }

    private func row(_ value: AgentSessionChoice, title: String, folder: String, detail: String, dot: Color, disabled: Bool, disabledReason: String?) -> some View {
        let selected = choice == value
        let glass = PRGlass.isOn(reduceTransparency)
        return Button {
            choice = value
        } label: {
            HStack(spacing: 8) {
                Circle().fill(dot).frame(width: 7, height: 7)
                Text(title.isEmpty ? "Untitled session" : title)
                    .font(.syCallout.weight(selected ? .semibold : .regular))
                    .foregroundStyle(disabled ? Color.syDim : Color.syText)
                    .lineLimit(1)
                Text((folder as NSString).lastPathComponent)
                    .font(.syCaption)
                    .foregroundStyle(Color.syMuted)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text(disabled ? "Terminal" : detail)
                    .font(.syCaption)
                    .foregroundStyle(Color.syDim)
                    .lineLimit(1)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background {
                if selected {
                    if glass {
                        GlassSelection()
                    } else {
                        RoundedRectangle(cornerRadius: 6).fill(Color.syAccent.opacity(0.14))
                    }
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .help(disabled ? (disabledReason ?? "") : folder)
        .accessibilityLabel("\(title), \((folder as NSString).lastPathComponent), \(disabled ? "terminal, unavailable" : detail)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func stateColor(_ tab: ClaudeTab) -> Color {
        switch tab.state {
        case .working: return .syAccent
        case .waiting: return .syAmber
        case .active: return .syGreen
        case .sleeping, .stopped: return .syDim
        }
    }

    private func stateTitle(_ tab: ClaudeTab) -> String {
        switch tab.state {
        case .working: return "Working"
        case .waiting: return "Waiting for you"
        case .active: return "Idle"
        case .sleeping: return "Asleep"
        case .stopped: return "Stopped"
        }
    }
}
