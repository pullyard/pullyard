import AppKit
import SwiftTerm
import SwiftUI

final class ClaudeTerminalView: LocalProcessTerminalView {
    var onTerminated: ((Int32?) -> Void)?
    var onTitle: ((String) -> Void)?
    var lastOutput = Date()

    override func dataReceived(slice: ArraySlice<UInt8>) {
        lastOutput = Date()
        super.dataReceived(slice: slice)
    }

    override func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
        if let url = URL(string: link) { LinkBrowser.open(url) }
    }

    override func processTerminated(_ source: LocalProcess, exitCode: Int32?) {
        super.processTerminated(source, exitCode: exitCode)
        DispatchQueue.main.async { self.onTerminated?(exitCode) }
    }

    func applyAppearance() {
        if Theme.isBrand {
            var bg = NSColor.syPanel, fg = NSColor.syText, caret = NSColor.syAccent
            effectiveAppearance.performAsCurrentDrawingAppearance {
                bg = NSColor.syPanel.usingColorSpace(.sRGB) ?? bg
                fg = NSColor.syText.usingColorSpace(.sRGB) ?? fg
                caret = NSColor.syAccent.usingColorSpace(.sRGB) ?? caret
            }
            nativeBackgroundColor = bg
            nativeForegroundColor = fg
            caretColor = caret
            return
        }
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        nativeBackgroundColor = dark ? NSColor(calibratedRed: 0.11, green: 0.11, blue: 0.12, alpha: 1) : NSColor(calibratedRed: 0.99, green: 0.99, blue: 0.99, alpha: 1)
        nativeForegroundColor = dark ? NSColor(calibratedWhite: 0.9, alpha: 1) : NSColor(calibratedWhite: 0.12, alpha: 1)
        caretColor = .controlAccentColor
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance()
    }
}

enum ClaudeModelOption: String, CaseIterable, Identifiable {
    case standard = "", opus, sonnet, haiku, fable
    var id: String { rawValue }

    var title: String {
        switch self {
        case .standard: return "Default"
        case .opus: return "Opus"
        case .sonnet: return "Sonnet"
        case .haiku: return "Haiku"
        case .fable: return "Fable"
        }
    }
}

enum ClaudeEffort: String, CaseIterable, Identifiable {
    case standard = "", low, medium, high, xhigh, max
    var id: String { rawValue }
    var title: String { self == .standard ? "Default" : rawValue }
}

enum ClaudeMode: String, CaseIterable, Identifiable {
    case standard = "default", acceptEdits, plan, auto
    var id: String { rawValue }

    var title: String {
        switch self {
        case .standard: return "Ask"
        case .acceptEdits: return "Accept edits"
        case .plan: return "Plan"
        case .auto: return "Auto"
        }
    }

    var detail: String {
        switch self {
        case .standard: return "Claude asks before it edits files or runs commands."
        case .acceptEdits: return "File edits apply without asking. Commands still ask."
        case .plan: return "Claude reads and plans. Nothing changes until you approve the plan."
        case .auto: return "Claude decides which actions are safe to run without asking."
        }
    }
}

enum ClaudeTabKind: String { case chat, terminal }

@Observable
@MainActor
final class ClaudeTab: Identifiable {
    let id = UUID()
    let folder: String
    let kind: ClaudeTabKind
    var title: String
    var sessionId: String
    var terminalRunning = false
    var terminalSleeping = false
    var terminalMemory = 0
    var unread = false
    var environmentID: String?
    var exitCode: Int32?
    var startedAt = Date()
    /// The working copy the header, changes and PR views show. It starts as the session folder and
    /// follows the agent into another worktree of the same repo (see `followActiveWorktree`).
    private(set) var git: GitWorkingCopy
    let chat: ChatSession?
    let configDir: String?
    @ObservationIgnored private var _terminal: ClaudeTerminalView?
    @ObservationIgnored var pendingHistory: URL?
    @ObservationIgnored var restartChat: (() -> Void)?
    @ObservationIgnored var openNewChat: (() -> Void)?

    init(folder: String, kind: ClaudeTabKind, title: String, sessionId: String, git: GitWorkingCopy, configDir: String?? = .none) {
        self.folder = folder
        self.kind = kind
        self.title = title
        self.sessionId = sessionId
        self.git = git
        let dir = configDir ?? ClaudeProfiles.shared.activeOverride
        self.configDir = dir
        chat = kind == .chat ? ChatSession(folder: folder, configDir: dir) : nil
        chat?.onStart = { [weak self] in self?.peek = false }
    }

    /// Opened from history just to look at it, still asleep: kept out of the Open list and the saved
    /// tabs until the session is woken (a message, or "Wake up"). Picking another past session replaces it.
    var peek = false

    /// Set when this chat is a step of a pipeline task.
    var pipeline: PipelineTabRef?

    var profile: ClaudeProfile? { ClaudeProfiles.shared.profile(configDir: configDir) }

    /// True when the agent works in a worktree other than the folder the session started in.
    var followsOtherWorktree: Bool { git.path != folder }

    /// Set when the user picked a worktree in the branch panel; auto-follow leaves the header alone then.
    var pinnedWorktree: String?

    func follow(_ copy: GitWorkingCopy) {
        guard copy !== git else { return }
        git = copy
    }

    var environment: AgentEnvironment? { AgentEnvironments.shared.environment(id: environmentID) }

    var isDraft: Bool {
        guard kind == .chat, sessionId.isEmpty, let chat else { return false }
        return !chat.hasItems && !chat.busy
    }

    func applyEnvironment(_ id: String?) {
        environmentID = id
        guard let id, let env = AgentEnvironments.shared.environment(id: id) else { return }
        chat?.extraDirs = env.folders.filter { $0 != folder }
        chat?.extraEnv = AgentEnvironments.shared.variables(for: id)
    }

