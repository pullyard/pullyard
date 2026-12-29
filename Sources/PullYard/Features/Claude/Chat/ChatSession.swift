import AppKit
import Foundation

@Observable
final class ChatText: Identifiable {
    let id: String
    var text: String
    var finalized = false

    init(id: String, text: String) {
        self.id = id
        self.text = text
    }
}

struct PermissionSuggestion {
    let raw: [String: Any]
    let label: String
}

@Observable
final class PermissionRequest: Identifiable {
    let id: String
    let toolName: String
    let input: [String: Any]
    let description: String?
    let blockedPath: String?
    let suggestions: [PermissionSuggestion]
    let toolUseId: String?
    var resolved = false

    init(id: String, toolName: String, input: [String: Any], description: String?, blockedPath: String?, suggestions: [PermissionSuggestion], toolUseId: String?) {
        self.id = id
        self.toolName = toolName
        self.input = input
        self.description = description
        self.blockedPath = blockedPath
        self.suggestions = suggestions
        self.toolUseId = toolUseId
    }
}

@Observable
final class ChatToolCall: Identifiable {
    enum Status { case running, done, error, denied }

    let id: String
    let name: String
    var input: [String: Any] = [:]
    var partialInput = ""
    var status: Status = .running
    var resultText: String?
    var resultImages: [ChatImage] = []
    var imageFiles: [ChatPreviewItem] = []
    var structured: [String: Any]?
    var permission: PermissionRequest?
    var parentToolUseId: String?
    var children: [ChatToolCall] = []
    var agentText: String?
    var startedAt: Date?
    var finishedAt: Date?
    var taskId: String?
    var backgrounded = false
    var taskStatus: String?
    var taskSummary: String?
    var taskTokens: Int?

    init(id: String, name: String) {
        self.id = id
        self.name = name
    }

    func string(_ key: String) -> String? { input[key] as? String }
}

struct ChatImage: Identifiable {
    let id = UUID()
    let data: Data
    let mediaType: String
    var image: NSImage? {
        if let hit = Self.decoded.object(forKey: id as NSUUID) { return hit }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 1200, kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary) else {
            return NSImage(data: data)
        }
        let image = NSImage(cgImage: cg, size: NSSize(width: CGFloat(cg.width) / 2, height: CGFloat(cg.height) / 2))
        Self.decoded.setObject(image, forKey: id as NSUUID)
        return image
    }

    private static let decoded: NSCache<NSUUID, NSImage> = {
        let c = NSCache<NSUUID, NSImage>()
        c.countLimit = 60
        return c
    }()
}

enum ChatItem: Identifiable {
    case user(id: String, text: String, images: [ChatImage])
    case text(ChatText)
    case thinking(ChatText)
    case tool(ChatToolCall)
    case notice(id: String, text: String, isError: Bool)

    var id: String {
        switch self {
        case .user(let id, _, _): return "u" + id
        case .text(let t): return "t" + t.id
        case .thinking(let t): return "k" + t.id
        case .tool(let c): return "c" + c.id
        case .notice(let id, _, _): return "n" + id
        }
    }
}

struct ChatModelOption: Identifiable, Hashable {
    let value: String
    let displayName: String
    let description: String
    let efforts: [String]
    var id: String { value }
}

struct ContextCategory: Identifiable, Hashable {
    let name: String
    let tokens: Int
    let color: String
    let kind: String
    var id: String { name + kind }
}

struct ContextUsage {
    let total: Int
    let max: Int
    let percentage: Int
    let autoCompactThreshold: Int?
    let autoCompactEnabled: Bool
    let categories: [ContextCategory]
}

struct RateWindow: Identifiable, Hashable, Codable {
    let key: String
    let utilization: Double
    let resetsAt: Date?
    var id: String { key }
}

@Observable
@MainActor
final class ClaudeUsageStore {
    static let shared = ClaudeUsageStore()
    private static let savedKey = "claude.usage.snapshots"
    var windows: [RateWindow] = []
    var subscription: String?
    var overageNote: String?
    var updatedAt: Date?
    var byAccount: [String: Snapshot] = [:] {
        didSet { save() }
    }

    struct Snapshot: Codable {
        var windows: [RateWindow] = []
        var subscription: String?
        var overageNote: String?
        var updatedAt: Date?
    }

    init() {
        if let data = UserDefaults.standard.data(forKey: Self.savedKey),
           let saved = try? JSONDecoder().decode([String: Snapshot].self, from: data) {
            byAccount = saved
        }
    }

    static func key(_ configDir: String?) -> String { configDir ?? "default" }

    func snapshot(for configDir: String?) -> Snapshot {
        byAccount[Self.key(configDir)] ?? Snapshot(windows: windows, subscription: subscription, overageNote: overageNote, updatedAt: updatedAt)
    }

    func record(windows newWindows: [RateWindow]?, overageNote note: String?, configDir: String?, at date: Date = Date()) {
        if let newWindows { windows = Self.sorted(newWindows) }
        overageNote = note
        updatedAt = date
        let key = Self.key(configDir)
        var snap = byAccount[key] ?? .init()
        if let newWindows { snap.windows = Self.sorted(newWindows) }
        snap.overageNote = note
        snap.updatedAt = date
        snap.subscription = snap.subscription ?? subscription
        byAccount[key] = snap
    }

    static func sorted(_ windows: [RateWindow]) -> [RateWindow] {
        let order = ["five_hour": 0, "seven_day": 1]
        return windows.sorted { (order[$0.key] ?? 9, $0.key) < (order[$1.key] ?? 9, $1.key) }
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(byAccount) else { return }
        UserDefaults.standard.set(data, forKey: Self.savedKey)
    }
}

struct MCPServerStatus: Identifiable, Hashable {
    let name: String
    let status: String
    var id: String { name }
    var healthy: Bool { status == "connected" }
    var pending: Bool { status == "pending" }

    var title: String {
        switch status {
        case "connected": return "Connected"
        case "pending": return "Connecting…"
        case "needs-auth": return "Needs sign-in"
        case "failed": return "Couldn’t connect"
        case "disabled": return "Disabled"
        default: return status
        }
    }
}

struct ChatCommand: Identifiable, Hashable {
    let name: String
    let description: String
    var id: String { name }
}