    var terminal: ClaudeTerminalView {
        if let t = _terminal { return t }
        let t = ClaudeTerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 500))
        t.font = NSFont.monospacedSystemFont(ofSize: TextZoom.shared.size(12.5), weight: .regular)
        t.optionAsMetaKey = false
        t.applyAppearance()
        _terminal = t
        return t
    }

    var running: Bool { kind == .chat ? (chat?.running ?? false) : terminalRunning }

    var state: ClaudeTabState {
        if let chat {
            if chat.pendingCount > 0 { return .waiting }
            if chat.busy { return .working }
            if chat.running, chat.hasRunningTasks { return .working }
            if chat.running { return .active }
            return chat.sleeping ? .sleeping : .stopped
        }
        if terminalRunning { return Date().timeIntervalSince(terminal.lastOutput) < 3 ? .working : .active }
        return terminalSleeping ? .sleeping : .stopped
    }

    var memoryBytes: Int { chat?.memoryBytes ?? terminalMemory }

    var pid: pid_t {
        if let chat { return chat.pid }
        return terminalRunning ? terminal.process?.shellPid ?? 0 : 0
    }

    func sleepNow() {
        if let chat {
            chat.sleep()
        } else if terminalRunning {
            terminalSleeping = true
            terminal.terminate()
        }
    }
    var busy: Bool { chat?.busy ?? false }
    var needsAttention: Bool { (chat?.pendingCount ?? 0) > 0 }

    private var waitingTool: String? {
        chat?.pendingPermissions.first { !$0.resolved }?.toolName
    }

    private var friendlyTool: String {
        let tool = waitingTool ?? ""
        return tool.hasPrefix("mcp__") ? (tool.components(separatedBy: "__").last ?? tool) : tool
    }

    var waitPhrase: String {
        switch waitingTool {
        case "AskUserQuestion": return "is waiting for your answer"
        case "ExitPlanMode": return "has a plan for you to review"
        case nil: return "is waiting for you"
        default: return "wants to use \(friendlyTool)"
        }
    }

    var waitDetail: String {
        switch waitingTool {
        case "AskUserQuestion": return "Waiting for your answer"
        case "ExitPlanMode": return "Plan ready for review"
        case nil: return "Waiting for you"
        default: return "Wants to use \(friendlyTool)"
        }
    }

    var quotedTitle: String {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return "“" + (t.count > 40 ? String(t.prefix(39)) + "…" : t) + "”"
    }
    var chatRunning: Bool { chat?.running ?? false }

    func ensureChatRunning() { restartChat?() }

    func loadPendingHistory() {
        guard let file = pendingHistory else { return }
        pendingHistory = nil
        chat?.loadHistory(from: file)
    }
    func newChatInSameFolder() { openNewChat?() }

    /// The repository the session belongs to: a worktree under
    /// `.claude/worktrees/` reports its parent project, not its own folder.
    var projectName: String {
        let root = ProjectRoot.of(folder)
        return AgentSessionPrefs.shared.projectName(root) ?? (root as NSString).lastPathComponent
    }
    /// Set once the session has (or is getting) a generated title.
    @ObservationIgnored var titled = false
    /// A generated title waiting for the session id so it can be saved.
    @ObservationIgnored var pendingTitle: String?
}

@Observable
@MainActor
final class ClaudeWorkspace {
    var tabs: [ClaudeTab] = []
    var selectedTabID: UUID? {
        didSet {
            guard let tab = selectedTab else { return }
            tab.unread = false
            SessionSeen.shared.mark(tab.sessionId)
            PipelineCenter.shared.selectionChanged(to: tab)
        }
    }
    var projects: [ClaudeProject] = []
    var loadingProjects = false
    var projectsUpdated: Date?
    @ObservationIgnored private var indexTask: Task<Void, Never>?
    @ObservationIgnored private var indexWarmed = false
    @ObservationIgnored private(set) var sessionsByID: [String: ClaudeSessionInfo] = [:]
    let sessionRows = RowAppearTracker()
    /// The Changes/Tasks panel stays open or closed across launches.
    var showInspector = UserDefaults.standard.bool(forKey: "agents.inspectorShown") {
        didSet { UserDefaults.standard.set(showInspector, forKey: "agents.inspectorShown") }
    }
    var ciFixes: [ItemRef: CIFixLaunch] = AgentFixStore.load("ci") {
        didSet { AgentFixStore.save("ci", ciFixes) }
    }
    var prFixes: [ItemRef: CIFixLaunch] = AgentFixStore.load("pr") {
        didSet { AgentFixStore.save("pr", prFixes) }
    }
    @ObservationIgnored var prNumber: (@MainActor (RepoRef, String) async -> Int?)?
    var reviewFixes: [ItemRef: ReviewFixLaunch] = [:]

    var defaults: AgentDefaults { AgentDefaults.shared }
    var effort: ClaudeEffort {
        get { defaults.effort }
        set { defaults.effort = newValue }
    }
    var mode: ClaudeMode {
        get { defaults.mode }
        set { defaults.mode = newValue }
    }
    var idleMinutes: Int {
        get { defaults.idleMinutes }
        set { defaults.idleMinutes = newValue }
    }
    var preferredKind: ClaudeTabKind {
        get { defaults.kind }
        set { defaults.kind = newValue }
    }

    @ObservationIgnored private var gits: [String: GitWorkingCopy] = [:]
    @ObservationIgnored private var monitor: Task<Void, Never>?
    @ObservationIgnored private var awakeWatch: Task<Void, Never>?

    var totalMemory: Int { tabs.reduce(0) { $0 + $1.memoryBytes } }
    var awakeCount: Int { tabs.filter(\.running).count }

    func startMonitoring() {
        guard monitor == nil else { return }
        awakeWatch = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                AgentKeepAwake.shared.update(busy: self.busyTabCount)
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                await self?.tick()
            }
        }
    }

    func tick() async {
        let live = tabs.filter(\.running)
        if !live.isEmpty {
            let snap = await Task.detached(priority: .utility) { ProcessMemory.snapshot() }.value
            for tab in live {
                let bytes = ProcessMemory.treeBytes(tab.pid, in: snap)
                let current = tab.chat?.memoryBytes ?? tab.terminalMemory
                guard abs(current - bytes) > 4 << 20 else { continue }
                if let chat = tab.chat { chat.memoryBytes = bytes } else { tab.terminalMemory = bytes }
            }
        }
        let limit = idleMinutes
        guard limit > 0 else { return }
        let threshold = TimeInterval(limit * 60)
        for tab in tabs where tab.pipeline == nil {
            if let chat = tab.chat {
                if chat.canSleep, Date().timeIntervalSince(chat.lastActivity) > threshold { chat.sleep() }
            } else if tab.terminalRunning, Date().timeIntervalSince(tab.terminal.lastOutput) > threshold {
                tab.sleepNow()
            }
        }
    }

    func closeAllForProfileSwitch() {
        for tab in tabs {
            tab.chat?.stop()
            if tab.terminalRunning { tab.terminal.terminate() }
        }
        tabs.removeAll()
        selectedTabID = nil
        projects = []
    }

    func closeTabs(configDir: String?) {
        let doomed = tabs.filter { $0.configDir == configDir }
        for tab in doomed {
            tab.chat?.stop()
            if tab.terminalRunning { tab.terminal.terminate() }
        }
        tabs.removeAll { $0.configDir == configDir }
        if let selected = selectedTabID, !tabs.contains(where: { $0.id == selected }) { selectedTabID = tabs.first?.id }
    }

    var accountFilter: String? = UserDefaults.standard.string(forKey: "agents.accountFilter") {
        didSet { UserDefaults.standard.set(accountFilter, forKey: "agents.accountFilter") }
    }

    func visibleSessions(_ sessions: [ClaudeSessionInfo]) -> [ClaudeSessionInfo] {
        guard let filter = accountFilter, ClaudeProfiles.shared.hasSeveral else { return sessions }
        return sessions.filter { ($0.profileID ?? ClaudeProfiles.defaultID) == filter }
    }

    func sleepAll() {
        for tab in tabs where tab.running && tab.state != .working && tab.state != .waiting { tab.sleepNow() }
    }

    var selectedTab: ClaudeTab? { tabs.first { $0.id == selectedTabID } }

    var cliAvailable: Bool { ClaudeLauncher.claudeBinary != nil }

    var attentionCount: Int { tabs.filter(\.needsAttention).count }

    var statusLine: String? {
        let waiting = tabs.filter(\.needsAttention)
        let working = tabs.filter { !$0.needsAttention && $0.state == .working }
        if working.isEmpty {
            if waiting.count == 1, let tab = waiting.first { return "\(tab.quotedTitle) \(tab.waitPhrase)" }
            return waiting.isEmpty ? nil : plural(waiting.count, "agent needs you", "agents need you")
        }
        if waiting.isEmpty {
            if working.count == 1, let tab = working.first { return "\(tab.quotedTitle) is working" }
            return plural(working.count, "agent working", "agents working")
        }
        return plural(working.count, "agent working", "agents working") + " · \(waiting.count) \(waiting.count == 1 ? "needs" : "need") you"
    }

    func git(for folder: String) -> GitWorkingCopy {
        if let g = gits[folder] {
            g.startWatching()
            return g
        }
        let g = GitWorkingCopy(path: folder)
        gits[folder] = g
        g.startWatching()
        Task { await g.refresh() }
        return g
    }

    func reloadProjects(force: Bool = true) async {
        if loadingProjects { return }
        if !force, let last = projectsUpdated, Date().timeIntervalSince(last) < 10 { return }
        loadingProjects = true
        defer { loadingProjects = false }
        let profiles = ClaudeProfiles.shared
        var seenDirs = Set<String>()
        let roots: [(id: String, root: URL)] = profiles.visible.compactMap { p in
            let dir = profiles.configDir(for: p)
            guard seenDirs.insert(dir).inserted else { return nil }
            return (p.id, URL(fileURLWithPath: dir).appendingPathComponent("projects", isDirectory: true))
        }
        let scopeKey = roots.map(\.id).joined(separator: ",")
        let loaded = await Task.detached(priority: .userInitiated) { () -> [ClaudeProject] in
            var byPath: [String: [ClaudeSessionInfo]] = [:]
            var seenIDs = Set<String>()
            for (id, root) in roots {
                for project in ClaudeSessionParser.loadAll(root: root) {
                    for var s in project.sessions where seenIDs.insert(s.id).inserted {
                        s.profileID = id
                        byPath[ProjectRoot.of(project.path), default: []].append(s)
                    }
                }
            }
            MemoryRelief.release()
            return byPath.map { path, sessions in
                ClaudeProject(id: path, path: path, sessions: sessions.sorted { $0.modified > $1.modified })
            }
            .sorted { $0.lastActivity > $1.lastActivity }
        }.value
        guard scopeKey == ClaudeProfiles.shared.visible.map(\.id).filter({ id in roots.contains { $0.id == id } }).joined(separator: ",") else { return }
        let next = Demo.folder.map { f in loaded.filter { $0.path.hasPrefix(f) } } ?? loaded
        projectsUpdated = Date()
        SessionWorktrees.shared.update(next)
        guard next != projects else { return }
        sessionRows.ingest(next.flatMap { $0.sessions.map(\.id) }, mode: .refresh)
        projects = next
        AgentSessionPrefs.shared.adopt(next.map(\.id))
        sessionsByID = Dictionary(next.flatMap { $0.sessions.map { ($0.id, $0) } }, uniquingKeysWith: { a, _ in a })
        guard indexTask == nil, !indexWarmed else { return }
        indexWarmed = true
        let files = next.flatMap { $0.sessions.map(\.file) }
        indexTask = Task.detached(priority: .background) { [weak self] in
            defer { Task { @MainActor in self?.indexTask = nil } }
            try? await Task.sleep(for: .seconds(8))
            for start in stride(from: 0, to: files.count, by: 10) {
                guard !Task.isCancelled else { return }
                await SessionIndex.shared.update(Array(files[start..<min(start + 10, files.count)]))
            }
            MemoryRelief.release()
        }
    }

    func pullRequest(for tab: ClaudeTab) -> (number: Int, url: String)? {
        guard !tab.sessionId.isEmpty else { return nil }
        guard let s = sessionsByID[tab.sessionId], let n = s.prNumber, let url = s.prURL else { return nil }
        return (n, url)
    }

    func cycleTab(_ delta: Int) {
        guard !tabs.isEmpty else { return }
        let i = tabs.firstIndex { $0.id == selectedTabID } ?? 0
        selectedTabID = tabs[(i + delta + tabs.count) % tabs.count].id
    }

    func isWatching(_ tab: ClaudeTab) -> Bool {
        selectedTabID == tab.id && NSApp.isActive && NSApp.keyWindow?.isVisible == true
    }

    var attentionBadge: Int {
        tabs.filter { $0.state == .waiting }.count
    }

    func observeBadge() {
        withObservationTracking {
            AgentNotifier.setBadge(attentionBadge)
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeBadge() }
        }
    }

    func indicator(for session: ClaudeSessionInfo) -> SessionIndicator {
        if let tab = tab(forSession: session.id) { return SessionIndicator(tab: tab) }
        return SessionIndicator(closed: session)
    }

    func tab(forSession id: String) -> ClaudeTab? {
        tabs.first { $0.sessionId == id }
    }

    @discardableResult
    func newSession(folder: String, prompt: String? = nil, name: String? = nil, mode: ClaudeMode? = nil, kind: ClaudeTabKind? = nil, profileID: String? = nil, environmentID: String? = nil) -> ClaudeTab {
        let kind = kind ?? preferredKind
        let title = name ?? prompt.map { String($0.prefix(48)) } ?? "New session"
        let configDir = ClaudeProfiles.shared.profile(id: profileID)?.configDir ?? (profileID == nil ? ClaudeProfiles.shared.activeOverride : nil)
        if kind == .chat, prompt == nil, name == nil,
           let blank = tabs.first(where: { $0.kind == .chat && $0.folder == folder && $0.configDir == configDir && $0.environmentID == environmentID && $0.sessionId.isEmpty && ($0.chat?.items.isEmpty ?? false) }) {
            selectedTabID = blank.id
            return blank
        }
        if kind == .chat {
            let tab = makeTab(folder: folder, kind: .chat, title: title, sessionId: "", configDir: configDir, environmentID: environmentID)
            startChat(tab, resume: nil, prompt: prompt, mode: mode)
            return tab
        }
        let sessionId = UUID().uuidString.lowercased()
        var args = ["--session-id", sessionId]
        if let name, !name.isEmpty { args += ["-n", name] }
        if let prompt, !prompt.isEmpty { args.append(ClaudeLauncher.positionalPrompt(prompt)) }
        let tab = makeTab(folder: folder, kind: .terminal, title: title, sessionId: sessionId, configDir: configDir, environmentID: environmentID)
        launchTerminal(tab, extra: args, mode: mode)
        return tab
    }

    /// Opens a past session. A chat opens asleep by default: the history shows right away and the
    /// `claude` process starts only when the user sends a message or presses Wake up.
    /// Pass `asleep: false` when the caller sends something to it at once.
    @discardableResult
    func resume(_ s: ClaudeSessionInfo, fork: Bool = false, kind: ClaudeTabKind? = nil, asleep: Bool = true) -> ClaudeTab {
        if !fork, let open = tab(forSession: s.id) {
            selectedTabID = open.id
            return open
        }
        if !fork, let step = PipelineCenter.shared.openStage(session: s.id) { return step }
        let kind = kind ?? preferredKind
        if asleep, !fork {
            for old in tabs where old.peek && !old.running { close(old) }
        }
        let owner = ClaudeProfiles.shared.profile(id: s.profileID)
        let configDir = owner.map(\.configDir) ?? ClaudeProfiles.shared.activeOverride
        let tab = makeTab(folder: s.cwd, kind: kind, title: fork ? s.title : AgentSessionPrefs.shared.title(s), sessionId: fork ? "" : s.id, configDir: configDir)
        if kind == .chat {
            tab.chat?.loadHistory(from: s.file)
            if asleep, !fork, let chat = tab.chat {
                chat.sessionId = s.id
                chat.sleeping = true
                tab.peek = true
            } else {
                startChat(tab, resume: s.id, fork: fork, prompt: nil, mode: nil)
            }
        } else {
            var args = ["--resume", s.id]
            if fork { args.append("--fork-session") }
            launchTerminal(tab, extra: args)
        }
        return tab
    }

    func rewind(_ tab: ClaudeTab, to text: String, occurrenceFromEnd: Int, replacement: String, images: [ChatImage] = [], filesChanged: Bool = false, keepOriginal: Bool = false) {
        // A rewound copy would run without the step's limits.
        guard tab.pipeline == nil else { return }
        guard let chat = tab.chat, let sid = chat.sessionId, !sid.isEmpty else {
            if !keepOriginal { tab.chat?.draftRequest = replacement }
            return
        }
        let configDir = chat.configDir ?? ClaudeProfiles.shared.configDir()
        Task { @MainActor in
            let result = await Task.detached(priority: .userInitiated) { () -> Result<(URL, ClaudeSessionInfo?), Error> in
                guard let file = SessionRewind.sessionFile(id: sid, configDir: configDir) else {
                    return .failure(APIError(message: "Couldn’t find the session file"))
                }
                do {
                    let forked = try SessionRewind.fork(file: file, text: text, occurrenceFromEnd: occurrenceFromEnd)
                    return .success((forked.file, ClaudeSessionParser.parse(forked.file)))
                } catch {
                    return .failure(error)
                }
            }.value
            switch result {
            case .success(let (file, info)):
                let index = tabs.firstIndex { $0.id == tab.id }
                let new: ClaudeTab
                if let info {
                    new = resume(info.retitled(tab.title), kind: .chat, asleep: keepOriginal)
                    new.chat?.setPermissionMode(chat.permissionMode)
                    new.chat?.announceResume = false
                    if filesChanged {
                        new.chat?.items.append(.notice(id: UUID().uuidString, text: keepOriginal ? "Forked — file changes made after this point are still on disk" : "Conversation rewound — file changes made after this point stay on disk", isError: false))
                    }
                    if keepOriginal {
                        new.chat?.draftText = replacement
                        new.chat?.draftImages = images
                    } else {
                        new.chat?.send(replacement, images: images)
                    }
                } else {
                    try? FileManager.default.removeItem(at: file)
                    new = newSession(folder: tab.folder, prompt: keepOriginal ? nil : replacement, name: tab.title, mode: ClaudeMode(rawValue: chat.permissionMode), kind: .chat)
                    if keepOriginal { new.chat?.draftText = replacement }
                }
                new.title = keepOriginal ? tab.title + " (fork)" : tab.title
                if !keepOriginal { close(tab) }
                let slot = keepOriginal ? index.map { $0 + 1 } : index
                if let slot, let current = tabs.firstIndex(where: { $0.id == new.id }), slot < current {
                    tabs.move(fromOffsets: IndexSet(integer: current), toOffset: slot)
                }
                selectedTabID = new.id
            case .failure(let error):
                if !keepOriginal { chat.draftRequest = replacement }
                chat.lastError = error.localizedDescription
            }
        }
    }

    func openInTerminal(_ tab: ClaudeTab) {
        guard !tab.sessionId.isEmpty, tab.pipeline == nil else { return }
        tab.chat?.stop()
        let t = makeTab(folder: tab.folder, kind: .terminal, title: tab.title, sessionId: tab.sessionId, configDir: .some(tab.configDir), environmentID: tab.environmentID)
        launchTerminal(t, extra: ["--resume", tab.sessionId])
        tabs.removeAll { $0.id == tab.id }
        selectedTabID = t.id
    }

    func openInChat(_ tab: ClaudeTab) {
        guard !tab.sessionId.isEmpty else { return }
        if tab.terminalRunning { tab.terminal.terminate() }
        let c = makeTab(folder: tab.folder, kind: .chat, title: tab.title, sessionId: tab.sessionId, configDir: .some(tab.configDir), environmentID: tab.environmentID)
        if let file = sessionFile(tab.sessionId) { c.chat?.loadHistory(from: file) }
        startChat(c, resume: tab.sessionId, prompt: nil, mode: nil)
        tabs.removeAll { $0.id == tab.id }
        selectedTabID = c.id
    }

    private func sessionFile(_ id: String) -> URL? {
        sessionsByID[id]?.file
    }

    func reconnect(_ tab: ClaudeTab) {
        guard let chat = tab.chat else { return restart(tab) }
        chat.lastError = nil
        guard chat.running else { return restart(tab) }
        chat.stop()
        Task { @MainActor [weak self] in
            for _ in 0..<40 where chat.running { try? await Task.sleep(for: .milliseconds(100)) }
            self?.restart(tab)
        }
    }

    func restart(_ tab: ClaudeTab) {
        guard !tab.running, tab.pipeline == nil else { return }
        if tab.kind == .chat {
            tab.loadPendingHistory()
            if let chat = tab.chat, chat.sessionId?.isEmpty == false {
                chat.wake()
            } else {
                startChat(tab, resume: tab.sessionId.isEmpty ? nil : tab.sessionId, prompt: nil, mode: nil)
            }
        } else {
            tab.terminalSleeping = false
            launchTerminal(tab, extra: ["--resume", tab.sessionId])
        }
    }

    func releaseUnusedGits() {
        let used = Set(tabs.map(\.folder))
        for (folder, g) in gits where !used.contains(folder) {
            g.stopWatching()
            gits[folder] = nil
        }
    }

    var pendingClose: ClaudeTab?

    func exportTranscript(_ tab: ClaudeTab) {
        guard let chat = tab.chat else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.init(filenameExtension: "md") ?? .plainText]
        let safe = tab.title.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        panel.nameFieldStringValue = (safe.isEmpty ? "conversation" : String(safe.prefix(60))) + ".md"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try chat.markdownTranscript(title: tab.title).write(to: url, atomically: true, encoding: .utf8)
        } catch {
            chat.lastError = "Couldn’t export the conversation: " + error.localizedDescription
        }
    }

    func trash(_ s: ClaudeSessionInfo) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Move “\(s.title)” to the Trash?"
        alert.informativeText = "The conversation transcript goes to the Trash. Files the agent changed are not touched. You can put it back from the Trash."
        alert.addButton(withTitle: "Move to Trash")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        if let open = tab(forSession: s.id) { close(open) }
        do {
            try FileManager.default.trashItem(at: s.file, resultingItemURL: nil)
        } catch {
            let failed = NSAlert()
            failed.messageText = "Couldn’t move the session to the Trash"
            failed.informativeText = error.localizedDescription
            failed.runModal()
            return
        }
        Task { await reloadProjects() }
    }

    func trashAll(_ sessions: [ClaudeSessionInfo], in name: String) {
        guard !sessions.isEmpty else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Delete all \(sessions.count) sessions in “\(name)”?"
        alert.informativeText = "The conversation transcripts go to the Trash. Files the agents changed are not touched. You can put them back from the Trash."
        alert.addButton(withTitle: "Move to Trash")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        for s in sessions {
            if let open = tab(forSession: s.id) { close(open) }
            try? FileManager.default.trashItem(at: s.file, resultingItemURL: nil)
        }
        Task { await reloadProjects() }
    }

    func rename(_ tab: ClaudeTab, to title: String) {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        tab.title = t
        if !tab.sessionId.isEmpty { AgentSessionPrefs.shared.rename(tab.sessionId, to: t) }
        saveOpenTabs()
    }

    /// All sessions of the project, across accounts and regardless of the sidebar
    /// filter, that are not already in `profile`'s account.
    func sessionsToMove(_ project: ClaudeProject, to profile: ClaudeProfile) -> [ClaudeSessionInfo] {
        let full = projects.first { $0.id == project.id } ?? project
        return full.sessions.filter { ($0.profileID ?? ClaudeProfiles.defaultID) != profile.id }
    }

    /// Moves every session of `project` that belongs to another account into
    /// `profile`'s Claude config folder, so it lists and resumes under that account.
    func moveProject(_ project: ClaudeProject, to profile: ClaudeProfile) {
        let sessions = sessionsToMove(project, to: profile)
        guard !sessions.isEmpty else { return }
        let alert = NSAlert()
        alert.messageText = "Move \(sessions.count) \(sessions.count == 1 ? "session" : "sessions") of “\(project.name)” to \(profile.label)?"
        alert.informativeText = "Their history moves to the \(profile.label) Claude account and resumes there. The other account, including the Claude app and CLI signed in to it, will no longer list them. Open tabs for these sessions close first. Project files are not touched."
        alert.addButton(withTitle: "Move")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        for s in sessions { if let open = tab(forSession: s.id) { close(open) } }
        let files = sessions.map(\.file)
        let target = URL(fileURLWithPath: ClaudeProfiles.shared.configDir(for: profile), isDirectory: true)
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            let outcome = await Task.detached(priority: .userInitiated) {
                Swift.Result { try ClaudeSessionMover.move(sessionFiles: files, to: target) }
            }.value
            if case .failure(let error) = outcome {
                let failed = NSAlert()
                failed.messageText = "Couldn’t move all sessions"
                failed.informativeText = error.localizedDescription
                failed.runModal()
            }
            await self?.reloadProjects()
        }
    }

    /// Replaces the placeholder title of a new session with a short topical one.
    private func autoTitle(_ tab: ClaudeTab, from prompt: String) {
        guard !tab.titled, tab.sessionId.isEmpty else { return }
        tab.titled = true
        let placeholder = tab.title
        let configDir = tab.configDir
        Task { [weak self, weak tab] in
            guard let title = await SessionTitler.title(for: prompt, configDir: configDir),
                  let self, let tab, tab.title == placeholder else { return }
            self.applyGeneratedTitle(title, to: tab)
        }
    }

    private func applyGeneratedTitle(_ title: String, to tab: ClaudeTab) {
        tab.title = title
        if tab.sessionId.isEmpty { tab.pendingTitle = title } else { AgentSessionPrefs.shared.rename(tab.sessionId, to: title) }
        saveOpenTabs()
    }

    /// First message of a session with "Worktree" ticked: name it, create
    /// `.claude/worktrees/<topic>-<hex>`, then start the session there and send the message.
    private func startInWorktree(from tab: ClaudeTab, text: String, images: [ChatImage]) {
        guard let chat = tab.chat, !chat.preparingWorktree else { return }
        chat.preparingWorktree = true
        chat.lastError = nil
        let folder = tab.folder
        let configDir = tab.configDir
        let unchecked = chat.worktreeCheckError != nil
        Task { [weak self, weak tab] in
            if unchecked {
                guard let self, let chat = tab?.chat, await self.recheckWorktree(chat, folder: folder, text: text, images: images) else { return }
            }
            tab?.titled = true
            let generated = await SessionTitler.title(for: text, configDir: configDir)
            let title = generated ?? SessionTitler.fallback(text)
            let created = await SessionWorktree.create(from: folder, title: title)
            guard let self, let tab, let chat = tab.chat else { return }
            chat.preparingWorktree = false
            switch created {
            case .failure(let error):
                chat.useWorktree = false
                UserDefaults.standard.set(true, forKey: "agents.useWorktree")
                chat.returnToComposer(text, images: images, reason: "Couldn’t create a worktree: " + error.localizedDescription)
            case .success(let path):
                let moved = self.makeTab(folder: path, kind: .chat, title: title, sessionId: "", configDir: configDir, environmentID: tab.environmentID)
                moved.titled = true
                moved.pendingTitle = title
                let model = chat.modelValue.isEmpty || chat.modelValue == "default" ? self.defaults.modelArgument : chat.modelValue
                let effort = chat.effort.isEmpty ? self.defaults.effortArgument : chat.effort
                let mode = chat.permissionMode.isEmpty || chat.permissionMode == "default" ? nil : chat.permissionMode
                moved.chat?.start(model: model, effort: effort, mode: mode)
                moved.chat?.send(text, images: images)
                self.close(tab)
                Task { await self.reloadProjects() }
            }
        }
    }

    private func recheckWorktree(_ chat: ChatSession, folder: String, text: String, images: [ChatImage]) async -> Bool {
        do {
            chat.worktreeAvailable = try await SessionWorktree.canCreate(in: folder)
            chat.worktreeCheckError = nil
        } catch {
            chat.worktreeCheckError = error.localizedDescription
            chat.returnToComposer(text, images: images, reason: Self.worktreeUnchecked(error))
            return false
        }
        if !chat.worktreeAvailable {
            chat.preparingWorktree = false
            chat.send(text, images: images)
        }
        return chat.worktreeAvailable
    }

    static func worktreeUnchecked(_ error: Error) -> String {
        "Couldn’t check whether a worktree can be created here, so nothing was started: \(error.localizedDescription) Try again, or turn Worktree off."
    }

    func markUnread(_ tab: ClaudeTab) {
        if selectedTabID == tab.id { selectedTabID = tabs.first { $0.id != tab.id }?.id }
        tab.unread = true
        SessionSeen.shared.markUnread(tab.sessionId)
    }

    func newSession(in env: AgentEnvironment, profileID: String? = nil, kind: ClaudeTabKind? = nil) {
        if let folder = env.startFolder, FileManager.default.fileExists(atPath: folder) {
            newSession(folder: folder, kind: kind, profileID: profileID, environmentID: env.id)
            return
        }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Start"
        panel.message = "Choose the folder for a session in “\(env.name)”"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        newSession(folder: url.path, kind: kind, profileID: profileID, environmentID: env.id)
    }

    var listedTabs: [ClaudeTab] { orderedTabs.filter { !$0.isDraft && !$0.peek } }

    /// Tabs for the tab bar: a peeked session shows only while it is the one being looked at.
    var barTabs: [ClaudeTab] { orderedTabs.filter { !$0.peek || $0.id == selectedTabID } }

    /// Drag-and-drop: puts `id` where `target` is (after it when dragging right/down, before it otherwise).
    func moveTab(_ id: UUID, onto target: UUID) {
        guard id != target, let from = tabs.firstIndex(where: { $0.id == id }), let to = tabs.firstIndex(where: { $0.id == target }) else { return }
        let tab = tabs.remove(at: from)
        tabs.insert(tab, at: to)
        saveOpenTabs()
    }

    var orderedTabs: [ClaudeTab] {
        let prefs = AgentSessionPrefs.shared
        let tabs = tabs.filter { $0.pipeline == nil }
        return tabs.filter { prefs.isPinned($0.sessionId) } + tabs.filter { !prefs.isPinned($0.sessionId) }
    }

    func requestClose(_ tab: ClaudeTab) {
        if tab.pipeline != nil {
            // Leaves the task's screen; the task itself goes on until it is stopped.
            PipelineCenter.shared.selectedRunID = nil
            selectedTabID = nil
            return
        }
        if tab.state == .working || tab.state == .waiting {
            pendingClose = tab
        } else {
            close(tab)
        }
    }

    func close(_ tab: ClaudeTab) {
        if pendingClose?.id == tab.id { pendingClose = nil }
        tab.chat?.stop()
        if tab.terminalRunning { tab.terminal.terminate() }
        tabs.removeAll { $0.id == tab.id }
        if selectedTabID == tab.id { selectedTabID = tabs.last { $0.pipeline == nil }?.id }
        releaseUnusedGits()
        saveOpenTabs()
    }

    func applyModelToCurrent() {
        guard let tab = selectedTab, tab.running else { return }
        guard let model = defaults.modelArgument else { return }
        if let chat = tab.chat {
            chat.setModel(model)
        } else {
            tab.terminal.send(txt: "/model \(model)\r")
        }
    }

    func send(_ text: String, to tab: ClaudeTab? = nil, submit: Bool = false) {
        guard let tab = tab ?? selectedTab else { return }
        if let chat = tab.chat {
            if !chat.running { restart(tab) }
            chat.send(text)
            return
        }
        guard tab.running else { return }
        tab.terminal.send(txt: "\u{1b}[200~" + text + "\u{1b}[201~")
        if submit { tab.terminal.send(txt: "\r") }
        tab.terminal.window?.makeFirstResponder(tab.terminal)
    }

    func openDemoTab(folder: String, title: String) -> ClaudeTab {
        makeTab(folder: folder, kind: .chat, title: title, sessionId: "")
    }

    /// A chat for one step of a pipeline task. Opening it never takes the user away from what they look at.
    func pipelineTab(_ ref: PipelineTabRef, folder: String, title: String, sessionId: String, configDir: String?) -> ClaudeTab {
        makeTab(folder: folder, kind: .chat, title: title, sessionId: sessionId, configDir: .some(configDir), pipeline: ref)
    }

    /// An ordinary chat that knows everything a finished session knows. That session itself stays as it was.
    func forkChat(of session: String, folder: String, title: String, configDir: String?, prompt: String, onSession: @escaping (String) -> Void) -> ClaudeTab {
        let tab = makeTab(folder: folder, kind: .chat, title: title, sessionId: "", configDir: .some(configDir))
        tab.pendingTitle = title
        if let file = SessionRewind.sessionFile(id: session, configDir: configDir) { tab.chat?.loadHistory(from: file) }
        let known = tab.chat?.onSessionId
        tab.chat?.onSessionId = { sid in known?(sid); onSession(sid) }
        startChat(tab, resume: session, fork: true, prompt: prompt, mode: nil)
        return tab
    }

    /// Brings back an ordinary chat by its id. Nil when its history is gone.
    func reopenChat(_ session: String, folder: String, title: String, configDir: String?) -> ClaudeTab? {
        if let open = tab(forSession: session) { selectedTabID = open.id; return open }
        guard let file = SessionRewind.sessionFile(id: session, configDir: configDir) else { return nil }
        let tab = makeTab(folder: folder, kind: .chat, title: title, sessionId: session, configDir: .some(configDir))
        tab.chat?.loadHistory(from: file)
        tab.chat?.sessionId = session
        tab.chat?.sleeping = true
        return tab
    }

    private func makeTab(folder: String, kind: ClaudeTabKind, title: String, sessionId: String, configDir: String?? = .none, environmentID: String? = nil, pipeline: PipelineTabRef? = nil) -> ClaudeTab {
        let tab = ClaudeTab(folder: folder, kind: kind, title: title, sessionId: sessionId, git: git(for: folder), configDir: configDir)
        tab.pipeline = pipeline
        tab.applyEnvironment(environmentID)
        ClaudeTrust.mirror(folder: folder, configDir: tab.configDir)
        // A tab that opens asleep (restored or peeked) wakes with whatever mode the chat holds,
        // so seed it from Settings rather than the "default" (Ask) placeholder.
        tab.chat?.permissionMode = mode.rawValue
        tab.restartChat = { [weak self, weak tab] in
            guard let self, let tab else { return }
            self.restart(tab)
        }
        tab.openNewChat = { [weak self, weak tab] in
            guard let self, let tab else { return }
            self.newSession(folder: tab.folder, kind: .chat, profileID: tab.profile?.id)
        }
        wire(tab)
        tabs.append(tab)
        if pipeline == nil { selectedTabID = tab.id }
        startMonitoring()
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            await self?.reloadProjects()
        }
        return tab
    }

    private func startChat(_ tab: ClaudeTab, resume: String?, fork: Bool = false, prompt: String?, mode modeOverride: ClaudeMode?) {
        guard let chat = tab.chat else { return }
        let m = modeOverride ?? mode
        chat.start(
            resume: resume,
            fork: fork,
            model: defaults.modelArgument,
            effort: defaults.effortArgument,
            mode: m == .standard ? nil : m.rawValue,
            initialPrompt: prompt
        )
    }

    private func wire(_ tab: ClaudeTab) {
        guard let chat = tab.chat else { return }
        chat.onSessionId = { [weak self, weak tab] sid in
            tab?.sessionId = sid
            if let title = tab?.pendingTitle {
                AgentSessionPrefs.shared.rename(sid, to: title)
                tab?.pendingTitle = nil
            }
            self?.saveOpenTabs()
        }
        chat.onFirstPrompt = { [weak self, weak tab] text in
            guard let self, let tab, tab.pipeline == nil else { return }
            self.autoTitle(tab, from: text)
        }
        chat.onWorktreeSend = { [weak self, weak tab] text, images in
            guard let self, let tab else { return }
            self.startInWorktree(from: tab, text: text, images: images)
        }
        if tab.pipeline == nil, tab.sessionId.isEmpty, !SessionWorktree.isWorktree(tab.folder) {
            let folder = tab.folder
            chat.worktreeChecking = true
            Task { [weak chat] in
                do { chat?.worktreeAvailable = try await SessionWorktree.canCreate(in: folder) } catch { chat?.worktreeCheckError = error.localizedDescription }
                chat?.worktreeChecking = false
            }
        }
        chat.onTurnFinished = { [weak self, weak tab] in
            guard let tab else { return }
            let watching = self?.isWatching(tab) == true
            if watching {
                SessionSeen.shared.mark(tab.sessionId)
            } else {
                tab.unread = true
            }
            let turn = AgentTurnSummary.scan(tab.chat?.items ?? [])
            let snippet = AgentNotifier.snippet(tab.chat?.lastAssistantText)
            Task { [weak self] in
                await tab.git.refresh()
                guard !watching, let self else { return }
                let body = await self.finishedBody(tab, turn: turn) ?? snippet
                AgentNotifier.post(tab: tab.id, kind: .agentFinished, title: "Agent finished · " + tab.title, body: body)
            }
        }
        chat.onNeedsInput = { [weak self, weak tab] request in
            guard let tab, self?.isWatching(tab) != true else { return }
            let tool = request.toolName.hasPrefix("mcp__") ? (request.toolName.components(separatedBy: "__").last ?? request.toolName) : request.toolName
            let body = request.toolName == "AskUserQuestion" ? "Has a question for you." : request.toolName == "ExitPlanMode" ? "Has a plan ready. Review it before it starts." : "Wants to use \(tool). Allow or deny it in PullYard."
            AgentNotifier.post(tab: tab.id, kind: .agentInput, title: tab.title, body: body)
        }
    }

    func finishedBody(_ tab: ClaudeTab, turn: AgentTurnSummary) async -> String? {
        let git = tab.git
        guard git.isRepo else { return nil }
        let prefix = ActivityNotifier.shared.app?.provider.numberPrefix ?? "#"
        if let opened = turn.opened { return "Opened \(prefix)\(opened)" }
        if git.ahead > 0 { return plural(git.ahead, "commit", "commits") + ", not pushed" }
        if turn.pushed {
            FirstRunProgress.markAgentFix()
            if let repo = git.repo, let branch = git.branch, let number = await prNumber?(repo, branch) { return "Pushed to \(prefix)\(number)" }
            return git.branch.map { "Pushed \($0)" } ?? "Pushed"
        }
        if !git.changes.isEmpty { return plural(git.changes.count, "file", "files") + " changed, not committed" }
        return nil
    }

    private struct SavedTab: Codable {
        let sessionId: String
        let folder: String
        let kind: String
        let title: String
        let selected: Bool
        var profileID: String?
        var environmentID: String?
    }

    private struct SavedTabs: Codable {
        let profile: String
        let tabs: [SavedTab]
    }

    private static func holds(configDir: String, session id: String) -> Bool {
        let root = URL(fileURLWithPath: configDir).appendingPathComponent("projects", isDirectory: true)
        guard let dirs = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return false }
        return dirs.contains { FileManager.default.fileExists(atPath: $0.appendingPathComponent(id + ".jsonl").path) }
    }

    private static let openTabsKey = "agents.openTabs"
    @ObservationIgnored private var restoredTabs = false

    var busyTabCount: Int { tabs.filter { $0.state == .working || $0.state == .waiting }.count }

    func saveOpenTabs() {
        guard Demo.folder == nil, restoredTabs || !tabs.isEmpty else { return }
        let saved = tabs.filter { !$0.sessionId.isEmpty && !$0.peek && $0.pipeline == nil }.map {
            SavedTab(sessionId: $0.sessionId, folder: $0.folder, kind: $0.kind.rawValue, title: $0.title, selected: $0.id == selectedTabID, profileID: $0.profile?.id, environmentID: $0.environmentID)
        }
        let payload = SavedTabs(profile: ClaudeProfiles.shared.activeID, tabs: saved)
        if let data = try? JSONEncoder().encode(payload) { UserDefaults.standard.set(data, forKey: Self.openTabsKey) }
    }

    func restoreOpenTabs() {
        guard !restoredTabs else { return }
        restoredTabs = true
        guard defaults.restoreTabs, Demo.folder == nil, tabs.isEmpty,
              let data = UserDefaults.standard.data(forKey: Self.openTabsKey),
              let saved = try? JSONDecoder().decode(SavedTabs.self, from: data) else { return }
        let profiles = ClaudeProfiles.shared
        var selected: UUID?
        for s in saved.tabs where FileManager.default.fileExists(atPath: s.folder) && tab(forSession: s.sessionId) == nil {
            let preferred = [s.profileID, saved.profile].compactMap { profiles.profile(id: $0) }.filter { p in profiles.visible.contains { $0.id == p.id } }
            let candidates = preferred + profiles.visible.filter { p in !preferred.contains { $0.id == p.id } }
            guard let owner = candidates.first(where: { Self.holds(configDir: profiles.configDir(for: $0), session: s.sessionId) }) else { continue }
            let kind = ClaudeTabKind(rawValue: s.kind) ?? .chat
            let tab = makeTab(folder: s.folder, kind: kind, title: s.title, sessionId: s.sessionId, configDir: .some(owner.configDir), environmentID: s.environmentID)
            if let chat = tab.chat {
                chat.sessionId = s.sessionId
                chat.sleeping = true
                tab.pendingHistory = SessionRewind.sessionFile(id: s.sessionId, configDir: profiles.configDir(for: owner))
            } else {
                tab.terminalSleeping = true
            }
            if s.selected { selected = tab.id }
        }
        if let selected { selectedTabID = selected }
    }

    private func launchTerminal(_ tab: ClaudeTab, extra: [String], mode modeOverride: ClaudeMode? = nil) {
        let mode = modeOverride ?? self.mode
        var args: [String] = []
        if let model = defaults.modelArgument { args += ["--model", model] }
        if let effort = defaults.effortArgument { args += ["--effort", effort] }
        if mode != .standard { args += ["--permission-mode", mode.rawValue] }
        args += StackNotesMCP.args
        if let env = tab.environment {
            for dir in env.folders where dir != tab.folder { args += ["--add-dir", dir] }
        }
        args += extra
        let command = "exec claude " + args.map(ClaudeLauncher.shellQuote).joined(separator: " ")
        let shell = ProcessInfo.processInfo.environment["SHELL"].flatMap { FileManager.default.isExecutableFile(atPath: $0) ? $0 : nil } ?? "/bin/zsh"

        var env = ProcessInfo.processInfo.environment
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        env["LANG"] = env["LANG"] ?? "en_US.UTF-8"
        env["PATH"] = [FileManager.default.homeDirectoryForCurrentUser.path + "/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", env["PATH"] ?? "/usr/bin:/bin"].joined(separator: ":")
        if let browser = LinkBrowser.helperScript() { env["BROWSER"] = browser }
        for key in env.keys where key == "PULLYARD_TOKEN" || key == "CLAUDECODE" || key.hasPrefix("CLAUDE_CODE_") {
            env.removeValue(forKey: key)
        }
        ClaudeProfiles.apply(tab.configDir, to: &env)
        if let id = tab.environmentID { env.merge(AgentEnvironments.shared.variables(for: id)) { _, new in new } }

        tab.terminalRunning = true
        tab.exitCode = nil
        tab.startedAt = Date()
        tab.terminal.onTerminated = { [weak tab] code in
            tab?.terminalRunning = false
            tab?.exitCode = code
        }
        tab.terminal.startProcess(
            executable: shell,
            args: ["-l", "-c", command],
            environment: env.map { "\($0.key)=\($0.value)" },
            execName: "-" + (shell as NSString).lastPathComponent,
            currentDirectory: tab.folder
        )
    }
}