@Observable
@MainActor
final class ChatSession {
    let folder: String
    let configDir: String?
    var sessionId: String?
    var items: [ChatItem] = [] {
        didSet {
            let has = !items.isEmpty
            if hasItems != has { hasItems = has }
        }
    }
    private(set) var hasItems = false
    var historyLoading = false
    @ObservationIgnored var ledger: AgentUsageLedger? = .shared
    @ObservationIgnored var announceResume = true
    var running = false
    var busy = false
    var status: String?
    var model: String = ""
    var modelValue: String = "default"
    var permissionMode: String = "default"
    var effort: String = ""
    var models: [ChatModelOption] = []
    var commands: [ChatCommand] = []
    var mcpServers: [MCPServerStatus] = []
    var pendingPermissions: [PermissionRequest] = []
    var totalCost: Double = 0
    var budgetPaused = false
    @ObservationIgnored private var costBase: Double = 0
    @ObservationIgnored private var budgetAllowance: Double = 0
    var contextPercent: Int?
    var context: ContextUsage?
    var lastError: String?
    var createdPR: String?
    var turnStartedAt: Date?
    var sleeping = false
    /// Called each time the process starts (a new chat, a wake, a resume).
    @ObservationIgnored var onStart: (() -> Void)?
    @ObservationIgnored var lastActivity = Date()
    var memoryBytes = 0
    var expandedTools: Set<String> = []
    var draftRequest: String?
    /// The project is a git checkout this new session could branch off into its own worktree.
    var worktreeAvailable = false
    var worktreeChecking = false
    var worktreeCheckError: String?
    /// The user wants the first message to start the session in a fresh worktree.
    var useWorktree = UserDefaults.standard.object(forKey: "agents.useWorktree") as? Bool ?? true {
        didSet { UserDefaults.standard.set(useWorktree, forKey: "agents.useWorktree") }
    }
    var preparingWorktree = false
    /// Messages typed while Claude is working go straight into the running turn (as "Send now")
    /// instead of waiting in the queue.
    var autoSendNow = UserDefaults.standard.bool(forKey: "agents.autoSendNow") {
        didSet { UserDefaults.standard.set(autoSendNow, forKey: "agents.autoSendNow") }
    }
    /// Called with the first message of a new session, before it is sent.
    @ObservationIgnored var onFirstPrompt: ((String) -> Void)?
    /// Takes over the first message when the session should move into a worktree.
    @ObservationIgnored var onWorktreeSend: ((String, [ChatImage]) -> Void)?
    @ObservationIgnored private var firstPromptSeen = false
    var draftText = ""
    var draftImages: [ChatImage] = []
    var draftFiles: [URL] = []
    var droppedItems: [ChatDropItem] = []
    var dropTargeted = false
    @ObservationIgnored private var dropExit: DispatchWorkItem?
    @ObservationIgnored private var dropIgnoredUntil = Date.distantPast

    @ObservationIgnored private var process: Process?
    @ObservationIgnored private var stdin: FileHandle?
    @ObservationIgnored private var decoder = StreamLineDecoder()
    @ObservationIgnored private var pending: [[String: Any]] = []
    @ObservationIgnored private var flushScheduled = false
    @ObservationIgnored private var stderrTail = ""
    @ObservationIgnored private var tools: [String: ChatToolCall] = [:]
    @ObservationIgnored private var streamTexts: [String: ChatText] = [:]
    @ObservationIgnored private var messageTexts: [String: [ChatText]] = [:]
    @ObservationIgnored private var queuedPrompts: [(id: String, text: String, images: [ChatImage])] = []
    var queuedIDs: [String] = []
    @ObservationIgnored private var injectedThisTurn = 0
    /// Forked copies of the chat answering messages sent while Claude works (Send now → fork).
    @ObservationIgnored private var sideQuestions: [ChatSideQuestion] = []
    @ObservationIgnored private var settleTurn: DispatchWorkItem?
    @ObservationIgnored var newTurnWait: TimeInterval = 20
    @ObservationIgnored private var modeLookup: Task<Void, Never>?
    @ObservationIgnored private var startAfterLookup: (() -> Void)?
    @ObservationIgnored private var modeChosen = false
    @ObservationIgnored private var requestCounter = 0
    @ObservationIgnored private var rollbacks: [String: (label: String, undo: () -> Void)] = [:]
    @ObservationIgnored var transport: (([String: Any]) -> Bool)?
    @ObservationIgnored private var todoCache: (count: Int, todos: [[String: Any]]) = (-1, [])
    @ObservationIgnored private var displayCache: (key: DisplayKey, items: [ChatDisplayItem])?
    var resolvedPermissions = 0
    @ObservationIgnored private var intentionalStop = false
    @ObservationIgnored var onSessionId: ((String) -> Void)?
    @ObservationIgnored var onTurnFinished: (() -> Void)?
    @ObservationIgnored var onNeedsInput: ((PermissionRequest) -> Void)?

    var currentTodos: [[String: Any]] {
        let count = items.count
        if todoCache.count == count { return todoCache.todos }
        var found: [[String: Any]] = []
        for item in items.reversed() {
            if case .tool(let c) = item, c.name == "TodoWrite", let todos = c.input["todos"] as? [[String: Any]] { found = todos; break }
        }
        todoCache = (count, found)
        return found
    }

    var displayItems: [ChatDisplayItem] {
        let key = DisplayKey(count: items.count, pending: pendingCount, resolved: resolvedPermissions, last: items.last?.id)
        if let cached = displayCache, cached.key == key { return cached.items }
        let built = ChatDisplayItem.build(items)
        displayCache = (key, built)
        return built
    }

    private struct DisplayKey: Equatable {
        let count: Int
        let pending: Int
        let resolved: Int
        let last: String?
    }

    var sentPrompts: [String] {
        var seen: [String] = []
        for item in items {
            if case .user(_, let text, _) = item, !text.isEmpty, seen.last != text { seen.append(text) }
        }
        return seen
    }

    func markdownTranscript(title: String) -> String {
        var out = ["# " + title, ""]
        for item in items {
            switch item {
            case .user(_, let text, let images):
                out.append("## You")
                out.append("")
                if !text.isEmpty { out.append(text) }
                if !images.isEmpty { out.append("_\(images.count) image\(images.count == 1 ? "" : "s") attached_") }
                out.append("")
            case .text(let t):
                guard !t.text.isEmpty else { continue }
                out.append("## Claude")
                out.append("")
                out.append(t.text)
                out.append("")
            case .tool(let call):
                let detail = call.string("command") ?? call.string("file_path") ?? call.string("pattern") ?? call.string("description") ?? ""
                out.append("- `\(call.name)`" + (detail.isEmpty ? "" : " " + detail.replacingOccurrences(of: "\n", with: " ").prefix(160)))
            case .notice(_, let text, _):
                out.append("")
                out.append("_\(text)_")
                out.append("")
            case .thinking:
                continue
            }
        }
        return out.joined(separator: "\n")
    }

    var lastAssistantText: String? {
        for item in items.reversed() {
            if case .text(let t) = item, !t.text.isEmpty { return t.text }
        }
        return nil
    }

    @ObservationIgnored var extraEnv: [String: String] = [:]
    @ObservationIgnored var extraDirs: [String] = []
    /// Limits a pipeline puts on this chat. They apply to every process the chat starts, also after
    /// it slept, and can't be loosened from the chat. Nil for ordinary chats.
    @ObservationIgnored var launchPolicy: ChatLaunchPolicy?
    /// Read-only: the pipeline step this chat belongs to is over, so nothing can be sent to it.
    var locked = false
    /// The process is gone, whatever the reason.
    @ObservationIgnored var onExit: (() -> Void)?
    /// Takes over the Stop button: in a pipeline it stops the task, not just this turn.
    @ObservationIgnored var onInterrupt: (() -> Void)?

    init(folder: String, configDir: String?) {
        self.folder = folder
        self.configDir = configDir
    }

    var pendingCount: Int { pendingPermissions.filter { !$0.resolved }.count }

    func setDropHover(_ on: Bool, immediately: Bool = false, now: Date = Date()) {
        if on, now < dropIgnoredUntil { return }
        dropExit?.cancel()
        dropExit = nil
        if !on, immediately {
            if dropTargeted { dropTargeted = false }
            return
        }
        if on, !dropTargeted { dropTargeted = true }
        let work = DispatchWorkItem { [weak self] in self?.dropTargeted = false }
        dropExit = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (on ? 4 : 0.25), execute: work)
    }

    func finishDrop(now: Date = Date()) {
        dropIgnoredUntil = now.addingTimeInterval(0.6)
        setDropHover(false, immediately: true, now: now)
    }

    var pid: pid_t { process?.processIdentifier ?? 0 }

    var canSleep: Bool { running && !busy && pendingCount == 0 }

    func sleep() {
        guard canSleep, process != nil else { return }
        intentionalStop = true
        process?.terminate()
    }

    func wake() {
        guard !running, !locked, let sid = sessionId, !sid.isEmpty else { return }
        let defaults = AgentDefaults.shared
        start(
            resume: sid,
            model: modelValue == "default" || modelValue.isEmpty ? defaults.modelArgument : modelValue,
            effort: effort.isEmpty ? defaults.effortArgument : effort,
            mode: permissionMode
        )
    }

    func start(resume: String? = nil, fork: Bool = false, model: String?, effort: String?, mode: String?, initialPrompt: String? = nil) {
        if modeLookup != nil, launchPolicy == nil {
            guard startAfterLookup == nil else { return }
            startAfterLookup = { [weak self] in
                guard let self else { return }
                self.start(resume: resume, fork: fork, model: model, effort: effort, mode: self.permissionMode, initialPrompt: initialPrompt)
            }
            return
        }
        guard process == nil, let bin = ClaudeLauncher.claudeBinary else {
            if process != nil { return }
            if ClaudeLauncher.claudeBinary == nil { lastError = "Claude Code isn’t installed. Install it, then try again." }
            return
        }
        costBase = totalCost
        var args = ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
                    "--include-partial-messages", "--permission-prompts", "host", "--permission-prompt-tool", "stdio"]
        if let model, !model.isEmpty { args += ["--model", model]; modelValue = model }
        if let effort, !effort.isEmpty { args += ["--effort", effort]; self.effort = effort }
        if let launchPolicy {
            args += ["--permission-mode", launchPolicy.permissionMode]
            permissionMode = launchPolicy.permissionMode
        } else if let mode, !mode.isEmpty, resume != nil || mode != "default" { args += ["--permission-mode", mode]; permissionMode = mode }
        if let resume {
            args += ["--resume", resume]
            if fork { args.append("--fork-session") } else { sessionId = resume }
        }
        if let launchPolicy {
            args += launchPolicy.args
        } else {
            args += StackNotesMCP.args
            for dir in extraDirs { args += ["--add-dir", dir] }
        }

        let p = Process()
        p.executableURL = URL(fileURLWithPath: bin)
        p.arguments = args
        p.currentDirectoryURL = URL(fileURLWithPath: folder)
        p.environment = processEnvironment(bin: bin)

        let inPipe = Pipe(), outPipe = Pipe(), errPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = errPipe
        let decoder = StreamLineDecoder()
        self.decoder = decoder
        pending = []
        outPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let data = h.availableData
            guard !data.isEmpty else { h.readabilityHandler = nil; return }
            let objects = decoder.decode(data)
            guard !objects.isEmpty else { return }
            let batch = StreamBatch(objects: objects)
            DispatchQueue.main.async { self?.enqueue(batch, from: decoder) }
        }
        errPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let data = h.availableData
            guard !data.isEmpty else { h.readabilityHandler = nil; return }
            let s = String(decoding: data, as: UTF8.self)
            DispatchQueue.main.async {
                guard let self else { return }
                self.stderrTail = String((self.stderrTail + s).suffix(2000))
            }
        }
        p.terminationHandler = { [weak self] proc in
            DispatchQueue.main.async { self?.terminated(code: proc.terminationStatus) }
        }
        do {
            try p.run()
        } catch {
            lastError = error.localizedDescription
            return
        }
        process = p
        stdin = inPipe.fileHandleForWriting
        running = true
        sleeping = false
        onStart?()
        intentionalStop = false
        lastActivity = Date()
        lastError = nil
        control("initialize", [:])
        if let initialPrompt, !initialPrompt.isEmpty { send(initialPrompt) }
    }

    /// The environment every Claude process for this chat runs with.
    func processEnvironment(bin: String) -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        for key in env.keys where key == "PULLYARD_TOKEN" || key == "CLAUDECODE" || key.hasPrefix("CLAUDE_CODE_") { env.removeValue(forKey: key) }
        ClaudeProfiles.apply(configDir, to: &env)
        env["PATH"] = [(bin as NSString).deletingLastPathComponent, "/opt/homebrew/bin", "/usr/local/bin", env["PATH"] ?? "/usr/bin:/bin"].joined(separator: ":")
        if let browser = LinkBrowser.helperScript() { env["BROWSER"] = browser }
        env.merge(extraEnv) { _, new in new }
        if let launchPolicy { env.merge(launchPolicy.env) { _, new in new } }
        return env
    }

    func stop() {
        intentionalStop = true
        startAfterLookup = nil
        process?.terminate()
        stopSideQuestions()
    }

    func stopSideQuestions() {
        for side in sideQuestions { side.cancel() }
        sideQuestions.removeAll()
    }

    private func terminated(code: Int32) {
        flush()
        stopSettling()
        defer { onExit?() }
        let wasIntentional = intentionalStop
        intentionalStop = false
        running = false
        busy = false
        process?.terminationHandler = nil
        process = nil
        stdin = nil
        memoryBytes = 0
        costBase = totalCost
        rollbacks.removeAll()
        for t in tools.values where t.status == .running { t.status = wasIntentional ? .done : .error }
        for t in tools.values { Self.retireIfOrphaned(t) }
        if wasIntentional {
            sleeping = sessionId != nil
            pendingPermissions.removeAll()
            return
        }
        for p in pendingPermissions where !p.resolved { p.resolved = true }
        resolvedPermissions += 1
        pendingPermissions.removeAll()
        if code != 0 && code != 15 {
            let tail = stderrTail.trimmingCharacters(in: .whitespacesAndNewlines)
            lastError = "Claude exited with code \(code)" + (tail.isEmpty ? "" : "\n" + String(tail.suffix(600)))
        }
    }

    @discardableResult
    private func write(_ obj: [String: Any]) -> Bool {
        if let transport { return transport(obj) }
        guard let stdin, let data = try? JSONSerialization.data(withJSONObject: obj) else { return false }
        var line = data
        line.append(0x0A)
        do {
            try stdin.write(contentsOf: line)
            return true
        } catch {
            return false
        }
    }

    @discardableResult
    private func control(_ subtype: String, _ extra: [String: Any], rollback: (label: String, undo: () -> Void)? = nil) -> Bool {
        requestCounter += 1
        var req = extra
        req["subtype"] = subtype
        let id = "gl-\(requestCounter)-\(subtype)"
        guard write(["type": "control_request", "request_id": id, "request": req]) else { return false }
        if let rollback { rollbacks[id] = rollback }
        return true
    }

    func returnToComposer(_ text: String, images: [ChatImage], reason: String) {
        preparingWorktree = false
        lastError = reason
        draftRequest = text
        draftImages = images + draftImages
    }

    func send(_ text: String, images: [ChatImage] = []) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !locked, !trimmed.isEmpty || !images.isEmpty else { return }
        if items.isEmpty, !firstPromptSeen {
            if worktreeAvailable || worktreeCheckError != nil, useWorktree, let move = onWorktreeSend {
                move(trimmed, images)
                return
            }
            firstPromptSeen = true
            onFirstPrompt?(trimmed)
        }
        lastActivity = Date()
        let id = UUID().uuidString
        items.append(.user(id: id, text: trimmed, images: images))
        guard running, !busy, !budgetPaused else {
            queuedPrompts.append((id, trimmed, images))
            queuedIDs.append(id)
            if autoSendNow, running, busy { sendNow(id) }
            return
        }
        deliver(trimmed, images: images)
    }

    func sendNow(_ id: String) {
        guard let index = queuedPrompts.firstIndex(where: { $0.id == id }) else { return }
        if busy, running {
            let prompt = queuedPrompts.remove(at: index)
            queuedIDs.removeAll { $0 == id }
            moveToEnd(prompt.id)
            if AgentDefaults.shared.sendNowMode == .fork, askFork(prompt) { return }
            steer(prompt)
            return
        }
        let prompt = queuedPrompts.remove(at: index)
        queuedPrompts.insert(prompt, at: 0)
        queuedIDs.removeAll { $0 == id }
        queuedIDs.insert(id, at: 0)
        budgetPaused = false
        flushQueue()
    }

    /// Hands a message to the working agent at its next step, marked high priority. When the turn
    /// has already ended, the message goes first in the queue instead.
    private func steer(_ prompt: (id: String, text: String, images: [ChatImage])) {
        guard busy, running else {
            queuedPrompts.insert(prompt, at: 0)
            queuedIDs.insert(prompt.id, at: 0)
            flushQueue()
            return
        }
        guard write(userMessage(Self.midTurnNote + prompt.text, images: prompt.images)) else {
            items.append(.notice(id: UUID().uuidString, text: "Message wasn’t delivered — the Claude process isn’t responding. Reconnect and send it again.", isError: true))
            return
        }
        injectedThisTurn += 1
        if settleTurn != nil { settle(after: newTurnWait) }
    }

    /// Sends a message to a forked copy of this chat first. A question is answered there, so the
    /// working agent carries on undisturbed; anything the agent has to act on comes back as a
    /// hand-off and goes to the agent. Returns false when a fork can't be started.
    private func askFork(_ prompt: (id: String, text: String, images: [ChatImage])) -> Bool {
        // A fork would be a second agent holding the same stage; under a policy the message goes to the agent itself.
        guard launchPolicy == nil, transport == nil, let sid = sessionId, !sid.isEmpty, let bin = ClaudeLauncher.claudeBinary else { return false }
        let answer = ChatText(id: "side:" + UUID().uuidString, text: "")
        var args = ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
                    "--include-partial-messages", "--resume", sid, "--fork-session", "--no-session-persistence",
                    "--permission-mode", "default"]
        if !modelValue.isEmpty, modelValue != "default" { args += ["--model", modelValue] }
        if !effort.isEmpty { args += ["--effort", effort] }
        args += StackNotesMCP.args
        for dir in extraDirs { args += ["--add-dir", dir] }
        let side = ChatSideQuestion(answer: answer)
        side.onCost = { [weak self] cost in self?.ledger?.record(cost: cost) }
        side.onFailure = { [weak self] message in
            self?.items.append(.notice(id: UUID().uuidString, text: message, isError: true))
        }
        side.onReveal = { [weak self] in
            guard let self else { return }
            self.items.append(.notice(id: UUID().uuidString, text: "Answered by a parallel copy of this chat while Claude keeps working.", isError: false))
            self.items.append(.text(answer))
        }
        side.onHandoff = { [weak self] in self?.steer(prompt) }
        side.onFinish = { [weak self, weak side] in
            self?.sideQuestions.removeAll { $0 === side }
        }
        guard side.start(bin: bin, args: args, folder: folder, environment: processEnvironment(bin: bin),
                         message: userMessage(Self.forkNote + prompt.text, images: prompt.images)) else { return false }
        sideQuestions.append(side)
        lastActivity = Date()
        return true
    }

    /// Prefixed to a message answered by a forked copy of the chat. Not shown in the transcript.
    static let forkNote = "[Message sent while the main agent is busy working. You are a parallel copy of this conversation that only answers questions, so the user isn't kept waiting. First decide: if the message asks for any change, action or work (edit, fix, add, remove, run, try, stop, do it differently, keep in mind for the task, and so on), reply with exactly \(ChatSideQuestion.handoff) and nothing else — it is passed to the main agent, which will act on it. Otherwise it is a question or remark that only needs a reply: answer it directly and concisely from what the conversation shows, reading files only if you must. Never mention being a copy or what you are allowed to do.]\n\n"

    /// Prefixed to a message handed to Claude in the middle of a turn, so it gives the message
    /// priority at its next step without abandoning the task. Not shown in the transcript.
    static let midTurnNote = "[The user sent this while you were working. It is high priority: read it now and apply it from your very next step. Keep going with the task unless it tells you to stop or change course.]\n\n"

    private func moveToEnd(_ id: String) {
        guard let index = items.firstIndex(where: { $0.id == "u" + id }), index != items.count - 1 else { return }
        items.append(items.remove(at: index))
    }

    private func userMessage(_ text: String, images: [ChatImage]) -> [String: Any] {
        var content: [[String: Any]] = images.map {
            ["type": "image", "source": ["type": "base64", "media_type": $0.mediaType, "data": $0.data.base64EncodedString()]]
        }
        if !text.isEmpty { content.append(["type": "text", "text": text]) }
        return ["type": "user", "message": ["role": "user", "content": content]]
    }

    func cancelQueued(_ id: String) -> String? {
        guard let index = queuedPrompts.firstIndex(where: { $0.id == id }) else { return nil }
        let prompt = queuedPrompts.remove(at: index)
        queuedIDs.removeAll { $0 == id }
        items.removeAll { $0.id == "u" + id }
        return prompt.text
    }

    private func deliver(_ text: String, images: [ChatImage]) {
        guard write(userMessage(text, images: images)) else {
            items.append(.notice(id: UUID().uuidString, text: "Message wasn’t delivered — the Claude process isn’t responding. Reconnect and send it again.", isError: true))
            busy = false
            return
        }
        busy = true
        status = nil
        turnStartedAt = Date()
    }

    func continuePastBudget() {
        budgetAllowance = SessionCost.nextAllowance(cost: totalCost, budget: SessionCost.budget)
        budgetPaused = false
        flushQueue()
    }

    @discardableResult
    private func flushQueue() -> Bool {
        guard running, !busy, !budgetPaused, !queuedPrompts.isEmpty else { return false }
        let next = queuedPrompts.removeFirst()
        queuedIDs.removeAll { $0 == next.id }
        moveToEnd(next.id)
        deliver(next.text, images: next.images)
        return true
    }

    nonisolated static func isAuthError(_ text: String) -> Bool {
        let s = text.lowercased()
        if ["/login", "not logged in", "please log in", "invalid api key", "authentication_error", "oauth token", "token has expired", "token expired", "invalid x-api-key"].contains(where: { s.contains($0) }) { return true }
        return s.contains("401") && ["unauthorized", "authentication", "api error"].contains { s.contains($0) }
    }

    func interrupt() {
        if let onInterrupt { onInterrupt(); return }
        control("interrupt", [:])
        if busy { items.append(.notice(id: UUID().uuidString, text: "Interrupted", isError: false)) }
    }

    func stop(_ call: ChatToolCall) {
        if let id = call.taskId {
            control("stop_task", ["task_id": id])
            call.taskStatus = "stopping"
        } else if call.status == .running {
            interrupt()
        }
    }

    func setModel(_ value: String) {
        let previous = modelValue
        modelValue = value
        guard running else { return }
        control("set_model", ["model": value], rollback: ("model", { [weak self] in self?.modelValue = previous }))
    }

    func setPermissionMode(_ mode: String) {
        guard launchPolicy == nil else { return }
        modeChosen = true
        let previous = permissionMode
        permissionMode = mode
        guard running else { return }
        control("set_permission_mode", ["mode": mode], rollback: ("permission mode", { [weak self] in self?.permissionMode = previous }))
    }

    func setEffort(_ level: String) {
        let previous = effort
        effort = level
        guard running else { return }
        control("apply_flag_settings", ["settings": ["effortLevel": level.isEmpty ? NSNull() as Any : level as Any]], rollback: ("effort", { [weak self] in self?.effort = previous }))
    }

    func respond(_ req: PermissionRequest, allow: Bool, always: PermissionSuggestion? = nil, message: String? = nil, updatedInput: [String: Any]? = nil) {
        guard !req.resolved else { return }
        req.resolved = true
        resolvedPermissions += 1
        lastActivity = Date()
        var response: [String: Any]
        if allow {
            response = ["behavior": "allow", "updatedInput": updatedInput ?? req.input]
            if let always, launchPolicy == nil { response["updatedPermissions"] = [always.raw] }
        } else {
            response = ["behavior": "deny", "message": message?.isEmpty == false ? message! : "The user declined this action"]
        }
        write(["type": "control_response", "response": ["subtype": "success", "request_id": req.id, "response": response]])
        pendingPermissions.removeAll { $0.resolved }
        if !allow, let id = req.toolUseId, let tool = tools[id] { tool.status = .denied }
    }

    /// The user leaves or comes back while the agent works. What it asked so far is refused, so that it goes on.
    func setUnattended(_ on: Bool) {
        launchPolicy?.unattended = on
        guard on, launchPolicy != nil else { return }
        for p in pendingPermissions where !p.resolved { respond(p, allow: false, message: ChatLaunchPolicy.refusal(p.toolName)) }
    }

    private static let flushInterval: TimeInterval = 0.05

    private func enqueue(_ batch: StreamBatch, from source: StreamLineDecoder) {
        guard source === decoder else { return }
        pending += batch.objects
        guard !flushScheduled else { return }
        flushScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.flushInterval) { [weak self] in self?.flush() }
    }

    private func flush() {
        flushScheduled = false
        let objects = pending
        pending = []
        guard !objects.isEmpty else { return }
        lastActivity = Date()
        for o in objects { handle(o) }
    }

    func handle(_ o: [String: Any]) {
        switch o["type"] as? String {
        case "system": handleSystem(o)
        case "stream_event": handleStream(o)
        case "assistant": handleAssistant(o)
        case "user": handleUser(o)
        case "result": handleResult(o)
        case "control_request": handleControlRequest(o)
        case "rate_limit_event": handleRateLimit(o)
        case "control_response": handleControlResponse(o)
        default: break
        }
    }

    private func handleSystem(_ o: [String: Any]) {
        switch o["subtype"] as? String {
        case "init":
            if let sid = o["session_id"] as? String, sid != sessionId {
                sessionId = sid
                onSessionId?(sid)
            }
            if let m = o["model"] as? String { model = m }
            if let pm = o["permissionMode"] as? String { permissionMode = pm }
            if let servers = o["mcp_servers"] as? [[String: Any]] {
                mcpServers = servers.compactMap { s in
                    guard let name = s["name"] as? String else { return nil }
                    return MCPServerStatus(name: name, status: s["status"] as? String ?? "unknown")
                }
            }
            if settleTurn != nil { settle(after: newTurnWait) }
            flushQueue()
        case "status":
            let s = o["status"] as? String
            status = s == "compacting" ? "Compacting context…" : (s == "requesting" ? nil : s)
        case "compact_boundary":
            items.append(.notice(id: UUID().uuidString, text: "Context compacted", isError: false))
        case "permission_denied":
            if let id = o["tool_use_id"] as? String, let tool = tools[id] {
                tool.status = .denied
                tool.resultText = o["message"] as? String
            }
        case "task_started":
            guard let tool = taskTool(o) else { return }
            tool.taskId = o["task_id"] as? String ?? tool.taskId
            if o["is_backgrounded"] as? Bool == true { tool.backgrounded = true }
        case "task_progress":
            guard let tool = taskTool(o) else { return }
            if let tokens = (o["usage"] as? [String: Any])?["total_tokens"] as? Int { tool.taskTokens = tokens }
        case "task_updated":
            guard let tool = taskTool(o), let patch = o["patch"] as? [String: Any] else { return }
            if patch["is_backgrounded"] as? Bool == true { tool.backgrounded = true }
            if let status = patch["status"] as? String {
                tool.taskStatus = status
                if status != "running", status != "pending" { tool.finishedAt = tool.finishedAt ?? Date() }
            }
        case "task_notification":
            guard let tool = taskTool(o) else { return }
            tool.taskStatus = o["status"] as? String ?? "completed"
            if let summary = o["summary"] as? String, !summary.isEmpty { tool.taskSummary = summary }
            if tool.backgrounded || tool.finishedAt == nil { tool.finishedAt = Date() }
        default:
            break
        }
    }

    private func taskTool(_ o: [String: Any]) -> ChatToolCall? {
        if let id = o["tool_use_id"] as? String, let tool = tools[id] { return tool }
        guard let taskId = o["task_id"] as? String else { return nil }
        return tools.values.first { $0.taskId == taskId }
    }

    private func streamKey(_ o: [String: Any], index: Int) -> String {
        let mid = (o["api_message_id"] as? String) ?? "m"
        return "\(mid):\(index)"
    }

    private func handleStream(_ o: [String: Any]) {
        continueTurnIfSettling(o)
        guard let ev = o["event"] as? [String: Any], let type = ev["type"] as? String else { return }
        let parent = o["parent_tool_use_id"] as? String
        switch type {
        case "content_block_start":
            guard let index = ev["index"] as? Int, let block = ev["content_block"] as? [String: Any] else { return }
            let key = streamKey(o, index: index)
            switch block["type"] as? String {
            case "text":
                guard parent == nil else { return }
                let t = ChatText(id: key, text: "")
                streamTexts[key] = t
                messageTexts[(o["api_message_id"] as? String) ?? "m", default: []].append(t)
                items.append(.text(t))
            case "thinking":
                guard parent == nil else { return }
                let t = ChatText(id: key, text: "")
                streamTexts[key] = t
                items.append(.thinking(t))
            case "tool_use":
                guard let id = block["id"] as? String, let name = block["name"] as? String, tools[id] == nil else { return }
                let call = ChatToolCall(id: id, name: name)
                call.parentToolUseId = parent
                call.startedAt = Date()
                tools[id] = call
                streamTexts[key] = ChatText(id: "tool:" + id, text: "")
                if let parent { tools[parent]?.children.append(call) } else { items.append(.tool(call)) }
            default:
                break
            }
        case "content_block_delta":
            guard let index = ev["index"] as? Int, let delta = ev["delta"] as? [String: Any] else { return }
            let key = streamKey(o, index: index)
            switch delta["type"] as? String {
            case "text_delta": streamTexts[key]?.text += delta["text"] as? String ?? ""
            case "thinking_delta": streamTexts[key]?.text += delta["thinking"] as? String ?? ""
            case "input_json_delta":
                if let holder = streamTexts[key], holder.id.hasPrefix("tool:") {
                    let id = String(holder.id.dropFirst(5))
                    tools[id]?.partialInput += delta["partial_json"] as? String ?? ""
                }
            default: break
            }
        default:
            break
        }
    }

    private func handleAssistant(_ o: [String: Any]) {
        continueTurnIfSettling(o)
        guard let msg = o["message"] as? [String: Any], let content = msg["content"] as? [[String: Any]] else { return }
        let parent = o["parent_tool_use_id"] as? String
        let mid = (msg["id"] as? String) ?? "m"
        if let m = msg["model"] as? String, parent == nil { model = m }
        for block in content {
            switch block["type"] as? String {
            case "text":
                let full = block["text"] as? String ?? ""
                if let parent {
                    if !full.isEmpty { tools[parent]?.agentText = full }
                    continue
                }
                if let existing = messageTexts[mid]?.first(where: { !$0.finalized }) {
                    existing.text = full
                    existing.finalized = true
                } else if !full.isEmpty {
                    let t = ChatText(id: mid + ":" + UUID().uuidString, text: full)
                    t.finalized = true
                    messageTexts[mid, default: []].append(t)
                    items.append(.text(t))
                }
            case "tool_use":
                guard let id = block["id"] as? String, let name = block["name"] as? String else { continue }
                let call = tools[id] ?? {
                    let c = ChatToolCall(id: id, name: name)
                    c.parentToolUseId = parent
                    c.startedAt = Date()
                    tools[id] = c
                    if let parent { tools[parent]?.children.append(c) } else { items.append(.tool(c)) }
                    return c
                }()
                call.input = block["input"] as? [String: Any] ?? [:]
            todoCache = (-1, [])
                call.partialInput = ""
            default:
                break
            }
        }
    }

    private func handleUser(_ o: [String: Any]) {
        guard let msg = o["message"] as? [String: Any], let content = msg["content"] as? [[String: Any]] else { return }
        for block in content where block["type"] as? String == "tool_result" {
            guard let id = block["tool_use_id"] as? String, let tool = tools[id] else { continue }
            if tool.status != .denied { tool.status = (block["is_error"] as? Bool == true) ? .error : .done }
            tool.resultText = ChatSession.resultText(block["content"])
            tool.resultImages = ChatSession.resultImages(block["content"])
            tool.structured = ChatSession.trimmed(o["tool_use_result"] as? [String: Any])
            scanImageFiles([tool])
            if let bg = tool.structured?["backgroundTaskId"] as? String {
                tool.taskId = bg
                tool.backgrounded = true
            }
            if !tool.backgrounded { tool.finishedAt = Date() }
            if tool.name == "Bash", let command = tool.input["command"] as? String, AgentShip.createCommands.contains(where: { command.contains($0) }),
               let url = tool.resultText.flatMap(AgentShip.pullRequestURL) {
                createdPR = url
            }
        }
    }

    static let maxResultLength = 64_000

    nonisolated static func trimmed(_ structured: [String: Any]?) -> [String: Any]? {
        guard var s = structured else { return nil }
        s.removeValue(forKey: "originalFile")
        for key in ["stdout", "stderr", "content"] {
            if let v = s[key] as? String, v.utf8.count > maxResultLength { s[key] = String(v.prefix(maxResultLength)) }
        }
        if var file = s["file"] as? [String: Any], let c = file["content"] as? String, c.utf8.count > maxResultLength {
            file["content"] = String(c.prefix(maxResultLength))
            s["file"] = file
        }
        return s
    }

    nonisolated static func historyUserItem(id: String, text raw: String) -> ChatItem? {
        var text = raw.replacingOccurrences(of: "<system-reminder>[\\s\\S]*?</system-reminder>", with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: "</?pasted_content[^>]*>", with: "", options: .regularExpression)
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("<task-notification>") { return taskNotificationItem(id: id, text: text) }
        if text.hasPrefix("[Request interrupted by user") { return .notice(id: id, text: "Interrupted", isError: false) }
        if text.isEmpty || text.hasPrefix("<command-name>") || text.hasPrefix("<local-command") || text.hasPrefix("<command-message>") || text.hasPrefix("Caveat:") { return nil }
        return .user(id: id, text: text, images: [])
    }

    nonisolated static func taskNotificationItem(id: String, text: String) -> ChatItem {
        func tag(_ name: String) -> String? {
            guard let r = text.range(of: "<\(name)>[\\s\\S]*?</\(name)>", options: .regularExpression) else { return nil }
            let inner = text[r].dropFirst(name.count + 2).dropLast(name.count + 3)
            return String(inner)
                .replacingOccurrences(of: "&lt;", with: "<")
                .replacingOccurrences(of: "&gt;", with: ">")
                .replacingOccurrences(of: "&quot;", with: "\"")
                .replacingOccurrences(of: "&#39;", with: "'")
                .replacingOccurrences(of: "&amp;", with: "&")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let status = tag("status") ?? ""
        let summary = tag("summary") ?? ""
        let failed = status == "failed" || summary.range(of: "exit code [1-9]", options: .regularExpression) != nil
        let verb: String
        switch status {
        case "completed": verb = failed ? "failed" : "finished"
        case "failed": verb = "failed"
        case "killed", "stopped": verb = "stopped"
        default: verb = status.isEmpty ? "updated" : status
        }
        var subject = summary
        if let open = summary.firstIndex(of: "\""), let close = summary.lastIndex(of: "\""), open < close {
            subject = String(summary[summary.index(after: open)..<close])
        }
        subject = subject.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        if subject.count > 60 { subject = String(subject.prefix(59)) + "…" }
        let label = summary.hasPrefix("Agent") ? "Agent" : "Background task"
        return .notice(id: id, text: subject.isEmpty ? "\(label) \(verb)" : "\(label) \(verb) · \(subject)", isError: failed)
    }

    nonisolated static func resultText(_ content: Any?) -> String? {
        let text: String
        if let s = content as? String {
            text = s
        } else if let arr = content as? [[String: Any]] {
            text = arr.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }.joined(separator: "\n")
        } else {
            return nil
        }
        guard text.utf8.count > maxResultLength else { return text }
        return String(text.prefix(maxResultLength)) + "\n… output truncated (\(ByteCountFormatter.string(fromByteCount: Int64(text.utf8.count), countStyle: .file)) total)"
    }

    private func handleResult(_ o: [String: Any]) {
        status = nil
        let before = totalCost
        if let c = o["total_cost_usd"] as? Double {
            totalCost = SessionCost.total(base: costBase, reported: c)
            if SessionCost.overBudget(cost: totalCost, budget: SessionCost.budget, allowance: budgetAllowance) { budgetPaused = true }
        }
        ledger?.record(cost: totalCost - before)
        for t in tools.values where t.status == .running { t.status = .done }
        if o["is_error"] as? Bool == true {
            let sub = o["subtype"] as? String ?? ""
            let text = sub == "error_during_execution" ? "Stopped" : (o["result"] as? String ?? sub)
            if sub != "error_during_execution" && Self.isAuthError(text) {
                lastError = text
            } else {
                items.append(.notice(id: UUID().uuidString, text: text, isError: sub != "error_during_execution"))
            }
        }
        control("get_context_usage", [:])
        trimItems()
        guard injectedThisTurn > 0 else {
            finishTurn()
            return
        }
        injectedThisTurn = 0
        settle(after: 1.5)
    }

    private func settle(after delay: TimeInterval) {
        stopSettling()
        let work = DispatchWorkItem { [weak self] in self?.finishTurn() }
        settleTurn = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func stopSettling() {
        settleTurn?.cancel()
        settleTurn = nil
    }

    private func finishTurn() {
        stopSettling()
        busy = false
        if !flushQueue() { onTurnFinished?() }
    }

    private func continueTurnIfSettling(_ o: [String: Any]) {
        guard settleTurn != nil, !(o["parent_tool_use_id"] is String) else { return }
        stopSettling()
        turnStartedAt = Date()
    }

    func trimItems(limit: Int = 2000) {
        guard items.count > limit else { return }
        let drop = items.count - limit * 4 / 5
        for case .tool(let c) in items.prefix(drop) { tools[c.id] = nil }
        items.removeFirst(drop)
        items.removeAll { $0.id == "nolder" }
        items.insert(.notice(id: "older", text: "Showing the latest messages", isError: false), at: 0)
    }

    private func handleControlRequest(_ o: [String: Any]) {
        guard let id = o["request_id"] as? String, let req = o["request"] as? [String: Any] else { return }
        guard req["subtype"] as? String == "can_use_tool" else {
            write(["type": "control_response", "response": ["subtype": "error", "request_id": id, "error": "Unsupported"]])
            return
        }
        let suggestions: [PermissionSuggestion] = (req["permission_suggestions"] as? [[String: Any]] ?? []).compactMap { s in
            switch s["type"] as? String {
            case "addRules":
                let rules = (s["rules"] as? [[String: Any]] ?? []).map { r -> String in
                    let tool = r["toolName"] as? String ?? ""
                    if let c = r["ruleContent"] as? String { return "\(tool)(\(c))" }
                    return tool
                }
                return PermissionSuggestion(raw: s, label: rules.joined(separator: ", "))
            case "addDirectories":
                let dirs = (s["directories"] as? [String] ?? []).map { ($0 as NSString).lastPathComponent }
                return PermissionSuggestion(raw: s, label: "access to " + dirs.joined(separator: ", "))
            case "setMode":
                return PermissionSuggestion(raw: s, label: "mode " + (s["mode"] as? String ?? ""))
            default:
                return nil
            }
        }
        let p = PermissionRequest(
            id: id,
            toolName: req["tool_name"] as? String ?? "?",
            input: req["input"] as? [String: Any] ?? [:],
            description: req["description"] as? String,
            blockedPath: req["blocked_path"] as? String,
            // A pipeline keeps no rules, so "Always allow" would only allow once.
            suggestions: launchPolicy == nil ? suggestions : [],
            toolUseId: req["tool_use_id"] as? String
        )
        if let tid = p.toolUseId, let tool = tools[tid] {
            tool.permission = p
            if tool.input.isEmpty { tool.input = p.input }
        } else {
            let call = ChatToolCall(id: p.toolUseId ?? id, name: p.toolName)
            call.input = p.input
            call.permission = p
            tools[call.id] = call
            items.append(.tool(call))
        }
        if launchPolicy?.unattended == true { return respond(p, allow: false, message: ChatLaunchPolicy.refusal(p.toolName)) }
        pendingPermissions.append(p)
        onNeedsInput?(p)
    }

    private func handleRateLimit(_ o: [String: Any]) {
        guard let info = o["rate_limit_info"] as? [String: Any] else { return }
        let windows = (info["unifiedWindows"] as? [String: [String: Any]]).map { windows in
            windows.map { key, w in
                RateWindow(key: key, utilization: w["utilization"] as? Double ?? 0, resetsAt: (w["resetsAt"] as? Double).map { Date(timeIntervalSince1970: $0) })
            }
        }
        let status = info["status"] as? String
        let note = status == "rejected" ? "Limit reached" : status == "allowed_warning" ? "Close to the limit" : nil
        ClaudeUsageStore.shared.record(windows: windows, overageNote: note, configDir: configDir)
    }

    func refreshContext() {
        guard running else { return }
        control("get_context_usage", [:])
    }

    func compact() {
        send("/compact")
    }

    private func handleControlResponse(_ o: [String: Any]) {
        guard let r = o["response"] as? [String: Any], let rid = r["request_id"] as? String else { return }
        let rollback = rollbacks.removeValue(forKey: rid)
        if r["subtype"] as? String == "error" {
            guard let rollback else { return }
            rollback.undo()
            let reason = (r["error"] as? String).map { ": " + $0 } ?? ""
            items.append(.notice(id: UUID().uuidString, text: "Couldn’t change \(rollback.label)\(reason)", isError: true))
            return
        }
        guard let body = r["response"] as? [String: Any] else { return }
        if rid.hasSuffix("-initialize") {
            models = (body["models"] as? [[String: Any]] ?? []).compactMap { m in
                guard let v = m["value"] as? String else { return nil }
                return ChatModelOption(value: v, displayName: m["displayName"] as? String ?? v, description: m["description"] as? String ?? "", efforts: m["supportedEffortLevels"] as? [String] ?? [])
            }
            AgentDefaults.shared.remember(models: models)
            if let sub = (body["account"] as? [String: Any])?["subscriptionType"] as? String {
                let plan = sub.replacingOccurrences(of: "Claude ", with: "")
                ClaudeUsageStore.shared.subscription = plan
                ClaudeUsageStore.shared.byAccount[ClaudeUsageStore.key(configDir), default: .init()].subscription = plan
            }
            commands = (body["commands"] as? [[String: Any]] ?? []).compactMap { c in
                guard let n = c["name"] as? String else { return nil }
                return ChatCommand(name: n, description: c["description"] as? String ?? "")
            }
        } else if rid.hasSuffix("-get_context_usage") {
            let total = (body["totalTokens"] as? NSNumber)?.intValue ?? 0
            let max = (body["maxTokens"] as? NSNumber)?.intValue ?? 0
            let pct = (body["percentage"] as? NSNumber)?.intValue ?? (max > 0 ? total * 100 / max : 0)
            contextPercent = pct
            let cats = (body["categories"] as? [[String: Any]] ?? []).compactMap { c -> ContextCategory? in
                guard let name = c["name"] as? String else { return nil }
                return ContextCategory(name: name, tokens: (c["tokens"] as? NSNumber)?.intValue ?? 0, color: c["color"] as? String ?? "", kind: c["kind"] as? String ?? "used")
            }
            context = ContextUsage(
                total: total,
                max: max,
                percentage: pct,
                autoCompactThreshold: (body["autoCompactThreshold"] as? NSNumber)?.intValue,
                autoCompactEnabled: body["isAutoCompactEnabled"] as? Bool ?? true,
                categories: cats
            )
        }
    }

    nonisolated static func readTail(_ file: URL, maxBytes: Int = 6 << 20) -> (data: Data, truncated: Bool)? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return nil }
        guard size > UInt64(maxBytes) else {
            try? handle.seek(toOffset: 0)
            return (handle.readDataToEndOfFile(), false)
        }
        try? handle.seek(toOffset: size - UInt64(maxBytes))
        var data = handle.readDataToEndOfFile()
        if let newline = data.firstIndex(of: 0x0A) { data = data[data.index(after: newline)...] }
        return (Data(data), true)
    }

    /// Marks a background command or sub-agent whose process has ended as stopped, so it no longer shows as working.
    static func retireIfOrphaned(_ call: ChatToolCall) {
        guard taskTools.contains(call.name), ChatTaskState(call).isActive else { return }
        call.taskStatus = "stopped"
        if call.status == .running { call.status = .done }
    }

    func loadHistory(from file: URL, limit: Int = 600) {
        guard !historyLoading else { return }
        historyLoading = true
        tightenMode(from: file)
        Task { @MainActor [weak self] in
            let history = await Task.detached(priority: .userInitiated) { ChatSession.parseHistory(file, limit: limit) }.value
            guard let self else { return }
            self.historyLoading = false
            if let history { self.apply(history) }
        }
    }

    private func tightenMode(from file: URL) {
        guard !running, launchPolicy == nil, modeLookup == nil else { return }
        modeLookup = Task { @MainActor [weak self] in
            let own = await Task.detached(priority: .userInitiated) { ChatSession.lastMode(in: file) }.value
            guard let self else { return }
            self.modeLookup = nil
            if !self.modeChosen, self.launchPolicy == nil, let own { self.permissionMode = Self.stricterMode(own, self.permissionMode) }
            let start = self.startAfterLookup
            self.startAfterLookup = nil
            start?()
            self.flushQueue()
        }
    }

    nonisolated static func stricterMode(_ own: String, _ fallback: String) -> String {
        let order = ["plan", "dontAsk", "default", "acceptEdits", "auto", "bypassPermissions"]
        guard let a = order.firstIndex(of: own), let b = order.firstIndex(of: fallback) else { return fallback }
        return a < b ? own : fallback
    }

    nonisolated static func lastMode(in file: URL) -> String? {
        guard let data = try? Data(contentsOf: file, options: .mappedIfSafe) else { return nil }
        let key = Data("\"permissionMode\"".utf8), newline = Data([0x0A])
        var end = data.endIndex
        while let hit = data.range(of: key, options: .backwards, in: data.startIndex..<end) {
            let from = data.range(of: newline, options: .backwards, in: data.startIndex..<hit.lowerBound)?.upperBound ?? data.startIndex
            let to = data.range(of: newline, in: hit.upperBound..<data.endIndex)?.lowerBound ?? data.endIndex
            if let o = try? JSONSerialization.jsonObject(with: data.subdata(in: from..<to)) as? [String: Any],
               o["isSidechain"] as? Bool != true, let mode = o["permissionMode"] as? String {
                return mode == "manual" ? "default" : mode
            }
            end = from
        }
        return nil
    }

    func apply(_ history: ChatHistory) {
        for case .tool(let c) in history.items {
            tools[c.id] = c
            // A background task from an earlier process can't still be running: that process is gone.
            if !running { Self.retireIfOrphaned(c) }
        }
        var head = history.items
        if history.partial { head.insert(.notice(id: "older", text: "Showing the latest messages", isError: false), at: 0) }
        if !head.isEmpty, announceResume {
            head.append(.notice(id: "resumed", text: "Session resumed", isError: false))
        }
        items = head + items
        scanImageFiles(history.items.compactMap { if case .tool(let c) = $0 { return c } else { return nil } })
        DispatchQueue.global(qos: .utility).async { MemoryRelief.release() }
    }

    func scanImageFiles(_ calls: [ChatToolCall]) {
        let jobs = calls.compactMap { ToolImageScan($0, folder: folder) }
        guard !jobs.isEmpty else { return }
        let byId = Dictionary(calls.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        Task {
            let found = await Task.detached(priority: .utility) {
                jobs.compactMap { job -> (String, [ChatPreviewItem])? in
                    let items = job.run()
                    return items.isEmpty ? nil : (job.id, items)
                }
            }.value
            for (id, items) in found { byId[id]?.imageFiles = items }
        }
    }

    nonisolated static func resultImages(_ content: Any?) -> [ChatImage] {
        guard let blocks = content as? [[String: Any]] else { return [] }
        return blocks.prefix(24).compactMap { block -> ChatImage? in
            guard block["type"] as? String == "image", let source = block["source"] as? [String: Any], source["type"] as? String == "base64",
                  let encoded = source["data"] as? String, let bytes = Data(base64Encoded: encoded) else { return nil }
            return ChatImage(data: bytes, mediaType: source["media_type"] as? String ?? "image/png")
        }
    }

    nonisolated static func parseHistory(_ file: URL, limit: Int = 600) -> ChatHistory? {
        guard let (data, truncated) = readTail(file) else { return nil }
        var loaded: [ChatItem] = []
        var map: [String: ChatToolCall] = [:]
        for line in data.split(separator: 0x0A) {
            guard let o = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else { continue }
            guard o["isSidechain"] as? Bool != true, o["isMeta"] as? Bool != true else { continue }
            let type = o["type"] as? String
            guard let msg = o["message"] as? [String: Any] else { continue }
            if type == "user" {
                if let s = msg["content"] as? String {
                    if o["isCompactSummary"] as? Bool == true { continue }
                    if let item = ChatSession.historyUserItem(id: (o["uuid"] as? String) ?? UUID().uuidString, text: s) { loaded.append(item) }
                } else if let blocks = msg["content"] as? [[String: Any]] {
                    var texts: [String] = []
                    var pictures: [ChatImage] = []
                    for b in blocks {
                        if b["type"] as? String == "image", let source = b["source"] as? [String: Any], source["type"] as? String == "base64",
                           let encoded = source["data"] as? String, let bytes = Data(base64Encoded: encoded) {
                            pictures.append(ChatImage(data: bytes, mediaType: source["media_type"] as? String ?? "image/png"))
                            continue
                        }
                        if b["type"] as? String == "tool_result", let id = b["tool_use_id"] as? String, let tool = map[id] {
                            tool.status = (b["is_error"] as? Bool == true) ? .error : .done
                            tool.resultText = ChatSession.resultText(b["content"])
                            tool.resultImages = ChatSession.resultImages(b["content"])
                            tool.structured = ChatSession.trimmed(o["toolUseResult"] as? [String: Any])
                        } else if b["type"] as? String == "text", let s = b["text"] as? String, !s.hasPrefix("<") {
                            texts.append(s)
                        }
                    }
                    let uid = (o["uuid"] as? String) ?? UUID().uuidString
                    if !texts.isEmpty, let item = ChatSession.historyUserItem(id: uid, text: texts.joined(separator: "\n")) {
                        if case .user(let id, let text, _) = item, !pictures.isEmpty {
                            loaded.append(.user(id: id, text: text, images: pictures))
                        } else {
                            loaded.append(item)
                        }
                    } else if !pictures.isEmpty {
                        loaded.append(.user(id: uid, text: "", images: pictures))
                    }
                }
            } else if type == "assistant", let blocks = msg["content"] as? [[String: Any]] {
                let uuid = (o["uuid"] as? String) ?? UUID().uuidString
                for (i, b) in blocks.enumerated() {
                    switch b["type"] as? String {
                    case "text":
                        if let s = b["text"] as? String, !s.isEmpty {
                            let t = ChatText(id: "h\(uuid):\(i)", text: s)
                            t.finalized = true
                            loaded.append(.text(t))
                        }
                    case "thinking":
                        if let s = b["thinking"] as? String, !s.isEmpty {
                            let t = ChatText(id: "hk\(uuid):\(i)", text: s)
                            t.finalized = true
                            loaded.append(.thinking(t))
                        }
                    case "tool_use":
                        guard let id = b["id"] as? String, let name = b["name"] as? String else { continue }
                        let c = ChatToolCall(id: id, name: name)
                        c.input = b["input"] as? [String: Any] ?? [:]
                        c.status = .done
                        map[id] = c
                        loaded.append(.tool(c))
                    default:
                        break
                    }
                }
            }
        }
        return ChatHistory(items: Array(loaded.suffix(limit)), partial: loaded.count > limit || truncated)
    }
}

struct ChatHistory: @unchecked Sendable {
    let items: [ChatItem]
    let partial: Bool
}

struct StreamBatch: @unchecked Sendable {
    let objects: [[String: Any]]
}

final class StreamLineDecoder: @unchecked Sendable {
    private var buffer = Data()
    private let lock = NSLock()

    func decode(_ data: Data) -> [[String: Any]] {
        lock.lock()
        defer { lock.unlock() }
        buffer.append(data)
        var out: [[String: Any]] = []
        while let nl = buffer.firstIndex(of: 0x0A) {
            let line = buffer[buffer.startIndex..<nl]
            buffer.removeSubrange(buffer.startIndex...nl)
            guard !line.isEmpty, let obj = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else { continue }
            out.append(obj)
        }
        if buffer.startIndex > 0 { buffer = Data(buffer) }
        return out
    }
}
